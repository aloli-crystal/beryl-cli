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

    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      reboot_to(ref, ScalewayApi::Endpoints::Baremetal::BootType::Rescue, "rescue")
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      legacy.list_ssh_keys
    end

    def task_state(task : Task) : TaskState
      status = client.baremetal.servers.get(task.ref.value, zone: task.ref.zone).status
      self.class.server_state(status, task.context)
    end

    # --- Facultatifs ---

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

    private def reboot_to(ref : ServerRef, boot_type : ScalewayApi::Endpoints::Baremetal::BootType, expected : String) : Task
      srv = client.baremetal.servers.reboot(server_id: ref.value, boot_type: boot_type, zone: ref.zone)
      task(ref, srv.id, context: expected)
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
