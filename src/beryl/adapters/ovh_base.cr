require "api-ovh/ovh_api"
require "../adapter"
require "../cli/dns_setup"
require "./ovh_firewall"

module Beryl::Adapter
  # Base commune des adaptateurs OVHcloud : serveurs dédiés (`Ovh`) et VPS
  # (`OvhVps`). Ils partagent le compte (identifiants, client), les clés
  # SSH, la référence (`ovh.service_name`), le reverse DNS (`/ip`) et les
  # zones DNS (`/domain/zone`). `dns_provider: ovh` désigne `Ovh`.
  # Tout le reste diffère d'un produit à l'autre
  # (adoc/provider-adapters-architecture.adoc, « Décisions »).
  # Identifiants et consumer key : `ovh_account.cr`.
  abstract class OvhBase < Abstract
    include Compute
    include Dns

    # Client signé (HMAC) : clés de l'application et consumer key, point
    # d'entrée `OVH_ENDPOINT` (défaut : eu).
    client(OvhApi::Client) do
      endpoint = optional_env("OVH_ENDPOINT") || "eu"
      OvhApi::Client.new(
        application_key: required_env("OVH_APPLICATION_KEY"),
        application_secret: required_env("OVH_APPLICATION_SECRET"),
        consumer_key: required_env("OVH_CONSUMER_KEY"),
        endpoint: OvhBase.endpoint_symbol(endpoint) ||
                  raise(Error.new(I18n.t("adapter.ovh.bad_endpoint", endpoint: endpoint.inspect))),
      )
    end

    # Erreurs de l'API traduites en `ApiError` ; un refus faute de droits
    # de la clé (« not been granted ») en `Forbidden`, pour que la commande
    # propose de la régénérer.
    def guard(&)
      yield
    rescue ex : OvhApi::Error
      raise Forbidden.new(name, ex.message, ex) if ex.message.to_s.includes?("not been granted") # i18n: texte d'OVH cherché
      raise ApiError.new(name, ex.message, ex)
    end

    # --- Référence : `ovh.service_name`, ou le nom OVH d'un serveur neuf ---

    def ref_field : String
      "service_name"
    end

    def server_ref(host : Beryl::Config::ResolvedHost) : ServerRef?
      host.ovh_service_name.try { |sn| ServerRef.new(name, sn) }
    end

    # --- DNS : un rrset est l'ensemble des enregistrements (subDomain, fieldType) ---

    # Un appel par enregistrement (l'API OVH liste des identifiants). Le
    # filtre par nom est REFAIT ici : un `subDomain` vide n'est pas un
    # filtre sûr côté OVH, et un rrset mal filtré serait vidé à tort.
    def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
      domains = client.domains
      domains.records(zone, field_type: type, sub_domain: name.try { |n| n.empty? ? nil : n }).compact_map do |id|
        rec = domains.record(zone, id)
        next if name && rec.sub_domain.downcase != name.downcase
        next if type && rec.field_type != type
        Beryl::DnsEntry.new(rec.sub_domain, rec.field_type, rec.target, rec.ttl == 0 ? nil : rec.ttl)
      end
    end

    # OVH ne publie une modification qu'au rafraîchissement de la zone.
    def refresh_zone!(zone : String) : Nil
      client.domains.refresh(zone)
    end

    # Chez OVH, un enregistrement par valeur : on supprime ceux qui ne
    # figurent pas dans `values` (doublons compris) et on crée les manquants.
    def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
      domains = client.domains
      existing = domains.records(zone, field_type: type, sub_domain: name.empty? ? nil : name)
        .map { |id| domains.record(zone, id) }
        .select { |r| r.sub_domain.downcase == name.downcase && r.field_type == type }
      kept = [] of String
      existing.each do |rec|
        if values.any? { |v| Beryl::DnsZone.same?(type, v, rec.target) } && kept.none? { |k| Beryl::DnsZone.same?(type, k, rec.target) }
          kept << rec.target
        else
          domains.delete_record(zone, rec.id)
        end
      end
      values.each do |v|
        next if kept.any? { |k| Beryl::DnsZone.same?(type, k, v) }
        domains.create_record(zone, type, name, v, ttl: ttl)
        kept << v
      end
    end

    # --- Commun aux deux produits ---

    # Filtres d'OVH sur l'IP (`OvhFirewall`) : dédiés et VPS, par `/ip`.
    def edge_firewall(ip : String, ipv6_block : String? = nil) : FirewallState
      OvhFirewall.state(client, ip, trace, ipv6_block)
    end

    def edge_firewall!(ip : String, enabled : Bool, ipv6_block : String? = nil) : Array(String)
      OvhFirewall.set(client, ip, OvhFirewall.state(client, ip, trace, ipv6_block), enabled, trace, ipv6_block)
    end

    # OVH pose le reverse par BLOC : le chemin porte le bloc, `ipReverse`
    # l'adresse précise (IPv4 : bloc == adresse). La taille du bloc IPv6
    # change d'un produit à l'autre (/56, /64, /128 d'une Kimsufi ou d'un
    # VPS) : beryl ne la déduit JAMAIS de l'adresse. C'est `block`, lu chez
    # OVH par l'appelant, sinon la réponse d'OVH (`ipv6_service_block`).
    #
    # L'encodage du `/` du bloc (`…::/64` → `%2F`) est fait par le shard
    # api-ovh ≥ 0.7.3 (`encode_ip`) — on lui passe le bloc nu.
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
      target = fqdn.ends_with?(".") ? fqdn : "#{fqdn}."
      path_ip = ip.includes?(':') ? (block || ipv6_service_block(ref, ip)) : ip
      client.ips.set_reverse(ip: path_ip, reverse: target, ip_reverse: ip)
    end

    # Bloc qui contient `ip` parmi ceux qu'OVH route vers le serveur
    # (`GET /ip?routedTo.serviceName=…`) ; le plus petit s'il y en a
    # plusieurs. Aucun : erreur, plutôt qu'un bloc supposé.
    private def ipv6_service_block(ref : ServerRef, ip : String) : String
      blocks = client.call("GET", "/ip", query: {"routedTo.serviceName" => ref.value})
        .try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      blocks.select { |b| OvhBase.ipv6_block_includes?(b, ip) }.max_by?(&.partition('/')[2].to_i) ||
        raise Error.new(I18n.t("adapter.ovh.no_ip_block", ip: ip, server: ref.value, blocks: blocks.join(", ").presence || "-"))
    end

    # Vrai si le bloc IPv6 (`2001:db8::/64`) contient l'adresse. Pur.
    def self.ipv6_block_includes?(block : String, ip : String) : Bool
      base, _, len = block.partition('/')
      prefix = len.to_i?
      return false unless prefix && 0 <= prefix <= 128
      network, address = ipv6_bits(base), ipv6_bits(ip)
      return false unless network && address
      network[0, prefix] == address[0, prefix]
    end

    # Les 128 bits d'une IPv6, en texte ; nil si ce n'en est pas une.
    private def self.ipv6_bits(address : String) : String?
      fields = Socket::IPAddress.parse_v6_fields?(address) || return
      fields.join(&.to_s(2).rjust(16, '0'))
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      c = client
      names = c.ssh_keys.list
      names.map do |name|
        # L'API OVH oblige un GET supplémentaire par clé pour
        # récupérer le contenu. Coûteux si beaucoup de clés, mais
        # simple et suffisant pour le volume typique (1 à 5 clés).
        full = c.ssh_keys.get(name)
        Beryl::SshKeyInfo.new(id: name, name: name, public_key: full.key)
      end
    end
  end
end

require "./ovh_account"
