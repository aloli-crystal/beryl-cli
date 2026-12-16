require "option_parser"
require "./account_utils"
require "./bootstrap_vm"
require "./config_git"
require "./fmt"
require "./option_errors"
require "./scope"
require "./vm_sync"
require "../i18n"
require "../vm_plan"

# `beryl vm resize` : change les dimensions d'une VM (`bhyve.cpus`,
# `bhyve.disk`, `bhyve.memory`) en une commande. Raccourci : les options sont
# écrites dans la fiche, puis la phase « VM » de `beryl sync` s'y conforme
# (`VmSync`). Modifier la fiche et lancer `beryl sync` revient au même.
module Beryl::CLI::VmResize
  EXIT_OK    = 0
  EXIT_USAGE = 1

  alias Failed = Beryl::CLI::Bootstrap::VmFailed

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

    hosts = Beryl::CLI::Apply.fleet_hosts(config_root)
    # Essai à blanc d'abord, même avec --apply : un refus (disque réduit…)
    # laisse la fiche intacte.
    edited = wanted != declared
    Beryl::CLI::VmSync.run(config_root, host, carrier, wanted, hosts, true, "beryl vm resize", verbose: true)
    log(I18n.t("vm.resize.fiche", path: host.node.source_path)) if edited
    if dry_run
      rerun = Beryl.rerun_hint("vm resize", all_args, replace_host: {raw, Beryl::CLI::AccountUtils.host_ref(host)})
      STDERR.puts I18n.t("vm.resize.dry_run", command: rerun)
      return EXIT_OK
    end
    write_fiche(host, declared, wanted, no_commit) if edited
    Beryl::CLI::VmSync.run(config_root, host, carrier, wanted, hosts, false, "beryl vm resize")
    EXIT_OK
  rescue ex : Failed
    STDERR.puts I18n.t("vm.resize.refused", message: ex.message)
    ex.code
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

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl vm resize")} #{message}" # i18n: gabarit
  end
end
