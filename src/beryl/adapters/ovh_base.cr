require "../adapter"
require "../providers"

module Beryl::Adapter
  # Base commune des adaptateurs OVHcloud : serveurs dédiés (`Ovh`) et VPS
  # (`OvhVps`). Ils partagent le compte (identifiants, client), les clés
  # SSH, la référence (`ovh.service_name`), le reverse DNS (`/ip`) et les
  # zones DNS (`/domain/zone`). `dns_provider: ovh` désigne `Ovh`.
  # Tout le reste diffère d'un produit à l'autre
  # (adoc/provider-adapters-architecture.adoc, « Décisions »).
  #
  # Transition : ce qui est lu par `Beryl::Providers::Ovh`, construit sur
  # le même client, y reste tant que les commandes n'ont pas migré.
  abstract class OvhBase < Abstract
    include Compute
    include Dns

    api_error OvhApi::Error
    client(OvhApi::Client) { Beryl::CLI::Credentials.ovh_client }

    # --- Identifiants : ceux du provider, source unique ---

    def bootstrap_credentials(env : Hash(String, String), force_regen : Bool = false, interactive : Bool = true) : Hash(String, String)
      meta.bootstrap_credentials_if_needed(env, force_regen: force_regen, interactive: interactive)
    end

    def credentials : Array(Beryl::EnvVarSpec)
      meta.credentials_env_vars
    end

    def help_details : String?
      meta.credentials_help_details
    end

    def help_url : String?
      meta.credentials_help_url
    end

    # --- Référence : `ovh.service_name`, ou le nom OVH d'un serveur neuf ---

    def ref_field : String
      "service_name"
    end

    def server_ref(host : Beryl::Config::ResolvedHost) : ServerRef?
      host.ovh_service_name.try { |sn| ServerRef.new(name, sn) }
    end

    # --- DNS : un rrset est l'ensemble des enregistrements (subDomain, fieldType) ---

    def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
      legacy.zone_records(zone, name, type)
    end

    # OVH ne publie une modification qu'au rafraîchissement de la zone.
    def refresh_zone!(zone : String) : Nil
      legacy.refresh_zone(zone)
    end

    def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
      legacy.replace_rrset(zone, name, type, values, ttl)
    end

    # --- Commun aux deux produits ---

    def reverse_dns!(ip : String, fqdn : String, block : String? = nil) : Nil
      legacy.set_reverse(ip, fqdn, block)
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      legacy.list_ssh_keys
    end

    # Provider sans client : métadonnées et amorçage des identifiants,
    # utilisables avant que ceux-ci existent (`beryl init`).
    protected def meta : Beryl::Providers::Ovh
      Beryl::Providers::Ovh.new
    end

    # Provider sur le client de l'adaptateur : appels à l'API.
    protected def legacy : Beryl::Providers::Ovh
      Beryl::Providers::Ovh.new(client)
    end
  end
end
