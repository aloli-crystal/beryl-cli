require "api-ovh/ovh_api"
require "../adapter"
require "../i18n"

module Beryl::Adapter
  # Filtres réseau d'OVH en amont d'une IP publique (`edge_firewall`) :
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
  #
  # Le chemin porte le BLOC de l'IP : `/32` pour une IPv4 ; pour une IPv6,
  # le bloc que l'appelant a lu chez OVH (`inventory.ipv6_block`), jamais
  # déduit de l'adresse (sa taille change d'un produit à l'autre). Les
  # filtres du bloc IPv6 se lisent et se règlent à part de ceux de l'IPv4 :
  # sur han (18 déc. 2026), filtres IPv4 coupés, l'IPv6 était encore
  # filtrée en amont et beryl ne regardait que l'IPv4.
  module OvhFirewall
    extend self

    # Les deux filtres, dans l'ordre d'affichage : clé des libellés,
    # segment du chemin de l'API, champ de l'état.
    FILTERS = [
      {key: "game", segment: "game", field: "firewallModeEnabled"},
      {key: "edge", segment: "firewall", field: "enabled"},
    ]

    # Bloc de l'IP dans le chemin de l'API, `/` encodé
    # (`141.94.97.138%2F32`, `2001:db8::%2F64`) ; les `:` restent bruts,
    # comme dans le shard api-ovh (`encode_ip`). IPv4 : `/32` ; IPv6 : le
    # bloc donné, obligatoire. Pur.
    def block(ip : String, ipv6_block : String? = nil) : String
      cidr = if ip.includes?(':')
               ipv6_block || raise Error.new(I18n.t("adapter.ovh.firewall.no_ipv6_block", ip: ip))
             else
               "#{ip}/32"
             end
      cidr.gsub('/', "%2F")
    end

    # Chemin d'un filtre pour l'IP (`segment` : `game` ou `firewall`). Pur.
    def path(ip : String, segment : String, ipv6_block : String? = nil) : String
      "/ip/#{block(ip, ipv6_block)}/#{segment}/#{ip}"
    end

    # État des deux filtres et de l'absorption anti-DDoS.
    def state(client : OvhApi::Client, ip : String, trace : IO? = nil, ipv6_block : String? = nil) : FirewallState
      filters = FILTERS.map { |f| filter(client, ip, ipv6_block, f[:key], f[:segment], f[:field], trace) }
      mitigated, error = list(client, "/ip/#{block(ip, ipv6_block)}/mitigation", trace)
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
    def set(client : OvhApi::Client, ip : String, current : FirewallState, on : Bool, trace : IO? = nil, ipv6_block : String? = nil) : Array(String)
      done = [] of String
      FILTERS.zip(current.filters) do |f, state|
        next unless state.to_change?(on)
        call(client, "PUT", path(ip, f[:segment], ipv6_block), trace, {f[:field] => on})
        done << state.label
      end
      done
    end

    # Un filtre : absent si l'IP n'est pas dans la liste d'OVH.
    private def filter(client : OvhApi::Client, ip : String, ipv6_block : String?, key : String, segment : String, field : String, trace : IO?) : FirewallFilter
      label = key == "game" ? I18n.t("adapter.ovh.firewall.filter.game") : I18n.t("adapter.ovh.firewall.filter.edge")
      listed, error = list(client, "/ip/#{block(ip, ipv6_block)}/#{segment}", trace)
      return FirewallFilter.new(label, false, nil, error) if error
      return FirewallFilter.new(label, false, nil) unless listed.includes?(ip)
      FirewallFilter.new(label, true, call(client, "GET", path(ip, segment, ipv6_block), trace).try(&.[field]?.try(&.as_bool?)))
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
