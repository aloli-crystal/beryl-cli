require "api-scaleway/scaleway_api"
require "../adapter"

module Beryl::Adapter
  # Adaptateur Scaleway Elastic Metal (adoc/provider-adapters-architecture.adoc).
  #
  # Scaleway n'a pas de tâche à interroger : un redémarrage rend le serveur,
  # dont l'état (`stopping`, `starting`, `rescue`, `ready`…) dit où il en
  # est. La tâche porte donc en `context` l'état attendu.
  class Scaleway < Abstract
    include Compute

    adapter :scaleway, "Scaleway Elastic Metal"

    UUID_RX = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    api_error ScalewayApi::Error
    # Clé secrète ; zone et projet par défaut facultatifs.
    client(ScalewayApi::Client) do
      ScalewayApi::Client.new(
        secret_key: required_env("SCW_SECRET_KEY"),
        default_zone: optional_env("SCW_DEFAULT_ZONE") || ScalewayApi::DEFAULT_ZONE,
        default_project_id: optional_env("SCW_DEFAULT_PROJECT_ID"),
      )
    end

    # --- Identifiants ---

    # L'API s'authentifie par la clé secrète seule (X-Auth-Token) ; l'ID
    # de la clé d'accès est gardé pour la retrouver dans la console.
    credential :access_key, env: "SCW_ACCESS_KEY",
      help: "ID de la clé d'accès (SCWxxxxxxxxxxxxxxxx, affiché dans la console)"
    credential :secret_key, env: "SCW_SECRET_KEY", secret: true,
      help: "Clé secrète (UUID, affichée UNE FOIS lors de la création dans la console)"
    # Exigé pour découvrir le projet (`/account/v3/projects?organization_id=`) ;
    # visible dans toutes les URL de la console (`/o/<UUID>/…`).
    credential :organization_id, env: "SCW_DEFAULT_ORGANIZATION_ID",
      help: "UUID de l'organisation — Console → menu utilisateur (haut droite) → Organization → ID"
    credential :zone, env: "SCW_DEFAULT_ZONE", optional: true, default: "fr-par-2",
      help: "Zone par défaut (fr-par-1, fr-par-2, nl-ams-1, pl-waw-1…)"
    # Résolu par `beryl add-provider` (un seul projet : choisi d'office).
    credential :project_id, env: "SCW_DEFAULT_PROJECT_ID", optional: true,
      help: "UUID du projet (auto-détecté à add-provider via l'organization_id)"
    help_url "https://console.scaleway.com/iam/api-keys"

    # Jeux de droits IAM à cocher : Scaleway ne crée pas de clé d'API par
    # l'API, l'opérateur la crée dans la console.
    REQUIRED_PERMISSIONS = [
      "BareMetalFullAccess",  # serveurs : liste, redémarrage, installation
      "DomainsDNSFullAccess", # enregistrements, reverses
      "IAMReadOnly",          # lecture des clés SSH
    ]

    def help_details : String?
      lines = ["Créez une API key dans la console Scaleway, onglet Permission sets :"]
      REQUIRED_PERMISSIONS.each { |perm| lines << "  - #{perm}" }
      lines << "Puis copiez la 'Secret Key' ci-dessous (pas l''Access Key', on n'en a pas besoin)."
      lines.join("\n")
    end

    # --- Référence : `scaleway.server_id` (UUID) et `scaleway.zone` ---

    # Référence avec sa zone. Sans zone dans la fiche (serveur désigné par
    # son seul UUID), on la cherche dans toutes les zones : la zone par
    # défaut du client mènerait à un 404 pour un serveur situé ailleurs.
    def located(ref : ServerRef) : ServerRef
      return ref if ref.zone
      srv = client.baremetal.servers.find_any_zone(ref.value) ||
            raise Error.new(I18n.t("adapter.scaleway.not_found", id: ref.value, zones: ScalewayApi::ZONES.join(", ")))
      ServerRef.new(name, ref.value, srv.zone)
    end

    def ref_field : String
      "server_id"
    end

    # Raccourci `<société>/<UUID>`.
    def ref_from_id(id : String) : ServerRef?
      id.matches?(UUID_RX) ? ServerRef.new(name, id) : nil
    end

    def ref_example : String?
      "11111111-2222-3333-4444-555555555555" # i18n: format
    end

    def server_ref(host : Beryl::Config::ResolvedHost) : ServerRef?
      host.scaleway_server_id.try { |id| ServerRef.new(name, id, host.scaleway_zone) }
    end

    # Le rescue Scaleway démarre avec les clés du projet : aucune clé à
    # désigner. Référence vide, ignorée par `rescue!`.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      SshKeyRef.new("")
    end

    # Rien à écrire dans le fichier du domaine, pour la même raison.
    def ssh_key_settings(key_id : String) : Hash(String, String | Array(String))
      {} of String => String | Array(String)
    end

    # --- Socle ---

    # Un redémarrage normal démarre sur le disque.
    def boot_disk!(ref : ServerRef) : Task
      reboot_to(ref, ScalewayApi::Endpoints::Baremetal::BootType::Normal, "ready")
    end

    # Une référence sans zone (serveur désigné par son seul UUID) est
    # cherchée dans toutes les zones.
    def inventory(ref : ServerRef) : Inventory
      ref = located(ref)
      srv = client.baremetal.servers.get(ref.value, zone: ref.zone)
      v4 = srv.ips.find { |ip| !ip.address.includes?(':') }
      v6 = srv.ips.find(&.address.includes?(':'))
      Inventory.new(
        commercial_range: srv.offer_name,
        datacenter: srv.zone,
        display_name: srv.name,
        ipv4: v4.try(&.address),
        ipv6: v6.try(&.address),
      )
    end

    # Scaleway ne connaît qu'un redémarrage, électrique : `hard` est sans
    # effet. Il démarre sur le disque, comme `beryl reboot --hard`.
    def reboot!(ref : ServerRef, hard : Bool) : Task
      boot_disk!(ref)
    end

    # Le rescue Scaleway s'ouvre à `rescue`, par les clés posées à
    # l'installation ; `sudo` sans mot de passe promeut root.
    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      reboot_to(ref, ScalewayApi::Endpoints::Baremetal::BootType::Rescue, "rescue", RescueAccess.new("rescue"))
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      client.ssh_keys.list.map { |k| Beryl::SshKeyInfo.new(id: k.id, name: k.name, public_key: k.public_key) }
    end

    def task_state(task : Task) : TaskState
      status = client.baremetal.servers.get(task.ref.value, zone: task.ref.zone).status
      self.class.server_state(status, task.context)
    end

    # Le statut suivi change dès la demande, avant que sshd ne tombe.
    def confirms_reboot? : Bool
      false
    end

    # --- Facultatifs ---

    # Scaleway ne pose sur le rescue que les clés de l'installation
    # (`install.ssh_key_ids`) : une clé ajoutée au projet ensuite n'y est
    # pas. Comparaison par la partie base64 de la clé, stable quand le
    # commentaire change.
    def check_rescue_key!(ref : ServerRef, public_key : String) : Nil
      srv = client.baremetal.servers.get(ref.value, zone: located(ref).zone)
      ids = srv.raw.dig?("install", "ssh_key_ids").try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
      raise RescueFailed.new(I18n.t("adapter.scaleway.no_install_keys", id: ref.value)) if ids.empty?
      keys = ids.map { |kid| client.ssh_keys.get(kid) }
      local = self.class.key_body(public_key)
      return if local && keys.any? { |k| self.class.key_body(k.public_key) == local }
      raise RescueFailed.new(I18n.t("adapter.scaleway.key_not_installed", id: ref.value, keys: keys.map(&.name).join(", ")))
    end

    def find_by_ip(ip : String) : ServerRef?
      client.baremetal.servers.list
        .find(&.ips.any? { |i| i.address == ip })
        .try { |s| ServerRef.new(name, s.id, s.zone) }
    end

    # Images de la zone du serveur, en noms courts (`debian_12`,
    # `ubuntu_24.04`) : nom et version de l'OS Scaleway, en minuscules.
    def os_images(ref : ServerRef) : Array(String)
      oses(located(ref)).keys.sort
    end

    # Installation avec TOUTES les clés SSH du projet : Scaleway ne pose sur
    # son rescue que les clés de l'installation. La tâche est finie quand le
    # serveur revient à `ready`.
    def os_install!(ref : ServerRef, request : OsInstall) : Task
      ref = located(ref)
      os = oses(ref)[request.image]? || raise Refused.new(I18n.t("adapter.scaleway.os_install.unknown_image", image: request.image))
      keys = project_keys(request)
      install = ScalewayApi::Endpoints::Baremetal::Install.new(os_id: os.id, hostname: request.hostname, ssh_key_ids: keys.map(&.id))
      srv = client.baremetal.servers.install(server_id: ref.value, install: install, zone: ref.zone)
      task(ref, srv.id, context: "ready")
    end

    # Lit les clés du projet (refus si la clé locale n'y est pas), sans rien
    # écrire.
    def os_install_plan(ref : ServerRef, request : OsInstall) : Array(String)
      ref = located(ref)
      keys = project_keys(request)
      [
        I18n.t("adapter.scaleway.os_install.keys", count: keys.size, names: keys.map(&.name).join(", ")),
        I18n.t("adapter.scaleway.os_install.default_storage"),
        "POST /baremetal/v1/zones/#{ref.zone}/servers/#{ref.value}/install", # i18n: format
      ]
    end

    # État de l'installation (`install.status`), seule étape que Scaleway
    # expose.
    def os_install_progress(ref : ServerRef) : Array({String, String})
      ref = located(ref)
      status = client.baremetal.servers.get(ref.value, zone: ref.zone).raw.dig?("install", "status").try(&.as_s?)
      status ? [{I18n.t("adapter.scaleway.os_install.step"), status}] : [] of {String, String}
    end

    # Nom d'affichage du serveur (`PATCH` du serveur, `name`).
    def rename!(ref : ServerRef, name : String) : Nil
      ref = located(ref)
      client.baremetal.servers.update(server_id: ref.value, zone: ref.zone, name: name)
    end

    # Reverse posé par serveur : celui de l'IP primaire (IPv4) par le
    # `PATCH` du serveur, celui des autres (IPv6) par le `PATCH` de l'IP.
    # Déjà en place : rien.
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
      ref = located(ref)
      srv = client.baremetal.servers.get(ref.value, zone: ref.zone)
      address = srv.ips.find(&.address.==(ip)) ||
                raise Error.new(I18n.t("adapter.scaleway.ip_not_found", ip: ip, id: ref.value))
      return if address.reverse.try(&.rchop('.')) == fqdn.rchop('.')
      if address.version == "IPv4"
        client.baremetal.servers.update(server_id: ref.value, zone: ref.zone, reverse: fqdn)
      else
        client.baremetal.servers.update_ip(server_id: ref.value, ip_id: address.id, reverse: fqdn, zone: ref.zone)
      end
    end

    def servers : Array(ServerRef)
      client.baremetal.servers.list.map { |s| ServerRef.new(name, s.id, s.zone) }
    end

    # État d'un serveur rapporté à l'état attendu (pur). `error` : échec ;
    # l'état attendu : fini ; le reste : en cours.
    def self.server_state(status : String, expected : String?) : TaskState
      return TaskState::Failed if status == "error"
      return TaskState::Done if status == expected
      TaskState::Running
    end

    # Nom court d'une image : nom et version, en minuscules, séparateurs
    # ramenés à `_` (pur).
    def self.image_slug(name : String, version : String?) : String
      "#{name} #{version}".downcase.gsub(/[^a-z0-9.]+/, "_").strip('_')
    end

    # Partie base64 d'une clé publique (`ssh-ed25519 <base64> commentaire`).
    def self.key_body(public_key : String) : String?
      public_key.strip.split(/\s+/)[1]?
    end

    # OS de la zone, par nom court.
    private def oses(ref : ServerRef) : Hash(String, ScalewayApi::Endpoints::Baremetal::Os)
      client.baremetal.oses.list(zone: ref.zone).to_h { |o| {self.class.image_slug(o.name, o.version), o} }
    end

    # Clés du projet ; refus si la fiche décrit des disques (beryl ne sait
    # pas encore les traduire chez Scaleway), sans projet (`SCW_DEFAULT_PROJECT_ID`), sans clé,
    # ou si la clé locale de la demande n'y est pas : le rescue serait
    # injoignable.
    private def project_keys(request : OsInstall) : Array(ScalewayApi::Endpoints::SshKey)
      raise Refused.new(I18n.t("adapter.scaleway.os_install.pools")) unless request.pools.empty?
      raise Refused.new(I18n.t("adapter.scaleway.os_install.no_project")) unless client.default_project_id.presence
      keys = client.ssh_keys.list
      raise Refused.new(I18n.t("adapter.scaleway.os_install.no_keys")) if keys.empty?
      local = self.class.key_body(request.ssh_key)
      if local && keys.none? { |k| self.class.key_body(k.public_key) == local }
        raise Refused.new(I18n.t("adapter.scaleway.os_install.key_not_in_project", comment: request.ssh_key.split.last))
      end
      keys
    end

    private def reboot_to(ref : ServerRef, boot_type : ScalewayApi::Endpoints::Baremetal::BootType, expected : String,
                          access : RescueAccess? = nil) : Task
      ref = located(ref)
      srv = client.baremetal.servers.reboot(server_id: ref.value, boot_type: boot_type, zone: ref.zone)
      task(ref, srv.id, context: expected, access: access)
    end
  end
end
