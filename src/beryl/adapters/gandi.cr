require "../adapter"
require "../providers"

module Beryl::Adapter
  # Adaptateur Gandi LiveDNS : DNS seulement, aucun serveur.
  #
  # Transition : lecture et écriture des rrsets passent par
  # `Beryl::Providers::Gandi`, construit sur le même client, que
  # `beryl dns` et la primitive `dns-record` utilisent encore.
  class Gandi < Abstract
    include Dns

    adapter :gandi, "Gandi LiveDNS"
    api_error GandiApi::ApiError
    client(GandiApi::Client) { GandiApi::Client.new(token: env_value(TOKEN_VAR).presence || raise AuthError.new(name, TOKEN_VAR)) }

    TOKEN_VAR = "GANDI_PAT"

    # --- Identifiants : ceux du provider, source unique ---

    def credentials : Array(Beryl::EnvVarSpec)
      meta.credentials_env_vars
    end

    def help_details : String?
      meta.credentials_help_details
    end

    def help_url : String?
      meta.credentials_help_url
    end

    # --- DNS ---

    def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
      legacy.zone_records(zone, name, type)
    end

    def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
      legacy.replace_rrset(zone, name, type, values, ttl)
    end

    # Gandi LiveDNS propage de lui-même : `refresh_zone!` reste sans effet.

    # Provider sans client : métadonnées, lisibles avant que les
    # identifiants existent (`beryl init`).
    private def meta : Beryl::Providers::Gandi
      Beryl::Providers::Gandi.new
    end

    # Provider sur le client de l'adaptateur : appels à l'API.
    private def legacy : Beryl::Providers::Gandi
      Beryl::Providers::Gandi.new(client)
    end
  end
end
