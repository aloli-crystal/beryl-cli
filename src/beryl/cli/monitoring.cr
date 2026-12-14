require "option_parser"
require "./scope"
require "./option_errors"
require "../config"
require "./adapter_scope"
require "./credentials"
require "./info"
require "../i18n"

# Sous-commande `beryl monitoring <portée> [on|off] [--apply]` : supervision
# des serveurs par leur hébergeur (OVH pinge le serveur, ouvre un incident et
# peut faire intervenir un technicien s'il ne répond plus).
#
# * sans `on`/`off` : état de chaque serveur de la portée (lecture seule) ;
# * `on` / `off` : essai à blanc par défaut, `--apply` pour agir.
#
# Portée : un serveur, un domaine ou une société, comme `beryl info`. Seuls
# les serveurs dont l'adaptateur sait lire et poser cette supervision
# (`provider_monitoring`) sont concernés.
#
# Règle simple, sans état côté poste : `beryl rescue` la coupe, toujours (un
# serveur redémarré en rescue, effacé ou installé ne répond pas pendant de
# longues minutes, et ce n'est pas une panne) ; `boot-hd` et `bootstrap` la
# remettent en service une fois le système joignable, sauf `--no-monitoring`.
module Beryl::CLI::Monitoring
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  STATES = {"on", "off"}

  def self.run(config_root : String, args : Array(String), fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH) : Int32
    dry_run = true
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("monitoring.usage")
      p.on("--apply", I18n.t("monitoring.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, values = Beryl::CLI::Scope.args("monitoring", positional, I18n.t("monitoring.values_label")) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("monitoring.missing_scope")
      return EXIT_USAGE
    end
    state = values.first?
    if values.size > 1 || (state && !STATES.includes?(state))
      STDERR.puts I18n.t("monitoring.bad_state", values: values.join(","))
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("monitoring", root, scope, I18n.t("monitoring.out_of_scope")) { |h| Beryl::CLI::AdapterScope.capable?(h, "provider_monitoring") } || return EXIT_USAGE

    code = EXIT_OK
    Beryl::CLI::AdapterScope.each_server(root, hosts, fresh) do |server|
      puts line(server, state, dry_run)
    rescue ex : Beryl::Adapter::Error
      STDERR.puts I18n.t("monitoring.api_error", host: server.fqdn, message: ex.message)
      code = EXIT_API_ERROR
    end
    puts "\n#{I18n.t("monitoring.apply_hint", scope: scope, state: state)}" if state && dry_run
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  private def self.line(server : Beryl::Server, state : String?, dry_run : Bool) : String
    fqdn = server.fqdn
    current = server.provider_monitoring
    return "#{fqdn} : #{status_text(current)}" unless state # i18n: format
    wanted = state == "on"
    if current == wanted
      return wanted ? I18n.t("monitoring.already_on", host: fqdn) : I18n.t("monitoring.already_off", host: fqdn)
    end
    if dry_run
      status = status_text(current)
      return wanted ? I18n.t("monitoring.would_enable", host: fqdn, status: status) : I18n.t("monitoring.would_disable", host: fqdn, status: status)
    end
    server.provider_monitoring!(wanted)
    wanted ? I18n.t("monitoring.enabled", host: fqdn) : I18n.t("monitoring.disabled", host: fqdn)
  end

  # Texte d'état d'un serveur. Pur.
  def self.status_text(enabled : Bool?) : String
    case enabled
    when true  then I18n.t("monitoring.status.on")
    when false then I18n.t("monitoring.status.off")
    else            I18n.t("monitoring.status.unknown")
    end
  end
end
