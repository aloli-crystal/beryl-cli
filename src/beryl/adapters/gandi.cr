require "api-gandi"
require "../adapter"

module Beryl::Adapter
  # Adaptateur Gandi LiveDNS (API v5) : DNS seulement, aucun serveur. Le
  # reverse DNS relève de l'hébergeur qui possède le bloc d'IP.
  class Gandi < Abstract
    include Dns

    adapter :gandi, "Gandi LiveDNS"
    api_error GandiApi::ApiError
    client(GandiApi::Client) { GandiApi::Client.new(token: credential(:token)) }
    credential :token, env: "GANDI_PAT", secret: true,
      help: "Personal Access Token Gandi avec la permission « Gérer la configuration technique des domaines »"
    help_url "https://admin.gandi.net/organizations/ (Paramètres du compte → Personal Access Tokens → créer un token avec « Gérer la configuration technique des domaines »)"

    def help_details : String?
      "Beryl appelle l'API Gandi LiveDNS v5 :\n" \
      "  GET/PUT  /v5/livedns/domains/<zone>/records/...\n" \
      "Le PAT doit porter la permission « Gérer la configuration technique des domaines » sur l'organisation du domaine."
    end

    # --- DNS ---

    # Un rrset Gandi porte toutes ses valeurs ; le sommet s'y nomme `@`.
    def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
      rrsets = if name && type
                 [client.livedns.get_record(zone, name, type)].compact
               else
                 client.livedns.list_records(zone)
               end
      rrsets.flat_map do |rr|
        sub = rr.name == "@" ? "" : rr.name
        next [] of Beryl::DnsEntry if (name && sub.downcase != name.downcase) || (type && rr.type != type)
        rr.values.map { |v| Beryl::DnsEntry.new(sub, rr.type, v, rr.ttl) }
      end
    end

    # PUT du rrset entier (création ou remplacement) ; DELETE s'il n'a plus
    # de valeur (absent : rien à faire).
    def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
      if values.empty?
        begin
          client.livedns.delete_record(zone, name, type)
        rescue GandiApi::NotFound
        end
      else
        client.livedns.ensure_record(zone, type, name, values, ttl || GandiApi::Endpoints::LiveDns::DEFAULT_TTL)
      end
    end

    # Gandi LiveDNS propage de lui-même : `refresh_zone!` reste sans effet.
  end
end
