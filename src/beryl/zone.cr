require "./adapter"

module Beryl
  # Zone DNS, indépendante de l'hébergeur qui la sert : pendant de
  # `Beryl::Server` pour la capacité `Dns` (adoc/provider-adapters-architecture.adoc).
  # L'adaptateur est celui de `dns_provider:` (ADR-014), qui peut différer
  # de l'hébergeur des serveurs.
  #
  # Chaque verbe vérifie la capacité et traduit les erreurs d'API en
  # `Adapter::ApiError`.
  class Zone
    getter name : String
    getter adapter : Adapter::Abstract

    def initialize(@name : String, @adapter : Adapter::Abstract)
    end

    # Zone `name` servie par l'adaptateur `provider` (valeur de
    # `dns_provider:`).
    def self.find(name : String, provider : String) : Zone
      adapter = Adapter.find(provider) || raise Adapter::UnknownAdapter.new(provider, Adapter.provider_names)
      new(name, adapter)
    end

    # Enregistrements, filtrés par nom ("" = sommet) et/ou type.
    def records(rr_name : String? = nil, type : String? = nil) : Array(DnsEntry)
      call("records") { |d| d.records(@name, rr_name, type) }
    end

    # Remplace le rrset (nom, type) par exactement `values` ; vide = supprimé.
    def replace_rrset!(rr_name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
      call("replace_rrset!") { |d| d.replace_rrset!(@name, rr_name, type, values, ttl) }
    end

    # Propage la zone (OVH) ; sans effet ailleurs.
    def refresh! : Nil
      call("refresh_zone!") { |d| d.refresh_zone!(@name) }
    end

    private def call(verb : String, &)
      dns = @adapter.as?(Adapter::Dns) || raise Adapter::Unsupported.new(@adapter.name, verb)
      @adapter.guard { yield dns }
    end
  end
end
