require "option_parser"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "./info"
require "./ovh_monitoring"
require "../i18n"

# Sous-commande `beryl monitoring <portée> [on|off] [--apply]` : monitoring
# OVH des serveurs dédiés (OVH pinge le serveur, ouvre un incident et peut
# faire intervenir un technicien s'il ne répond plus).
#
# * sans `on`/`off` : état de chaque serveur OVH de la portée (lecture seule) ;
# * `on` / `off` : essai à blanc par défaut, `--apply` pour agir.
#
# Portée : un serveur, un domaine ou une société, comme `beryl info`. Seuls
# les serveurs OVH (avec `ovh.service_name`) sont concernés.
#
# `beryl rescue` coupe ce monitoring tout seul et `boot-hd` / `bootstrap` le
# remettent en service, sauf `--no-monitoring` (cf. `Beryl::CLI::OvhMonitoring`).
module Beryl::CLI::Monitoring
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  STATES = {"on", "off"}

  def self.run(config_root : String, args : Array(String)) : Int32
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
    hosts = Beryl::CLI::Scope.hosts("monitoring", root, scope, I18n.t("monitoring.no_ovh_server")) { |h| h.provider == "ovh" && !h.ovh_service_name.nil? } || return EXIT_USAGE

    code = EXIT_OK
    hosts.group_by(&.account_name).each do |account, group|
      root.env_file.apply_all_to_env(account.to_s, overwrite: true) if account
      client = Beryl::CLI::Credentials.ovh_client
      group.each do |h|
        sn = h.ovh_service_name.not_nil!
        begin
          puts line(h.fqdn, client, sn, state, dry_run)
        rescue ex : OvhApi::Error
          STDERR.puts I18n.t("monitoring.api_error", host: h.fqdn, message: ex.message)
          code = EXIT_API_ERROR
        end
      end
    end
    puts "\n#{I18n.t("monitoring.apply_hint", scope: scope, state: state)}" if state && dry_run
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  private def self.line(fqdn : String, client : OvhApi::Client, sn : String, state : String?, dry_run : Bool) : String
    current = Beryl::CLI::OvhMonitoring.state(client, sn)
    return "#{fqdn} : #{status_text(current)}" unless state # i18n: format
    wanted = state == "on"
    if current == wanted
      return wanted ? I18n.t("monitoring.already_on", host: fqdn) : I18n.t("monitoring.already_off", host: fqdn)
    end
    if dry_run
      status = status_text(current)
      return wanted ? I18n.t("monitoring.would_enable", host: fqdn, status: status) : I18n.t("monitoring.would_disable", host: fqdn, status: status)
    end
    Beryl::CLI::OvhMonitoring.set(client, sn, wanted)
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
