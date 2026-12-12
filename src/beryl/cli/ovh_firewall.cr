require "option_parser"
require "uri"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "../i18n"

# Sous-commande `beryl ovh-firewall <portée> [on|off] [--apply] [--debug]` : filtres
# réseau d'OVH en amont des serveurs, sur leur IPv4 publique.
#
# * mode pare-feu de la protection GAME (`/ip/{ip}/game/{ip}`,
#   `firewallModeEnabled`) : en UDP, seul passe ce qui correspond aux règles
#   de jeu, plus les réponses à un échange déjà ouvert. Bloque par exemple la
#   poignée de main WireGuard lancée par le pair (constaté sur un GAME-1,
#   1er déc. 2026) ;
# * pare-feu réseau (Edge Network Firewall, `/ip/{ip}/firewall/{ip}`,
#   `enabled`), s'il a été créé pour l'IP.
#
# `off` coupe les deux (le filtrage se fait par pf, sur le serveur) ; `on` les
# remet. Les règles enregistrées chez OVH sont gardées, seulement inactives.
# L'absorption anti-DDoS (`/ip/{ip}/mitigation`) ne se coupe pas et n'agit
# que pendant une attaque.
#
# Sans on/off : état (lecture seule) ; on/off : essai à blanc, `--apply` pour
# agir. Seuls les serveurs OVH avec `inventory.ipv4` (`beryl info --refresh`).
module Beryl::CLI::OvhFirewall
  extend self

  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  STATES = {"on", "off"}

  # `--debug` : chaque requête et sa réponse brute, écrites ici (sortie
  # d'erreur ; nil : rien).
  @@trace : IO? = nil

  def trace=(io : IO?) : IO?
    @@trace = io
  end

  # Un filtre d'OVH sur une IP : absent de la liste rendue par OVH (`present`
  # faux), actif ou non (`enabled` nil si la réponse ne porte pas le champ).
  # `error` : OVH a répondu 404 à la lecture, message tel quel ; rien n'est
  # déduit (ni absent, ni coupé) et rien n'est changé.
  record Filter, present : Bool, enabled : Bool?, error : String? = nil

  # Les deux filtres d'une IP, et l'absorption anti-DDoS (lecture seule :
  # `mitigation` vrai si l'IP est en cours d'absorption, auto ou permanente ;
  # `mitigation_error` : réponse 404 d'OVH, telle quelle).
  record State, game : Filter, edge : Filter, mitigation : Bool, mitigation_error : String? = nil

  # Bloc de l'IP dans le chemin de l'API (`141.94.97.138/32`, `/` encodé). Pur.
  def block(ip : String) : String
    URI.encode_path_segment("#{ip}/32")
  end

  def game_path(ip : String) : String
    "/ip/#{block(ip)}/game/#{ip}"
  end

  def edge_path(ip : String) : String
    "/ip/#{block(ip)}/firewall/#{ip}"
  end

  # Mode pare-feu GAME : absent si l'IP n'est pas dans la liste d'OVH.
  def game(client : OvhApi::Client, ip : String) : Filter
    listed, error = list(client, "/ip/#{block(ip)}/game")
    return Filter.new(false, nil, error) if error
    return Filter.new(false, nil) unless listed.includes?(ip)
    Filter.new(true, call(client, "GET", game_path(ip)).try(&.["firewallModeEnabled"]?.try(&.as_bool?)))
  end

  # Pare-feu réseau : absent si l'IP n'est pas dans la liste d'OVH.
  def edge(client : OvhApi::Client, ip : String) : Filter
    listed, error = list(client, "/ip/#{block(ip)}/firewall")
    return Filter.new(false, nil, error) if error
    return Filter.new(false, nil) unless listed.includes?(ip)
    Filter.new(true, call(client, "GET", edge_path(ip)).try(&.["enabled"]?.try(&.as_bool?)))
  end

  def state(client : OvhApi::Client, ip : String) : State
    mitigated, error = list(client, "/ip/#{block(ip)}/mitigation")
    State.new(game(client, ip), edge(client, ip), mitigated.includes?(ip), error)
  end

  # Pose l'état voulu sur les filtres présents qui en diffèrent. Rend les
  # libellés des filtres changés (vide : rien à faire).
  def set(client : OvhApi::Client, ip : String, current : State, on : Bool) : Array(String)
    done = [] of String
    if current.game.present && current.game.enabled != on
      call(client, "PUT", game_path(ip), {"firewallModeEnabled" => on})
      done << I18n.t("ovh-firewall.filter.game")
    end
    if current.edge.present && current.edge.enabled != on
      call(client, "PUT", edge_path(ip), {"enabled" => on})
      done << I18n.t("ovh-firewall.filter.edge")
    end
    done
  end

  # Filtres présents qui diffèrent de l'état voulu (libellés). Pur.
  def to_change(current : State, on : Bool) : Array(String)
    labels = [] of String
    labels << I18n.t("ovh-firewall.filter.game") if current.game.present && current.game.enabled != on
    labels << I18n.t("ovh-firewall.filter.edge") if current.edge.present && current.edge.enabled != on
    labels
  end

  # « mode pare-feu GAME actif, pare-feu réseau absent ». Pur.
  def status_text(current : State) : String
    mitigation = if error = current.mitigation_error
                   I18n.t("ovh-firewall.mitigation.error", message: error)
                 else
                   current.mitigation ? I18n.t("ovh-firewall.mitigation.on") : I18n.t("ovh-firewall.mitigation.off")
                 end
    [filter_text(I18n.t("ovh-firewall.filter.game"), current.game), filter_text(I18n.t("ovh-firewall.filter.edge"), current.edge), mitigation].join(", ")
  end

  private def filter_text(label : String, f : Filter) : String
    status = if error = f.error
               I18n.t("ovh-firewall.status.error", message: error)
             elsif !f.present
               I18n.t("ovh-firewall.status.absent")
             else
               case f.enabled
               when true  then I18n.t("ovh-firewall.status.on")
               when false then I18n.t("ovh-firewall.status.off")
               else            I18n.t("ovh-firewall.status.unknown")
               end
             end
    "#{label} #{status}" # i18n: format
  end

  # Liste d'IP rendue par l'API, et le message d'OVH s'il a répondu 404
  # (liste alors vide, à ne pas lire comme « absent »).
  private def list(client : OvhApi::Client, path : String) : {Array(String), String?}
    {call(client, "GET", path).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String, nil}
  rescue ex : OvhApi::NotFound
    {[] of String, ex.message.to_s}
  end

  # Appel à l'API ; en `--debug`, trace la requête puis la réponse (JSON
  # indenté) ou l'erreur, telle qu'OVH l'a rendue.
  private def call(client : OvhApi::Client, method : String, path : String, body = nil) : JSON::Any?
    out = @@trace
    return client.call(method, path, body: body) unless out
    out.puts body ? I18n.t("ovh-firewall.debug.request_body", method: method, path: path, body: body.to_json) : I18n.t("ovh-firewall.debug.request", method: method, path: path)
    begin
      response = client.call(method, path, body: body)
    rescue ex : OvhApi::Error
      out.puts I18n.t("ovh-firewall.debug.error", message: ex.message)
      raise ex
    end
    out.puts response ? response.to_pretty_json : I18n.t("ovh-firewall.debug.empty")
    response
  end

  def run(config_root : String, args : Array(String)) : Int32
    dry_run = true
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("ovh-firewall.usage")
      p.on("--apply", I18n.t("ovh-firewall.option.apply")) { dry_run = false }
      p.on("--debug", I18n.t("ovh-firewall.option.debug")) { self.trace = STDERR }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, values = Beryl::CLI::Scope.args("ovh-firewall", positional, I18n.t("ovh-firewall.values_label")) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("ovh-firewall.missing_scope")
      return EXIT_USAGE
    end
    wanted = values.first?
    if values.size > 1 || (wanted && !STATES.includes?(wanted))
      STDERR.puts I18n.t("ovh-firewall.bad_state", values: values.join(","))
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("ovh-firewall", root, scope, I18n.t("ovh-firewall.no_ovh_server")) { |h| h.provider == "ovh" && !h.inventory.ipv4.nil? } || return EXIT_USAGE

    code = EXIT_OK
    hosts.group_by(&.account_name).each do |account, group|
      root.env_file.apply_all_to_env(account.to_s, overwrite: true) if account
      client = Beryl::CLI::Credentials.ovh_client
      group.each do |h|
        ip = h.inventory.ipv4.not_nil!
        begin
          puts line(h.fqdn, ip, client, wanted, dry_run)
        rescue ex : OvhApi::Error
          STDERR.puts I18n.t("ovh-firewall.api_error", host: h.fqdn, message: ex.message)
          STDERR.puts I18n.t("ovh-firewall.regen_hint", account: h.account_name) if ex.message.to_s.includes?("not been granted")
          code = EXIT_API_ERROR
        end
      end
    end
    puts "\n#{I18n.t("ovh-firewall.apply_hint", scope: scope, state: wanted)}" if wanted && dry_run
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  private def line(fqdn : String, ip : String, client : OvhApi::Client, wanted : String?, dry_run : Bool) : String
    current = state(client, ip)
    status = status_text(current)
    return I18n.t("ovh-firewall.state", host: fqdn, ip: ip, status: status) unless wanted
    on = wanted == "on"
    pending = to_change(current, on)
    return I18n.t("ovh-firewall.nothing_to_do", host: fqdn, ip: ip, status: status) if pending.empty?
    filters = pending.join(", ")
    if dry_run
      return on ? I18n.t("ovh-firewall.would_enable", host: fqdn, ip: ip, status: status, filters: filters) : I18n.t("ovh-firewall.would_disable", host: fqdn, ip: ip, status: status, filters: filters)
    end
    done = set(client, ip, current, on).join(", ")
    on ? I18n.t("ovh-firewall.enabled", host: fqdn, ip: ip, filters: done) : I18n.t("ovh-firewall.disabled", host: fqdn, ip: ip, filters: done)
  end
end
