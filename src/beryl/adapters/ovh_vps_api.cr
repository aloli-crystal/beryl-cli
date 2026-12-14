module Beryl::Adapter
  # Appels à l'API des VPS d'OVH (`/vps/*`) et à l'historique des courriels
  # du compte (`/me/notification/email`), où arrive le mot de passe du
  # rescue (cf. adoc/vps-support.adoc).
  class OvhVps < OvhBase
    # État du VPS déclaré par OVH (« running », « rescued », « stopped »…).
    def vps_state(service_name : String) : String?
      client.call("GET", "/vps/#{service_name}").try(&.["state"]?).try(&.as_s?)
    end

    # Mode de démarrage du VPS : « rescue » pour le rescue, « local »
    # pour le disque.
    def vps_netboot!(service_name : String, mode : String) : Nil
      client.call("PUT", "/vps/#{service_name}", body: {"netbootMode" => mode})
      nil
    end

    # Liste les `serviceName` de tous les VPS du compte (`GET /vps`). Sert
    # à `beryl scan --discover`.
    def vps_names : Array(String)
      client.call("GET", "/vps").try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
    end

    # Ce qu'OVH déclare d'un VPS, pour le squelette de `scan --discover` :
    # modèle, zone, nom affiché, IPv4, IPv6 et sa passerelle. Un champ
    # absent reste à nil (jamais de valeur inventée).
    def vps_detail(service_name : String) : NamedTuple(commercial: String?, datacenter: String?, display_name: String?,
      ipv4: String?, ipv6: String?, ipv6_gateway: String?)
      vps = client.call("GET", "/vps/#{service_name}")
      display = vps.try(&.["iam"]?).try(&.["displayName"]?).try(&.as_s?) ||
                vps.try(&.["displayName"]?).try(&.as_s?)
      ips = client.call("GET", "/vps/#{service_name}/ips").try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      ipv6 = ips.find(&.includes?(':'))
      gateway = ipv6.try do |ip|
        client.call("GET", "/vps/#{service_name}/ips/#{URI.encode_path_segment(ip)}")
          .try(&.["gateway"]?).try(&.as_s?).presence
      rescue
        nil
      end
      {
        commercial:   vps.try(&.["model"]?).try(&.["name"]?).try(&.as_s?),
        datacenter:   vps.try(&.["zone"]?).try(&.as_s?).try { |z| OvhVps.vps_zone(z) },
        display_name: (display.nil? || display.empty? || display == service_name) ? nil : display,
        ipv4:         ips.find { |ip| !ip.includes?(':') },
        ipv6:         ipv6.try { |ip| Beryl::Apply::Netif6.canonical(ip.split('/').first) },
        ipv6_gateway: gateway,
      }
    end

    # Vrai si une tâche du VPS est à faire ou en cours (un redémarrage
    # déclenché par le changement de `netbootMode`, par exemple).
    def vps_task_pending?(service_name : String) : Bool
      %w[todo doing].any? do |state|
        ids = client.call("GET", "/vps/#{service_name}/tasks", query: {"state" => state})
        ids.try(&.as_a?).try(&.empty?) == false
      end
    end

    # Redémarre le VPS ; renvoie l'identifiant de la tâche (nil si OVH
    # n'en renvoie pas).
    def vps_reboot!(service_name : String) : String?
      client.call("POST", "/vps/#{service_name}/reboot").try(&.["id"]?).try(&.to_s)
    end

    # Numéros des courriels qu'OVH a envoyés au compte.
    def email_ids : Array(Int64)
      client.call("GET", "/me/notification/email/history").try(&.as_a?).try(&.compact_map(&.as_i64?)) || [] of Int64
    end

    # Un courriel d'OVH : corps, date (RFC 3339) et sujet.
    def email(id : Int64) : NamedTuple(body: String, date: String, subject: String)
      mail = client.call("GET", "/me/notification/email/history/#{id}").not_nil!
      {body: mail["body"].as_s? || "", date: mail["date"].as_s, subject: mail["subject"].as_s? || ""}
    end

    # Secret envoyé par OVH sous forme de lien. Route publique : c'est
    # l'identifiant qui donne l'accès, d'où l'appel non signé.
    def retrieve_secret(id : String) : String?
      client.call("POST", "/secret/retrieve", body: {"id" => id}, auth: false)
        .try(&.["secret"]?).try(&.as_s?).presence
    end

    # Zone d'un VPS réduite à son datacentre : l'API renvoie
    # « Region OpenStack: os-bhs6 » → `bhs6` (forme des serveurs dédiés).
    def self.vps_zone(zone : String) : String
      zone.split(": ").last.strip.lchop("os-")
    end
  end
end
