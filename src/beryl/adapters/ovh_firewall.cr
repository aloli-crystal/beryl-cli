require "uri"
require "api-ovh/ovh_api"
require "../adapter"
require "../i18n"

module Beryl::Adapter
  # Filtres réseau d'OVH en amont d'une IPv4 publique (`edge_firewall`) :
  #
  # * mode pare-feu de la protection GAME (`/ip/{ip}/game/{ip}`,
  #   `firewallModeEnabled`) : en UDP, seul passe ce qui correspond aux
  #   règles de jeu, plus les réponses à un échange déjà ouvert. Bloque par
  #   exemple la poignée de main WireGuard lancée par le pair (constaté sur
  #   un GAME-1, 1er déc. 2026) ;
  # * pare-feu réseau (Edge Network Firewall, `/ip/{ip}/firewall/{ip}`,
  #   `enabled`), s'il a été créé pour l'IP.
  #
  # Les règles enregistrées chez OVH sont gardées quand un filtre est coupé.
  # L'absorption anti-DDoS (`/ip/{ip}/mitigation`) ne se coupe pas et
  # n'agit que pendant une attaque : elle n'est que lue (remarque).
  module OvhFirewall
    extend self

    # Les deux filtres, dans l'ordre d'affichage : clé des libellés,
    # segment du chemin de l'API, champ de l'état.
    FILTERS = [
      {key: "game", segment: "game", field: "firewallModeEnabled"},
      {key: "edge", segment: "firewall", field: "enabled"},
    ]

    # Bloc de l'IP dans le chemin de l'API (`141.94.97.138/32`, `/` encodé).
    # Pur.
    def block(ip : String) : String
      URI.encode_path_segment("#{ip}/32")
    end

    # Chemin d'un filtre pour l'IP (`segment` : `game` ou `firewall`). Pur.
    def path(ip : String, segment : String) : String
      "/ip/#{block(ip)}/#{segment}/#{ip}"
    end

    # État des deux filtres et de l'absorption anti-DDoS.
    def state(client : OvhApi::Client, ip : String, trace : IO? = nil) : FirewallState
      filters = FILTERS.map { |f| filter(client, ip, f[:key], f[:segment], f[:field], trace) }
      mitigated, error = list(client, "/ip/#{block(ip)}/mitigation", trace)
      note = if error
               I18n.t("adapter.ovh.firewall.mitigation.error", message: error)
             elsif mitigated.includes?(ip)
               I18n.t("adapter.ovh.firewall.mitigation.on")
             else
               I18n.t("adapter.ovh.firewall.mitigation.off")
             end
      FirewallState.new(filters, [note])
    end

    # Pose l'état voulu sur les filtres présents qui en diffèrent. Rend les
    # libellés des filtres changés (vide : rien à faire).
    def set(client : OvhApi::Client, ip : String, current : FirewallState, on : Bool, trace : IO? = nil) : Array(String)
      done = [] of String
      FILTERS.zip(current.filters) do |f, state|
        next unless state.to_change?(on)
        call(client, "PUT", path(ip, f[:segment]), trace, {f[:field] => on})
        done << state.label
      end
      done
    end

    # Un filtre : absent si l'IP n'est pas dans la liste d'OVH.
    private def filter(client : OvhApi::Client, ip : String, key : String, segment : String, field : String, trace : IO?) : FirewallFilter
      label = key == "game" ? I18n.t("adapter.ovh.firewall.filter.game") : I18n.t("adapter.ovh.firewall.filter.edge")
      listed, error = list(client, "/ip/#{block(ip)}/#{segment}", trace)
      return FirewallFilter.new(label, false, nil, error) if error
      return FirewallFilter.new(label, false, nil) unless listed.includes?(ip)
      FirewallFilter.new(label, true, call(client, "GET", path(ip, segment), trace).try(&.[field]?.try(&.as_bool?)))
    end

    # Liste d'IP rendue par l'API, et le message d'OVH s'il a répondu 404
    # (liste alors vide, à ne pas lire comme « absent »).
    private def list(client : OvhApi::Client, path : String, trace : IO?) : {Array(String), String?}
      {call(client, "GET", path, trace).try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String, nil}
    rescue ex : OvhApi::NotFound
      {[] of String, ex.message.to_s}
    end

    # Appel à l'API ; avec `trace`, écrit la requête puis la réponse (JSON
    # indenté) ou l'erreur, telle qu'OVH l'a rendue.
    private def call(client : OvhApi::Client, method : String, path : String, trace : IO?, body = nil) : JSON::Any?
      return client.call(method, path, body: body) unless trace
      trace.puts body ? I18n.t("adapter.ovh.debug.request_body", method: method, path: path, body: body.to_json) : I18n.t("adapter.ovh.debug.request", method: method, path: path)
      begin
        response = client.call(method, path, body: body)
      rescue ex : OvhApi::Error
        trace.puts I18n.t("adapter.ovh.debug.error", message: ex.message)
        raise ex
      end
      trace.puts response ? response.to_pretty_json : I18n.t("adapter.ovh.debug.empty")
      response
    end
  end
end
