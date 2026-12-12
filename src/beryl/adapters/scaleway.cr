require "../adapter"
require "../providers"

module Beryl::Adapter
  # Adaptateur Scaleway Elastic Metal (adoc/provider-adapters-architecture.adoc).
  #
  # Scaleway n'a pas de tâche à interroger : un redémarrage rend le serveur,
  # dont l'état (`stopping`, `starting`, `rescue`, `ready`…) dit où il en
  # est. La tâche porte donc en `context` l'état attendu.
  #
  # Transition : clés SSH et identifiants lus par `Beryl::Providers::Scaleway`.
  class Scaleway < Abstract
    include Compute

    adapter :scaleway, "Scaleway Elastic Metal"
    api_error ScalewayApi::Error
    client(ScalewayApi::Client) { Beryl::CLI::Credentials.scaleway_client }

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

    # --- Référence : `scaleway.server_id` (UUID) et `scaleway.zone` ---

    def ref_field : String
      "server_id"
    end

    def server_ref(host : Beryl::Config::ResolvedHost) : ServerRef?
      host.scaleway_server_id.try { |id| ServerRef.new(name, id, host.scaleway_zone) }
    end

    # Le rescue Scaleway démarre avec les clés du projet : aucune clé à
    # désigner. Référence vide, ignorée par `rescue!`.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      SshKeyRef.new("")
    end

    # --- Socle ---

    # Un redémarrage normal démarre sur le disque.
    def boot_disk!(ref : ServerRef) : Task
      reboot_to(ref, ScalewayApi::Endpoints::Baremetal::BootType::Normal, "ready")
    end

    def inventory(ref : ServerRef) : Inventory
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
      legacy.list_ssh_keys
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
      srv = client.baremetal.servers.get(ref.value, zone: zoned(ref).zone)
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

    # Partie base64 d'une clé publique (`ssh-ed25519 <base64> commentaire`).
    def self.key_body(public_key : String) : String?
      public_key.strip.split(/\s+/)[1]?
    end

    private def reboot_to(ref : ServerRef, boot_type : ScalewayApi::Endpoints::Baremetal::BootType, expected : String,
                          access : RescueAccess? = nil) : Task
      ref = zoned(ref)
      srv = client.baremetal.servers.reboot(server_id: ref.value, boot_type: boot_type, zone: ref.zone)
      task(ref, srv.id, context: expected, access: access)
    end

    # Référence avec sa zone. Sans zone dans la fiche (serveur désigné par
    # son seul UUID), on la cherche dans toutes les zones : la zone par
    # défaut du client mènerait à un 404 pour un serveur situé ailleurs.
    private def zoned(ref : ServerRef) : ServerRef
      return ref if ref.zone
      srv = client.baremetal.servers.find_any_zone(ref.value) || raise InvalidRef.new(name, ref_field, ref.value)
      ServerRef.new(name, ref.value, srv.zone)
    end

    # Provider sans client : métadonnées, lisibles avant que les
    # identifiants existent (`beryl init`).
    private def meta : Beryl::Providers::Scaleway
      Beryl::Providers::Scaleway.new
    end

    # Provider sur le client de l'adaptateur : appels à l'API.
    private def legacy : Beryl::Providers::Scaleway
      Beryl::Providers::Scaleway.new(client)
    end
  end
end
