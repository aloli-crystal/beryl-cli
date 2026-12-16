require "option_parser"
require "./account_utils"
require "./bootstrap_vm"
require "./config_git"
require "./fmt"
require "./option_errors"
require "./scope"
require "../i18n"
require "../vm_plan"

# `beryl vm resize` : met une VM installée aux dimensions de sa fiche
# (`bhyve.cpus`, `bhyve.disk`, `bhyve.memory`), ou à celles données en
# options, alors écrites dans la fiche.
#
#   1  relevé : porteur (disque, vm.conf, VM en route) et invité ;
#   2  arrêt de la VM, disque allongé, vm.conf, redémarrage ;
#   3  dans l'invité : partition puis pool ZFS étendus, à chaud.
#
# Un disque ne peut que grandir : ZFS ne sait pas rétrécir, et raccourcir le
# fichier détruirait des données. Chaque passage repart de l'état RÉEL :
# interrompue, la même commande reprend.
module Beryl::CLI::VmResize
  EXIT_OK         = 0
  EXIT_USAGE      = 1
  EXIT_UNEXPECTED = 3

  # Arrêt demandé à FreeBSD (bouton d'alimentation virtuel) ; jamais forcé.
  STOP_TIMEOUT = 120
  # Place perdue en fin de disque tolérée (alignement), en Mio.
  SLACK_MB = 64

  alias Failed = Beryl::CLI::Bootstrap::VmFailed

  # Dimensions réelles d'une VM, relevées sur son porteur. `disk` en octets,
  # 0 : pas de disque.
  record State, cpus : String, disk : Int64, memory : String, running : Bool

  # Vu de l'invité : place du disque hors partition (Mio), extension du pool
  # en attente, taille du pool en octets.
  record Guest, slack : Int64, expandable : Bool, pool : Int64 do
    def grow? : Bool
      slack > SLACK_MB || expandable
    end
  end

  def self.run(config_root : String, args : Array(String)) : Int32
    all_args = args.dup
    asked = {} of String => String
    dry_run = true
    no_commit = false
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("vm.resize.usage")
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("--cpus=N", I18n.t("vm.option.cpus")) { |v| asked["cpus"] = v }
      p.on("--disk=SIZE", I18n.t("vm.option.disk")) { |v| asked["disk"] = v }
      p.on("--memory=SIZE", I18n.t("vm.option.memory")) { |v| asked["memory"] = v }
      p.on("--no-commit", I18n.t("vm.option.no-commit")) { no_commit = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    return EXIT_USAGE unless Beryl::CLI::Scope.args("vm resize", positional)
    raw = positional.first? || raise Failed.new(I18n.t("vm.resize.error.no_name"))

    path = Beryl::CLI::AccountUtils.split_account_path(raw)
    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(path[:object], account_hint: path[:account])
    Beryl.log_host = host.short_name
    raise Failed.new(I18n.t("vm.resize.error.not_vm", host: host.fqdn)) unless host.vm?
    raise Failed.new(I18n.t("vm.resize.error.not_installed", host: host.fqdn, name: host.short_name)) unless host.installed?
    raise Failed.new(I18n.t("vm.resize.error.protected", host: host.fqdn)) if host.protected? && !dry_run

    carrier, declared = Beryl::CLI::Bootstrap.vm_request(root, host)
    wanted = declared.copy_with(
      cpus: asked.fetch("cpus", declared.cpus), disk: asked.fetch("disk", declared.disk), memory: asked.fetch("memory", declared.memory))
    check_options(wanted)

    shell = Beryl::Apply.root_shell(carrier.host.connection, carrier.host.connect_user, persistent: false)
    place = Beryl::CLI::Bootstrap.vm_carrier_state(shell, carrier, wanted.name)
    dir = File.join(place.root, wanted.name)
    state = parse_state(shell.exec(state_script(dir, wanted.name)).stdout)
    raise Failed.new(I18n.t("vm.resize.error.no_disk", path: "#{carrier.name}:#{dir}")) if state.disk.zero?
    target = bytes(wanted.disk)
    raise Failed.new(I18n.t("vm.resize.error.shrink", host: host.fqdn, current: human(state.disk), wanted: wanted.disk)) if target < state.disk

    changes = changes(state, wanted)
    restart = !changes.empty? || !state.running
    # Disque déjà allongé, mais invité pas étendu (passage interrompu) ?
    guest = restart ? nil : probe(host)
    changes.each { |line| log(1, line) }
    log(1, I18n.t("vm.resize.plan.restart")) if restart
    log(1, I18n.t("vm.resize.plan.grow")) if target > state.disk || guest.try(&.grow?)
    nothing = !restart && !guest.try(&.grow?)
    log(1, I18n.t("vm.resize.plan.nothing", host: host.fqdn)) if nothing
    edited = wanted != declared
    log(1, I18n.t("vm.resize.plan.fiche", path: host.node.source_path)) if edited
    if dry_run
      unless nothing && !edited
        rerun = Beryl.rerun_hint("vm resize", all_args, replace_host: {raw, Beryl::CLI::AccountUtils.host_ref(host)})
        STDERR.puts I18n.t("vm.resize.dry_run", command: rerun)
      end
      return EXIT_OK
    end

    write_fiche(host, declared, wanted, no_commit) if edited
    return EXIT_OK if nothing
    restart_resized(shell, host, dir, state, wanted) if restart
    grow_guest(host)
    EXIT_OK
  rescue ex : Failed
    STDERR.puts I18n.t("vm.resize.refused", message: ex.message)
    ex.code
  end

  # Ce qui change sur le porteur, une ligne par dimension. Pur.
  def self.changes(state : State, wanted : Beryl::VmPlan::Spec) : Array(String)
    lines = [] of String
    lines << I18n.t("vm.resize.plan.cpus", from: state.cpus, to: wanted.cpus) if state.cpus != wanted.cpus
    lines << I18n.t("vm.resize.plan.disk", from: human(state.disk), to: wanted.disk) if bytes(wanted.disk) > state.disk
    lines << I18n.t("vm.resize.plan.memory", from: state.memory, to: wanted.memory) if state.memory != wanted.memory
    lines
  end

  # « 20G » → octets (unités de 1024, celles de truncate(1)). Pur.
  def self.bytes(size : String) : Int64
    power = {'M' => 2, 'G' => 3, 'T' => 4}[size[-1]]
    size.rchop.to_i64 * 1024_i64 ** power
  end

  # Octets → « 10G », ou « 9.5G » si la taille n'est pas ronde. Pur.
  def self.human(size : Int64) : String
    gigabytes = size / 1024_f64 ** 3
    gigabytes == gigabytes.round ? "#{gigabytes.to_i64}G" : "#{gigabytes.round(1)}G"
  end

  # Relevé sur le porteur (lecture seule).
  def self.state_script(dir : String, name : String) : String
    <<-SH
      echo "disk=$(stat -f %z #{dir}/disk.img 2>/dev/null)"
      [ -r #{dir}/vm.conf ] && . #{dir}/vm.conf
      echo "cpus=${CPUS:-}"
      echo "memory=${MEMORY:-}"
      [ -e /dev/vmm/#{name} ] && echo running=yes
      true
      SH
  end

  def self.parse_state(output : String) : State
    values = pairs(output)
    State.new(values["cpus"]? || "", values["disk"]?.try(&.to_i64?) || 0_i64, values["memory"]? || "", values["running"]? == "yes")
  end

  # Arrêt propre, attendu jusqu'à la fin du lanceur : sinon le redémarrage
  # trouverait son verrou encore pris. Délai dépassé : code 1, rien de forcé.
  def self.stop_script(name : String) : String
    <<-SH
      up() { [ -e /dev/vmm/#{name} ] || pgrep -qf '[b]hyve-vm-run #{name}$'; }
      up || exit 0
      kill -TERM "$(cat /var/run/bhyve-vm/#{name}.bhyve.pid)" || exit 1
      waited=0
      while up; do
        [ "$waited" -lt #{STOP_TIMEOUT} ] || exit 1
        sleep 1
        waited=$((waited + 1))
      done
      sleep 1
      SH
  end

  # Relevé dans l'invité (lecture seule). Dernière partition du disque : ZFS.
  def self.guest_script : String
    <<-SH
      set -- $(diskinfo vtbd0)
      end=$(gpart list vtbd0 | awk '$1 == "end:" { e = $2 } END { print e }')
      echo "slack=$((($4 - end) * $2 / 1048576))"
      echo "expand=$(zpool list -Hp -o expandsize #{Beryl::Bootstrap::VmDisk::POOL})"
      echo "pool=$(zpool list -Hp -o size #{Beryl::Bootstrap::VmDisk::POOL})"
      SH
  end

  def self.parse_guest(output : String) : Guest?
    values = pairs(output)
    slack = values["slack"]?.try(&.to_i64?) || return
    pool = values["pool"]?.try(&.to_i64?) || return
    Guest.new(slack, (values["expand"]?.try(&.to_i64?) || 0_i64) > 0, pool)
  end

  # Extension à chaud : table GPT déplacée en fin de disque, partition ZFS
  # étendue, puis pool.
  def self.grow_script : String
    <<-SH
      set -e
      gpart recover vtbd0
      part=$(gpart show vtbd0 | awk '$4 == "freebsd-zfs" { print $3 }')
      gpart resize -i "$part" vtbd0
      vdev=$(zpool list -HPv #{Beryl::Bootstrap::VmDisk::POOL} | awk 'NR == 2 { print $1 }')
      zpool online -e #{Beryl::Bootstrap::VmDisk::POOL} "$vdev"
      SH
  end

  # Fiche avec `bhyve.<key>: value` : ligne modifiée (commentaire gardé), ou
  # ajoutée si la valeur venait d'un réglage commun. nil sans bloc
  # `bhyve:`. Pur.
  def self.set_field(content : String, key : String, value : String) : String?
    lines = content.lines
    start = lines.index(&.matches?(/\Abhyve:\s*(#.*)?\z/)) || return
    index = start + 1
    while (line = lines[index]?) && (line.blank? || line.starts_with?(' '))
      if line.matches?(/\A +#{key}:/)
        lines[index] = line.sub(/\A( +#{key}:\s*)[^\s#]+/) { "#{$1}#{value}" }
        return lines.join("\n") + "\n"
      end
      index += 1
    end
    lines.insert(start + 1, "  #{key}: #{value}")
    lines.join("\n") + "\n"
  end

  private def self.check_options(wanted : Beryl::VmPlan::Spec) : Nil
    raise Failed.new(I18n.t("vm.error.cpus", value: wanted.cpus)) unless Beryl::VmPlan::CPUS.matches?(wanted.cpus)
    raise Failed.new(I18n.t("vm.error.disk", value: wanted.disk)) unless Beryl::VmPlan::SIZE.matches?(wanted.disk)
    raise Failed.new(I18n.t("vm.error.memory", value: wanted.memory)) unless Beryl::VmPlan::MEMORY.matches?(wanted.memory)
  end

  private def self.write_fiche(host : Beryl::Config::ResolvedHost, declared : Beryl::VmPlan::Spec,
                               wanted : Beryl::VmPlan::Spec, no_commit : Bool) : Nil
    path = host.node.source_path
    content = File.read(path)
    { {"cpus", declared.cpus, wanted.cpus}, {"disk", declared.disk, wanted.disk},
     {"memory", declared.memory, wanted.memory} }.each do |key, before, after|
      next if before == after
      content = set_field(content, key, after) || raise Failed.new(I18n.t("vm.resize.error.no_block", path: path))
    end
    Beryl::CLI::Fmt.write(path, content)
    Beryl::CLI::ConfigGit.commit([path], I18n.t("vm.resize.commit", name: wanted.name, cpus: wanted.cpus,
      disk: wanted.disk, memory: wanted.memory), no_commit)
  end

  private def self.restart_resized(shell : Beryl::Apply::Shell, host : Beryl::Config::ResolvedHost, dir : String,
                                   state : State, wanted : Beryl::VmPlan::Spec) : Nil
    stopped = Beryl.log_step("beryl vm resize", I18n.t("vm.resize.stop", name: wanted.name)) do
      shell.exec(stop_script(wanted.name), raise_on_error: false)
    end
    unless stopped.success?
      raise Failed.new(I18n.t("vm.resize.error.stop", host: host.fqdn, seconds: STOP_TIMEOUT), EXIT_UNEXPECTED)
    end
    if bytes(wanted.disk) > state.disk
      log(2, I18n.t("vm.resize.extend", size: wanted.disk))
      shell.exec("truncate -s #{wanted.disk} #{Process.quote(File.join(dir, "disk.img"))}")
    end
    shell.write_file(File.join(dir, "vm.conf"), Beryl::CLI::Bootstrap.vm_conf(wanted), "0644")
    log(2, I18n.t("vm.resize.start", name: wanted.name))
    shell.exec(Beryl::CLI::Bootstrap.vm_start_script(wanted.name))
    Beryl::CLI::Bootstrap.wait_vm_ssh(shell, host, wanted.name, "beryl vm resize", 2)
  end

  private def self.grow_guest(host : Beryl::Config::ResolvedHost) : Nil
    guest = probe(host)
    if guest.grow?
      log(3, I18n.t("vm.resize.grow"))
      result = guest_shell(host).exec(grow_script, raise_on_error: false)
      unless result.success?
        raise Failed.new(I18n.t("vm.resize.error.grow", host: host.fqdn, error: result.stderr.strip.lines.last? || ""), EXIT_UNEXPECTED)
      end
      guest = probe(host)
    end
    log(3, I18n.t("vm.resize.done", host: host.fqdn, pool: human(guest.pool)))
  end

  private def self.probe(host : Beryl::Config::ResolvedHost) : Guest
    result = guest_shell(host).exec(guest_script, raise_on_error: false)
    parse_guest(result.stdout) ||
      raise Failed.new(I18n.t("vm.resize.error.guest", host: host.fqdn, error: result.stderr.strip.lines.last? || ""), EXIT_UNEXPECTED)
  end

  private def self.guest_shell(host : Beryl::Config::ResolvedHost) : Beryl::Apply::Shell
    Beryl::Apply.root_shell(host.connection, host.connect_user, persistent: false)
  end

  private def self.pairs(output : String) : Hash(String, String)
    output.lines.map(&.strip.partition('=')).to_h { |key, _, value| {key, value} }
  end

  private def self.log(step : Int32, message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl vm resize")} #{Beryl.format_step("#{step} #{message}")}" # i18n: gabarit
  end
end
