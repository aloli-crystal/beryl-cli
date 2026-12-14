module Beryl::Adapter
  # Lectures de l'API des serveurs dédiés d'OVH, briques de `Ovh#inventory`,
  # `billing`, `public_addresses` et du vRack. Toutes au mieux (best-effort) :
  # nil quand l'API se tait, jamais de valeur inventée.
  class Ovh < OvhBase
    # Inventaire disques déclaré par OVH (`specifications/hardware`). nil si
    # l'API ne répond pas ou n'expose pas `diskGroups`. flash = SSD+NVMe,
    # spinning = HDD ; total = somme de TOUS les disques déclarés. Couvert
    # par le droit `GET /dedicated/server/*` (pas de re-régén de clé).
    def hardware_disk_inventory(service_name : String) : Beryl::DiskInventory?
      resp = client.call("GET", "/dedicated/server/#{service_name}/specifications/hardware")
      groups = resp.try(&.["diskGroups"]?).try(&.as_a?)
      return unless groups
      flash = 0
      spinning = 0
      total = 0
      groups.each do |g|
        n = g["numberOfDisks"]?.try(&.as_i?) || 0
        next if n <= 0
        total += n
        type = (g["diskType"]?.try(&.as_s?) || "").downcase
        if type.includes?("ssd") || type.includes?("nvme")
          flash += n
        elsif type.includes?("hdd") || type.includes?("sata") || type.includes?("sas")
          spinning += n
        end
      end
      return if total == 0
      Beryl::DiskInventory.new(flash: flash, spinning: spinning, total: total)
    rescue
      nil
    end

    # Gamme commerciale OVH du serveur (ex. "Advance-2"), via
    # `GET /dedicated/server/{s}` → champ `commercialRange`. nil si l'API ne
    # répond pas. Couvert par le droit `GET /dedicated/server/*`.
    # Détails d'un serveur dédié en UN GET (`/dedicated/server/{s}`) : gamme
    # commerciale, datacentre (`datacenter`, ex. `gra3`), baie (`rack`), IPv4
    # primaire (`ip`). Champs nil si absents /
    # API muette. Couvert par `GET /dedicated/server/*`.
    def server_detail(service_name : String) : NamedTuple(commercial: String?, datacenter: String?, rack: String?, ipv4: String?)
      resp = client.call("GET", "/dedicated/server/#{service_name}")
      {
        commercial: resp.try(&.["commercialRange"]?).try(&.as_s?),
        datacenter: resp.try(&.["datacenter"]?).try(&.as_s?),
        rack:       resp.try(&.["rack"]?).try(&.as_s?),
        ipv4:       resp.try(&.["ip"]?).try(&.as_s?),
      }
    rescue
      {commercial: nil, datacenter: nil, rack: nil, ipv4: nil}
    end

    # Caractéristiques matérielles DÉCLARÉES par OVH
    # (`specifications/hardware`) : CPU, cœurs/threads, RAM, disques. nil si
    # l'API ne répond pas. Lecture seule, droit `GET /dedicated/server/*`.
    def server_hardware(service_name : String) : Beryl::HardwareSpec?
      resp = client.call("GET", "/dedicated/server/#{service_name}/specifications/hardware")
      return unless resp
      nproc = resp["numberOfProcessors"]?.try(&.as_i?) || 1
      cpu = resp["processorName"]?.try(&.as_s?) || "(CPU inconnu)"
      cores = (resp["coresPerProcessor"]?.try(&.as_i?) || 0) * nproc
      threads = (resp["threadsPerProcessor"]?.try(&.as_i?) || 0) * nproc

      ram_gb = 0
      if mem = resp["memorySize"]?
        if mh = mem.as_h?
          v = mh["value"]?.try(&.as_i?) || 0
          unit = (mh["unit"]?.try(&.as_s?) || "GB").upcase
          ram_gb = unit.starts_with?("M") ? (v // 1024) : v
        elsif mv = mem.as_i?
          ram_gb = mv
        end
      end

      disks = [] of String
      raid : String? = nil
      if groups = resp["diskGroups"]?.try(&.as_a?)
        groups.each do |g|
          n = g["numberOfDisks"]?.try(&.as_i?) || 0
          next if n <= 0
          size_s = "?"
          if sz = g["diskSize"]?
            if sh = sz.as_h?
              size_s = "#{sh["value"]?.try(&.as_i?) || "?"} #{sh["unit"]?.try(&.as_s?) || "GB"}"
            elsif si = sz.as_i?
              size_s = "#{si} GB"
            end
          end
          type = g["diskType"]?.try(&.as_s?) || ""
          disks << "#{n} x #{size_s} #{type}".strip
          if rc = g["raidController"]?.try(&.as_s?)
            raid = rc unless rc.empty?
          end
        end
      end

      Beryl::HardwareSpec.new(
        cpu: nproc > 1 ? "#{nproc}x #{cpu}" : cpu,
        cores: cores, threads: threads, ram_gb: ram_gb, disks: disks, raid: raid,
      )
    rescue
      nil
    end

    # Prix de renouvellement tel que facturé : montant de la période, devise
    # (`price.currencyCode`, nil si absente) et durée en mois, via
    # `serviceInfos` → `serviceId` → `GET /services/{id}`. Période :
    # `billing.pricing.duration`, sinon `billing.renew.current.period` (ISO
    # 8601 : P1M, P1Y…) ; absente → mensuel. Best-effort : nil si l'API ne
    # répond pas ou si le droit `GET /services/*` manque. `route` : préfixe
    # du service (`/vps` pour un VPS). Écrit dans `inventory.price`.
    def price(service_name : String, route : String = "/dedicated/server") : Beryl::Adapter::Price?
      infos = client.call("GET", "#{route}/#{service_name}/serviceInfos")
      sid = infos.try(&.["serviceId"]?).try(&.as_i?)
      return unless sid
      svc = client.call("GET", "/services/#{sid}")
      return unless svc
      billing = svc["billing"]?
      amount = billing.try(&.["pricing"]?).try(&.["price"]?)
      v = amount.try(&.["value"]?)
      val = v.try(&.as_f?) || v.try(&.as_i?).try(&.to_f)
      return unless val
      currency = amount.try(&.["currencyCode"]?).try(&.as_s?)
      period = billing.try(&.["pricing"]?).try(&.["duration"]?).try(&.as_s?) ||
               billing.try(&.["renew"]?).try(&.["current"]?).try(&.["period"]?).try(&.as_s?)
      months = period.try { |pe| self.class.period_months(pe) } || 1
      Beryl::Adapter::Price.new(val, currency, months)
    rescue
      nil
    end

    # Adresse IPv6 publique HÔTE du serveur (ex. "2001:41d0:250:dd00::1"),
    # dérivée du bloc `GET /dedicated/server/{s}/ips` (1ʳᵉ IP contenant ':',
    # suffixe `/64` retiré). On force le suffixe hôte `::1` : le bloc nu
    # `…dd00::` est l'anycast Subnet-Router (reste en DAD `tentative`,
    # inutilisable) — cf. primitive `netif6`. nil si aucune IPv6. Best-effort.
    # Passerelle IPv6 que le serveur DOIT utiliser, d'après OVH
    # (`specifications/network` → `routing.ipv6.gateway`) : `fe80::1` sur
    # certaines gammes, une adresse globale hors du /64 (`<bloc /56>ff:ff:ff:ff:ff`)
    # sur d'autres (qwerty, loulou, quantas, tika). nil si l'API ne répond pas.
    def ipv6_gateway(service_name : String) : String?
      resp = client.call("GET", "/dedicated/server/#{service_name}/specifications/network")
      gw = resp.try(&.["routing"]?).try(&.["ipv6"]?).try(&.["gateway"]?).try(&.as_s?).presence
      gw && Beryl::Apply::Netif6.canonical(gw) # OVH l'écrit en forme longue (fe80:0000:…:0001)
    rescue
      nil
    end

    # Réponses BRUTES de l'API réseau d'un serveur (lecture seule), pour un
    # diagnostic ou un ticket : `GET /dedicated/server/{s}/ips` (toutes les
    # IP et blocs) et `GET …/specifications/network` (entier, dont
    # `routing.ipv6`). nil pour une réponse en erreur.
    def network_raw(service_name : String) : {ips: JSON::Any?, network: JSON::Any?}
      ips = client.call("GET", "/dedicated/server/#{service_name}/ips") rescue nil
      net = client.call("GET", "/dedicated/server/#{service_name}/specifications/network") rescue nil
      {ips: ips, network: net}
    end

    # Adresse IPv6 HÔTE : `<bloc>::1` du bloc ROUTÉ vers le serveur
    # (`specifications/network` → `routing.ipv6.ip` ; PAS `.network`, le /48
    # agrégé de la baie, commun à tous ses serveurs), à défaut
    # le premier bloc de `/ips` — qui peut lister un ancien bloc (vu sur des
    # ADV recyclés : bloc /64 d'un ancien serveur listé, /56 réellement routé).
    def ipv6_address(service_name : String) : String?
      ipv6_block(service_name).try { |b| self.class.host_ipv6(b) }
    end

    # Bloc IPv6 du serveur en forme canonique (`2001:41d0:364:3e00::/56`) :
    # `routing.ipv6.ip`, sinon le premier v6 de `/ips`. nil si aucun. → `ovh.ipv6_block`.
    def ipv6_block(service_name : String) : String?
      v6 = client.call("GET", "/dedicated/server/#{service_name}/specifications/network")
        .try(&.["routing"]?).try(&.["ipv6"]?)
      routed = v6.try(&.["ip"]?).try(&.as_s?).presence.try { |ip| ip.includes?(':') ? ip : nil }
      block = routed || client.dedicated_servers.ips(service_name).find(&.includes?(':'))
      return unless block
      base, slash, len = block.partition('/')
      "#{Beryl::Apply::Netif6.canonical(base)}#{slash}#{len}"
    rescue
      nil
    end

    # Nom du serveur TEL QU'AFFICHÉ dans l'interface OVH (ex. "qwerty") :
    # `iam.displayName` de `GET /dedicated/server/{sn}`. ⚠️ PAS
    # `resource.displayName` de `/services/{id}` : celui-ci peut valoir le
    # reverse DNS ou un FQDN (constaté le 1ᵉʳ oct. 2026 : interface
    # « qwerty », `/services` « qwert.yuiop.ovh »). `/services` ne sert plus
    # que de repli si le bloc `iam` est absent. nil si non défini, égal au
    # serviceName, ou API muette. Best-effort.
    def server_display_name(service_name : String) : String?
      srv = client.call("GET", "/dedicated/server/#{service_name}")
      name = srv.try(&.["iam"]?).try(&.["displayName"]?).try(&.as_s?)
      name ||= services_display_name(service_name)
      return if name.nil? || name.empty? || name == service_name
      name
    rescue
      nil
    end

    private def services_display_name(service_name : String) : String?
      infos = client.call("GET", "/dedicated/server/#{service_name}/serviceInfos")
      sid = infos.try(&.["serviceId"]?).try(&.as_i?)
      return unless sid
      svc = client.call("GET", "/services/#{sid}")
      svc.try(&.["resource"]?).try(&.["displayName"]?).try(&.as_s?) ||
        svc.try(&.["displayName"]?).try(&.as_s?)
    end

    # Interface vRack d'un serveur (modèle vRack 2.0) : {uuid, vRack-actuel
    # ou nil}. nil si le serveur n'a aucune interface en mode `vrack`
    # (gamme sans support vRack). OVH a deux modèles : legacy
    # (`dedicatedServer`, par nom) et 2.0 (`dedicatedServerInterface`, par
    # UUID d'interface) — les serveurs récents (double NIC) sont en 2.0.
    def vrack_interface(service_name : String) : Tuple(String, String?)?
      uuids = client.call("GET", "/dedicated/server/#{service_name}/virtualNetworkInterface")
      return unless uuids
      uuids.as_a.each do |u|
        uuid = u.as_s?
        next unless uuid
        iface = client.call("GET", "/dedicated/server/#{service_name}/virtualNetworkInterface/#{uuid}")
        next unless iface
        mode = iface["mode"]?.try(&.as_s?) || ""
        return {uuid, iface["vrack"]?.try(&.as_s?)} if mode.includes?("vrack")
      end
      nil
    end

    # Statut d'une task vRack ("todo" / "doing" / "done" / "error"…). nil si
    # introuvable (souvent : la task est terminée et OVH l'a purgée).
    def vrack_task_status(vrack : String, task_id : String) : String?
      resp = client.call("GET", "/vrack/#{vrack}/task/#{task_id}")
      resp.try(&.["status"]?).try(&.as_s?)
    rescue
      nil
    end

    # Nombre de mois d'une durée ISO 8601 de facturation (`P1M` → 1,
    # `P1Y` → 12, `P6M` → 6, `P1Y6M` → 18). nil si illisible ou nulle.
    def self.period_months(iso : String) : Int32?
      m = iso.strip.upcase.match(/\AP(?:(\d+)Y)?(?:(\d+)M)?\z/)
      return unless m
      months = (m[1]?.try(&.to_i) || 0) * 12 + (m[2]?.try(&.to_i) || 0)
      months > 0 ? months : nil
    end

    # `2001:41d0:0364:3e00:0000:…/56` → `2001:41d0:364:3e00::1` : forme
    # canonique, `::1` quand le bloc se termine par `::` (le `::` nu est
    # l'anycast routeur, jamais le serveur). Pur.
    def self.host_ipv6(block : String) : String
      base = Beryl::Apply::Netif6.canonical(block.split('/').first)
      base.ends_with?("::") ? "#{base}1" : base
    end
  end
end
