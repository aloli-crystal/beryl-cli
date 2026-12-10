module Beryl::Adapter
  # Capacité « zone DNS ». Choisie par `dns_provider:` (ADR-014), qui peut
  # différer de l'hébergeur des serveurs.
  module Dns
    # Crée ou met à jour un enregistrement ; idempotent.
    abstract def ensure_record!(zone : String, type : String, sub : String, target : String) : Nil

    # Propage la zone ; sans effet chez qui n'en a pas besoin.
    def refresh_zone!(zone : String) : Nil
    end

    def delete_record!(zone : String, type : String, sub : String, target : String) : Nil
      raise Unsupported.new(name, "delete_record!") # i18n: nom de verbe
    end

    def records(zone : String) : Array(DnsRecord)
      raise Unsupported.new(name, "records") # i18n: nom de verbe
    end
  end
end
