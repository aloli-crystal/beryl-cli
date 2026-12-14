require "api-ovh/ovh_api"
require "../adapter"
require "../providers"
require "./ovh_firewall"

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

    # Client signé (HMAC) : clés de l'application et consumer key, point
    # d'entrée `OVH_ENDPOINT` (défaut : eu).
    client(OvhApi::Client) do
      endpoint = optional_env("OVH_ENDPOINT") || "eu"
      OvhApi::Client.new(
        application_key: required_env("OVH_APPLICATION_KEY"),
        application_secret: required_env("OVH_APPLICATION_SECRET"),
        consumer_key: required_env("OVH_CONSUMER_KEY"),
        endpoint: Beryl::Providers::Ovh.endpoint_symbol(endpoint) ||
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

    # --- Identifiants : ceux du provider, source unique ---

    def bootstrap_credentials(env : Hash(String, String), force_regen : Bool = false, interactive : Bool = true) : Hash(String, String)
      meta.bootstrap_credentials_if_needed(env, force_regen: force_regen, interactive: interactive)
    end

    def bootstrap_plan : String?
      "appel `POST /auth/credential` avec #{meta.required_access_rules.size} droits → URL de validation à ouvrir dans le navigateur" # i18n: aide add-provider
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

    # Filtres d'OVH sur l'IP (`OvhFirewall`) : dédiés et VPS, par `/ip`.
    def edge_firewall(ip : String) : FirewallState
      OvhFirewall.state(client, ip, trace)
    end

    def edge_firewall!(ip : String, enabled : Bool) : Array(String)
      OvhFirewall.set(client, ip, OvhFirewall.state(client, ip, trace), enabled, trace)
    end

    # OVH pose le reverse par IP (ou par bloc) : `ref` est sans effet.
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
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
