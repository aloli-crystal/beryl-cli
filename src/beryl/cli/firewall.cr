require "option_parser"
require "./scope"
require "./option_errors"
require "../config"
require "./adapter_scope"
require "./credentials"
require "../i18n"

# Sous-commande `beryl firewall <portée> [on|off] [--apply] [--debug]` :
# pare-feu de l'hébergeur, en amont des serveurs, sur leur IPv4 publique
# (`inventory.ipv4`). Chez OVH : mode pare-feu GAME et pare-feu réseau
# (`Beryl::Adapter::OvhFirewall`).
#
# `off` coupe les filtres présents (le filtrage se fait par pf, sur le
# serveur) ; `on` les remet ; un filtre absent n'est jamais créé. Sans
# on/off : état (lecture seule) ; on/off : essai à blanc, `--apply` pour
# agir. `--debug` : chaque requête à l'API et sa réponse brute, sur la
# sortie d'erreur.
#
# Seuls les serveurs dont l'adaptateur sait faire `edge_firewall`, et dont
# la fiche donne `inventory.ipv4` (`beryl info --refresh`). Ancien nom :
# `beryl ovh-firewall`, gardé comme alias.
module Beryl::CLI::Firewall
  extend self

  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  STATES = {"on", "off"}

  def run(config_root : String, args : Array(String), fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH) : Int32
    dry_run = true
    debug = false
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("firewall.usage")
      p.on("--apply", I18n.t("firewall.option.apply")) { dry_run = false }
      p.on("--debug", I18n.t("firewall.option.debug")) { debug = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, values = Beryl::CLI::Scope.args("firewall", positional, I18n.t("firewall.values_label")) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("firewall.missing_scope")
      return EXIT_USAGE
    end
    wanted = values.first?
    if values.size > 1 || (wanted && !STATES.includes?(wanted))
      STDERR.puts I18n.t("firewall.bad_state", values: values.join(","))
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("firewall", root, scope, I18n.t("firewall.out_of_scope")) do |h|
      !h.inventory.ipv4.nil? && Beryl::CLI::AdapterScope.capable?(h, "edge_firewall", needs_ref: false)
    end
    return EXIT_USAGE unless hosts

    traced = ->(registered : Beryl::Adapter::Abstract) do
      adapter = fresh.call(registered)
      adapter.trace = STDERR if debug
      adapter
    end
    code = EXIT_OK
    Beryl::CLI::AdapterScope.each_server(root, hosts, traced) do |server|
      puts line(server, server.host.inventory.ipv4.not_nil!, wanted, dry_run)
    rescue ex : Beryl::Adapter::Error
      STDERR.puts I18n.t("firewall.api_error", host: server.fqdn, message: ex.message)
      if ex.is_a?(Beryl::Adapter::Forbidden)
        STDERR.puts I18n.t("firewall.regen_hint", provider: server.adapter.provider_name, account: server.host.account_name)
      end
      code = EXIT_API_ERROR
    end
    puts "\n#{I18n.t("firewall.apply_hint", scope: scope, state: wanted)}" if wanted && dry_run
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  # « mode pare-feu GAME actif, pare-feu réseau absent, absorption
  # anti-DDoS au repos ». Pur.
  def status_text(state : Beryl::Adapter::FirewallState) : String
    (state.filters.map { |f| filter_text(f) } + state.notes).join(", ")
  end

  # Libellés des filtres à changer pour atteindre l'état voulu. Pur.
  def to_change(state : Beryl::Adapter::FirewallState, on : Bool) : Array(String)
    state.to_change(on).map(&.label)
  end

  private def filter_text(f : Beryl::Adapter::FirewallFilter) : String
    status = if error = f.error
               I18n.t("firewall.status.error", message: error)
             elsif !f.present
               I18n.t("firewall.status.absent")
             else
               case f.enabled
               when true  then I18n.t("firewall.status.on")
               when false then I18n.t("firewall.status.off")
               else            I18n.t("firewall.status.unknown")
               end
             end
    "#{f.label} #{status}" # i18n: format
  end

  private def line(server : Beryl::Server, ip : String, wanted : String?, dry_run : Bool) : String
    fqdn = server.fqdn
    current = server.edge_firewall(ip)
    status = status_text(current)
    return I18n.t("firewall.state", host: fqdn, ip: ip, status: status) unless wanted
    on = wanted == "on"
    pending = to_change(current, on)
    return I18n.t("firewall.nothing_to_do", host: fqdn, ip: ip, status: status) if pending.empty?
    filters = pending.join(", ")
    if dry_run
      return on ? I18n.t("firewall.would_enable", host: fqdn, ip: ip, status: status, filters: filters) : I18n.t("firewall.would_disable", host: fqdn, ip: ip, status: status, filters: filters)
    end
    done = server.edge_firewall!(ip, on).join(", ")
    on ? I18n.t("firewall.enabled", host: fqdn, ip: ip, filters: done) : I18n.t("firewall.disabled", host: fqdn, ip: ip, filters: done)
  end
end
