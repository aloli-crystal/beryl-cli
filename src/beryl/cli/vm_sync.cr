require "./account_utils"
require "./bootstrap_vm"
require "./config_git"
require "./ssh_config"
require "../host_key"
require "../i18n"
require "../vm_plan"

# Phase « VM » de `beryl sync` : met une machine virtuelle en accord avec sa
# fiche SUR SON PORTEUR — nom (fiche renommée), processeurs, mémoire, disque.
# Jouée avant de se connecter à la VM, elle l'arrête et la redémarre au besoin.
#
# Nom : le disque est cherché sous le nom de la fiche ; absent, la VM est
# reconnue à son adresse (`bhyve.ip`), que le porteur voit derrière une
# interface portant le nom sous lequel elle tourne.
#
# Un disque ne peut que grandir : ZFS ne sait pas rétrécir, et raccourcir le
# fichier détruirait des données. Chaque passage repart de l'état RÉEL :
# interrompu, le suivant reprend.
module Beryl::CLI::VmSync
  EXIT_UNEXPECTED = 3

  # Arrêt demandé à FreeBSD (bouton d'alimentation virtuel) ; jamais forcé.
  STOP_TIMEOUT = 120
  # Place perdue en fin de disque tolérée (alignement), en Mio.
  SLACK_MB = 64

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

  alias Failed = Beryl::CLI::Bootstrap::VmFailed

  # Rend faux si la VM est arrêtée et qu'un essai à blanc ne peut donc pas
  # aller plus loin.
  def self.run(config_root : String, host : Beryl::Config::ResolvedHost, carrier : Beryl::VmPlan::Carrier,
               wanted : Beryl::VmPlan::Spec, hosts : Array(Beryl::Config::ResolvedHost), dry_run : Bool,
               command : String = "beryl sync", verbose : Bool = false) : Bool
    shell = Beryl::Apply.root_shell(carrier.host.connection, carrier.host.connect_user, persistent: false)
    place = Beryl::CLI::Bootstrap.vm_carrier_state(shell, carrier, wanted.name)
    actual = wanted.name
    state = read_state(shell, place.root, actual)
    if state.disk.zero?
      actual = shell.exec(identity_script(place.root, place.bridge, wanted.ip, wanted.name)).stdout.strip
      check_identity(host, carrier, wanted, actual, hosts)
      state = read_state(shell, place.root, actual)
      raise Failed.new(no_vm(host, carrier, wanted)) if state.disk.zero?
    end
    target = bytes(wanted.disk)
    if target < state.disk
      raise Failed.new(I18n.t("vm.sync.error.shrink", host: host.fqdn, current: human(state.disk), wanted: wanted.disk))
    end

    changes = changes(state, wanted)
    changes.unshift(I18n.t("vm.sync.plan.name", host: carrier.name, from: actual, to: wanted.name)) if actual != wanted.name
    restart = !changes.empty? || !state.running
    # Disque déjà allongé, mais invité pas étendu (passage interrompu) ?
    guest = restart ? nil : probe(host)
    changes.each { |line| log(command, line) }
    log(command, I18n.t("vm.sync.plan.restart")) if restart
    log(command, I18n.t("vm.sync.plan.grow")) if target > state.disk || guest.try(&.grow?)
    unless restart || guest.try(&.grow?)
      log(command, I18n.t("vm.sync.plan.nothing", host: host.fqdn)) if verbose
      return true
    end
    return state.running if dry_run

    # La clé d'abord : elle ne dépend que de la fiche, et une interruption
    # plus loin ne la ferait plus renommer.
    publish_renamed_key(config_root, host, actual, command) if actual != wanted.name
    restart(shell, host, place.root, actual, state, wanted, command) if restart
    grow_guest(host, command)
    true
  end

  # Une VM reconnue à son adresse n'est renommée que si aucune autre fiche ne
  # porte son nom actuel (fiche copiée sans changer l'adresse).
  private def self.check_identity(host : Beryl::Config::ResolvedHost, carrier : Beryl::VmPlan::Carrier,
                                  wanted : Beryl::VmPlan::Spec, actual : String,
                                  hosts : Array(Beryl::Config::ResolvedHost)) : Nil
    raise Failed.new(no_vm(host, carrier, wanted)) unless Beryl::VmPlan::NAME.matches?(actual)
    other = hosts.find { |h| h.vm_carrier == carrier.host.fqdn && h.short_name == actual } || return
    raise Failed.new(I18n.t("vm.sync.error.claimed", host: host.fqdn, ip: wanted.ip, name: actual, path: other.node.source_path))
  end

  private def self.no_vm(host : Beryl::Config::ResolvedHost, carrier : Beryl::VmPlan::Carrier, wanted : Beryl::VmPlan::Spec) : String
    I18n.t("vm.sync.error.no_vm", host: host.fqdn, carrier: carrier.name, name: wanted.name, ip: wanted.ip)
  end

  private def self.read_state(shell : Beryl::Apply::Shell, root : String, name : String) : State
    parse_state(shell.exec(state_script(File.join(root, name), name)).stdout)
  end

  # Nom sous lequel tourne la VM d'adresse `ip` : adresse → carte réseau
  # (ARP) → interface du pont → sa description, posée par bhyve-vm-run. Un
  # renommage interrompu a laissé son but dans le dossier de la VM. Rien
  # d'imprimé si elle est introuvable.
  def self.identity_script(root : String, bridge : String, ip : String, wanted : String) : String
    <<-SH
      for mark in #{root}/*/rename-to; do
        [ "$(cat "$mark" 2>/dev/null)" = #{wanted} ] || continue
        basename "$(dirname "$mark")"
        exit 0
      done
      ping -c 1 -t 2 #{ip} >/dev/null 2>&1
      mac=$(arp -n #{ip} 2>/dev/null | awk '{ print $4 }')
      tap=$(ifconfig #{bridge} addr | awk -v mac="$mac" '$1 == mac { print $3 }')
      [ -n "$tap" ] && ifconfig "$tap" | sed -n 's/^.*description: bhyve //p'
      true
      SH
  end

  # Nom changé sur le porteur, VM arrêtée. La liste de démarrage d'abord, le
  # dataset ensuite : interrompu entre les deux, le but noté dans le dossier
  # fait reprendre.
  def self.rename_script(root : String, from : String, to : String) : String
    <<-SH
      set -e
      others=$(sysrc -n bhyve_vm_list | tr ' ' '\\n' | grep -vx -e #{from} -e #{to} | tr '\\n' ' ')
      sysrc bhyve_vm_list="${others}#{to}"
      parent=$(zfs list -H -o name #{root})
      zfs rename "$parent/#{from}" "$parent/#{to}"
      rm -f #{root}/#{to}/rename-to
      [ ! -e /var/log/bhyve-vm-#{from}.log ] || mv /var/log/bhyve-vm-#{from}.log /var/log/bhyve-vm-#{to}.log
      SH
  end

  # Ce qui change sur le porteur, une ligne par dimension. Pur.
  def self.changes(state : State, wanted : Beryl::VmPlan::Spec) : Array(String)
    lines = [] of String
    lines << I18n.t("vm.sync.plan.cpus", from: state.cpus, to: wanted.cpus) if state.cpus != wanted.cpus
    lines << I18n.t("vm.sync.plan.disk", from: human(state.disk), to: wanted.disk) if bytes(wanted.disk) > state.disk
    lines << I18n.t("vm.sync.plan.memory", from: state.memory, to: wanted.memory) if state.memory != wanted.memory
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

  private def self.restart(shell : Beryl::Apply::Shell, host : Beryl::Config::ResolvedHost, root : String, actual : String,
                           state : State, wanted : Beryl::VmPlan::Spec, command : String) : Nil
    shell.exec("echo #{wanted.name} > #{root}/#{actual}/rename-to") if actual != wanted.name
    stopped = Beryl.log_step(command, I18n.t("vm.sync.stop", name: actual)) do
      shell.exec(stop_script(actual), raise_on_error: false)
    end
    unless stopped.success?
      shell.exec("rm -f #{root}/#{actual}/rename-to")
      raise Failed.new(I18n.t("vm.sync.error.stop", host: host.fqdn, seconds: STOP_TIMEOUT), EXIT_UNEXPECTED)
    end
    if actual != wanted.name
      log(command, I18n.t("vm.sync.rename", from: actual, to: wanted.name))
      shell.exec(rename_script(root, actual, wanted.name))
    end
    dir = File.join(root, wanted.name)
    if bytes(wanted.disk) > state.disk
      log(command, I18n.t("vm.sync.extend", size: wanted.disk))
      shell.exec("truncate -s #{wanted.disk} #{dir}/disk.img")
    end
    shell.write_file(File.join(dir, "vm.conf"), Beryl::CLI::Bootstrap.vm_conf(wanted), "0644")
    log(command, I18n.t("vm.sync.start", name: wanted.name))
    shell.exec(Beryl::CLI::Bootstrap.vm_start_script(wanted.name))
    Beryl::CLI::Bootstrap.wait_vm_ssh(shell, host, wanted.name, command, nil)
  end

  # Clé d'hôte publiée sous le nouveau nom : la VM garde la sienne.
  private def self.publish_renamed_key(config_root : String, host : Beryl::Config::ResolvedHost, from : String, command : String) : Nil
    path = Beryl::HostKey.path(host.account.path)
    before = File.exists?(path) ? File.read(path) : ""
    after = rename_key(before, "#{from}.#{host.domain_name}", host.fqdn) || return
    File.write(path, after)
    log(command, I18n.t("vm.sync.key", host: host.fqdn, path: path))
    Beryl::CLI::ConfigGit.commit([path], I18n.t("vm.sync.commit", from: from, to: host.short_name), false)
    Beryl::CLI::SshConfig.run(config_root, [host.account_name, "--apply"])
  end

  # `known_hosts` où les clés de `from` sont passées à `to` ; nil si `from`
  # n'en a pas. Pur.
  def self.rename_key(content : String, from : String, to : String) : String?
    keys = Beryl::HostKey.entries(content, from).map { |type, key| "#{type} #{key}" }
    return if keys.empty?
    Beryl::HostKey.with_entries(Beryl::HostKey.without_entry(content, from) || content, to, keys)
  end

  private def self.grow_guest(host : Beryl::Config::ResolvedHost, command : String) : Nil
    guest = probe(host)
    if guest.grow?
      log(command, I18n.t("vm.sync.grow"))
      result = guest_shell(host).exec(grow_script, raise_on_error: false)
      unless result.success?
        raise Failed.new(I18n.t("vm.sync.error.grow", host: host.fqdn, error: result.stderr.strip.lines.last? || ""), EXIT_UNEXPECTED)
      end
      guest = probe(host)
    end
    log(command, I18n.t("vm.sync.done", host: host.fqdn, pool: human(guest.pool)))
  end

  private def self.probe(host : Beryl::Config::ResolvedHost) : Guest
    result = guest_shell(host).exec(guest_script, raise_on_error: false)
    parse_guest(result.stdout) ||
      raise Failed.new(I18n.t("vm.sync.error.guest", host: host.fqdn, error: result.stderr.strip.lines.last? || ""), EXIT_UNEXPECTED)
  end

  private def self.guest_shell(host : Beryl::Config::ResolvedHost) : Beryl::Apply::Shell
    Beryl::Apply.root_shell(host.connection, host.connect_user, persistent: false)
  end

  private def self.pairs(output : String) : Hash(String, String)
    output.lines.map(&.strip.partition('=')).to_h { |key, _, value| {key, value} }
  end

  private def self.log(command : String, message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag(command)} #{I18n.t("vm.sync.line", message: message)}" # i18n: gabarit
  end
end
