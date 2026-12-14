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
    def edge_firewall(ip : String) : FirewallState
      OvhFirewall.state(client, ip, trace)
    end

    def edge_firewall!(ip : String, enabled : Bool) : Array(String)
      OvhFirewall.set(client, ip, OvhFirewall.state(client, ip, trace), enabled, trace)
    end

    # OVH pose le reverse par IP (ou par bloc) : `ref` est sans effet.
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
      target = fqdn.ends_with?(".") ? fqdn : "#{fqdn}."
      # IPv6 : OVH gère le reverse au niveau du BLOC déclaré pour le serveur —
      # le path porte le bloc, `ipReverse` l'adresse précise. Ce bloc est le
      # plus souvent un /64, MAIS une Kimsufi n'a qu'un /128 (constaté sur une
      # KS-C le 5 oct. 2026 : le /64 dérivé → 404 « service does not exist »).
      # D'où : bloc déclaré (`block`, lu dans /dedicated/server/{sn}/ips) en
      # priorité, /64 dérivé de l'adresse à défaut. IPv4 : bloc == adresse.
      #
      # L'encodage du `/` du bloc (`…::/64` → `%2F`) est fait par le shard
      # api-ovh ≥ 0.7.3 (`encode_ip`) — on lui passe le bloc nu.
      path_ip = ip.includes?(':') ? (block || Beryl::CLI::DnsSetup.ipv6_block_64(ip)) : ip
      client.ips.set_reverse(ip: path_ip, reverse: target, ip_reverse: ip)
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
