require "option_parser"
require "./account_utils"
require "./config_git"
require "./fmt"
require "./option_errors"
require "./scan"
require "./scope"
require "../config"
require "../i18n"
require "../vm_plan"

# Sous-commande `beryl add-vm` : crée la fiche d'une machine virtuelle
# (`<société>/<domaine>/<groupe>/<nom>.host.yml`), par questions ou par
# options. Une option donnée = une question de moins.
#
# La VM est ensuite un serveur beryl comme un autre ; son porteur (recette
# `bhyve-host`) tient lieu d'hébergeur. Elle est rangée dans le domaine de
# son porteur : beryl la joint par rebond sur lui.
module Beryl::CLI::AddVm
  EXIT_OK      = 0
  EXIT_USAGE   = 1
  EXIT_ABORTED = 2

  DEFAULT_CPUS   = "2"
  DEFAULT_DISK   = "20G"
  DEFAULT_GROUP  = "vm"
  DEFAULT_MEMORY = "4G"

  # Réponse refusée (option invalide, ou question sans terminal).
  class Invalid < Exception
  end

  def self.run(config_root : String, args : Array(String)) : Int32
    account_flag : String? = nil
    cpus : String? = nil
    disk : String? = nil
    group : String? = nil
    carrier_name : String? = nil
    ip : String? = nil
    memory : String? = nil
    dry_run = true
    no_commit = false
    non_interactive = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("add-vm.usage")
      p.on("-a NAME", "--account=NAME", I18n.t("add-vm.option.account")) { |v| account_flag = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("--cpus=N", I18n.t("add-vm.option.cpus")) { |v| cpus = v }
      p.on("--disk=SIZE", I18n.t("add-vm.option.disk")) { |v| disk = v }
      p.on("--group=NAME", I18n.t("add-vm.option.group")) { |v| group = v }
      p.on("--host=NAME", I18n.t("add-vm.option.host")) { |v| carrier_name = v }
      p.on("--ip=ADDRESS", I18n.t("add-vm.option.ip")) { |v| ip = v }
      p.on("--memory=SIZE", I18n.t("add-vm.option.memory")) { |v| memory = v }
      p.on("--no-commit", I18n.t("add-vm.option.no-commit")) { no_commit = true }
      p.on("-N", "--non-interactive", I18n.t("common.option.non-interactive")) { non_interactive = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    return EXIT_USAGE unless Beryl::CLI::Scope.args("add-vm", positional)

    path = Beryl::CLI::AccountUtils.split_account_path(positional.first? || "")
    root = Beryl::Config::Root.load(config_root)
    account = Beryl::CLI::AccountUtils.resolve_account(config_root, path[:account], account_flag)
    hosts = all_hosts(root)
    carriers = Beryl::VmPlan.carriers(account ? hosts.select { |h| h.account_name == account } : hosts)
    raise Invalid.new(I18n.t("add-vm.no_carrier", recipe: Beryl::VmPlan::CARRIER_RECIPE)) if carriers.empty?

    name = answer(path[:object].presence, I18n.t("add-vm.ask.name"), nil, non_interactive) { |v| name_error(v, hosts) }
    names = carriers.map(&.name)
    chosen = answer(carrier_name, I18n.t("add-vm.ask.host"), names.size == 1 ? names.first : nil, non_interactive, names) do |v|
      I18n.t("add-vm.error.host", value: v, known: names.join(", ")) unless names.count(v) == 1
    end
    carrier = carriers.find! { |c| c.name == chosen }
    group_name = answer(group, I18n.t("add-vm.ask.group"), DEFAULT_GROUP, non_interactive) { |v| group_error(v, carrier.host.domain) }
    spec_cpus = answer(cpus, I18n.t("add-vm.ask.cpus"), DEFAULT_CPUS, non_interactive) do |v|
      I18n.t("add-vm.error.cpus", value: v) unless Beryl::VmPlan::CPUS.matches?(v)
    end
    spec_memory = answer(memory, I18n.t("add-vm.ask.memory"), DEFAULT_MEMORY, non_interactive) do |v|
      I18n.t("add-vm.error.memory", value: v) unless Beryl::VmPlan::MEMORY.matches?(v)
    end
    spec_disk = answer(disk, I18n.t("add-vm.ask.disk"), DEFAULT_DISK, non_interactive) do |v|
      I18n.t("add-vm.error.disk", value: v) unless Beryl::VmPlan::SIZE.matches?(v)
    end
    taken = Beryl::VmPlan.taken(carrier, hosts)
    free = Beryl::VmPlan.free_ip(carrier.subnet, carrier.gateway, taken)
    spec_ip = answer(ip, I18n.t("add-vm.ask.ip"), free, non_interactive) { |v| ip_error(v, carrier, taken) }

    spec = Beryl::VmPlan::Spec.new(name, carrier.name, spec_cpus, spec_memory, spec_disk, spec_ip)
    target = File.join(config_root, carrier.host.account_name, carrier.host.domain_name, group_name, "#{name}.host.yml")
    content = Beryl::CLI::Fmt.normalize(target, Beryl::VmPlan.render(spec))
    if dry_run
      STDERR.puts I18n.t("add-vm.would_write", path: target)
      puts content
      STDERR.puts I18n.t("add-vm.rerun", command: rerun(carrier.host.account_name, group_name, spec, no_commit))
      return EXIT_OK
    end

    Dir.mkdir_p(File.dirname(target))
    File.write(target, content)
    STDERR.puts I18n.t("add-vm.written", path: target)
    Beryl::CLI::ConfigGit.commit([target], I18n.t("add-vm.commit", name: name, host: carrier.name), no_commit)
    STDERR.puts I18n.t("add-vm.next", command: "beryl bootstrap #{name}")
    EXIT_OK
  rescue ex : Invalid
    STDERR.puts I18n.t("add-vm.refused", message: ex.message)
    EXIT_USAGE
  rescue Beryl::CLI::AccountUtils::Aborted
    STDERR.puts I18n.t("add-vm.aborted")
    EXIT_ABORTED
  end

  # Commande qui écrit la même fiche sans reposer de question. Pur.
  def self.rerun(account : String, group : String, spec : Beryl::VmPlan::Spec, no_commit : Bool) : String
    command = "beryl add-vm #{account}/#{spec.name} --cpus=#{spec.cpus} --disk=#{spec.disk} --group=#{group} " \
              "--host=#{spec.carrier} --ip=#{spec.ip} --memory=#{spec.memory}"
    command += " --no-commit" if no_commit
    "#{command} --apply"
  end

  # Valeur de l'option, contrôlée ; à défaut celle de la question, reposée
  # tant qu'elle est refusée. Sans terminal : le défaut, sinon un refus.
  private def self.answer(option : String?, question : String, default : String?, non_interactive : Bool,
                          choices : Array(String) = [] of String, & : String -> String?) : String
    if value = option || (non_interactive ? default : nil)
      error = yield value
      raise Invalid.new(error) if error
      return value
    end
    raise Invalid.new(I18n.t("add-vm.error.missing", question: question)) if non_interactive
    prompt = choices.size > 1 ? "#{question} (#{choices.join(", ")}) :" : "#{question} :"
    loop do
      value = Beryl::CLI::AccountUtils.ask(default ? prompt : "#{prompt} ", default || "")
      error = yield value
      return value unless error
      STDERR.puts I18n.t("add-vm.refused", message: error)
    end
  end

  # Toutes les fiches, fusionnées (comptes, recettes et VM hérités compris).
  private def self.all_hosts(root : Beryl::Config::Root) : Array(Beryl::Config::ResolvedHost)
    root.all_hosts_by_fqdn.values.map do |e|
      root.resolve(e[:node].name, account_hint: e[:account].name, domain_hint: e[:domain].name)
    end
  end

  private def self.name_error(name : String, hosts : Array(Beryl::Config::ResolvedHost)) : String?
    return I18n.t("add-vm.error.name", value: name) unless Beryl::VmPlan::NAME.matches?(name)
    if known = hosts.find { |h| h.short_name == name }
      I18n.t("add-vm.error.name_taken", value: name, path: known.node.source_path)
    end
  end

  # Un groupe est un dossier du domaine : jamais le nom d'un serveur, ni
  # `keys` (clés de déchiffrement).
  private def self.group_error(group : String, domain : Beryl::Config::Domain) : String?
    return if Beryl::VmPlan::NAME.matches?(group) && group != "keys" && !domain.direct_hosts.has_key?(group)
    I18n.t("add-vm.error.group", value: group)
  end

  private def self.ip_error(ip : String, carrier : Beryl::VmPlan::Carrier, taken : Array(String)) : String?
    unless Beryl::VmPlan.usable_ip?(ip, carrier.subnet, carrier.gateway)
      return I18n.t("add-vm.error.ip", value: ip, subnet: carrier.subnet, host: carrier.name)
    end
    I18n.t("add-vm.error.ip_taken", value: ip, host: carrier.name) if taken.includes?(ip)
  end
end
