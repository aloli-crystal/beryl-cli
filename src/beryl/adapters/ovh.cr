require "../adapter"
require "../providers"

module Beryl::Adapter
  # Adaptateur OVHcloud, serveurs dédiés (adoc/provider-adapters-architecture.adoc).
  #
  # Transition : l'inventaire, le vRack, les clés SSH et les identifiants
  # sont lus par `Beryl::Providers::Ovh`, construit sur le même client, que
  # les commandes utilisent encore. Le code y reste tant que les commandes
  # n'ont pas migré ; il viendra ici ensuite.
  #
  # La partie DNS (zones, enregistrements) viendra avec le modèle à rrsets
  # du chantier `beryl dns`. Les VPS (`kind: vps`) ne passent pas par cet
  # adaptateur pour l'instant.
  class Ovh < Abstract
    include Compute

    adapter :ovh, "OVHcloud"
    api_error OvhApi::Error
    client(OvhApi::Client) { Beryl::CLI::Credentials.ovh_client }

    # --- Identifiants : ceux du provider, source unique ---

    def bootstrap_credentials(env : Hash(String, String), force_regen : Bool = false, interactive : Bool = true) : Hash(String, String)
      meta.bootstrap_credentials_if_needed(env, force_regen: force_regen, interactive: interactive)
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

    # --- Socle ---

    def boot_disk!(ref : ServerRef) : Task
      task(ref, client.dedicated_servers.boot_from_disk(ref.value).id)
    end

    def inventory(ref : ServerRef) : Inventory
      sn = ref.value
      p = legacy
      detail = p.server_detail(sn)
      Inventory.new(
        commercial_range: detail[:commercial],
        datacenter: detail[:datacenter],
        disks: p.hardware_disk_inventory(sn),
        display_name: p.server_display_name(sn),
        hardware: p.server_hardware(sn),
        ipv4: detail[:ipv4],
        ipv6: p.ipv6_address(sn),
        ipv6_block: p.ipv6_block(sn),
        ipv6_gateway: p.ipv6_gateway(sn),
        price: p.monthly_price(sn).try(&.to_f?).try { |amount| Price.new(amount, nil, 1) },
        rack: detail[:rack],
      )
    end

    # OVH ne redémarre que par coupure électrique, sur le netboot courant :
    # on repasse d'abord sur le disque (sinon un serveur resté en rescue y
    # redémarrerait), comme `beryl reboot --hard`. `hard` est sans effet.
    def reboot!(ref : ServerRef, hard : Bool) : Task
      boot_disk!(ref)
    end

    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      task(ref, client.dedicated_servers.prepare_rescue(service_name: ref.value, ssh_key_name: ssh_key.value).id)
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      legacy.list_ssh_keys
    end

    # Tâche du serveur, ou tâche du vRack quand `context` nomme un vRack
    # (`private_network_attach!`).
    def task_state(task : Task) : TaskState
      if vrack = task.context
        # Une tâche vRack terminée est purgée par OVH : introuvable = finie.
        return vrack_state(legacy.vrack_task_status(vrack, task.id))
      end
      server_state(client.dedicated_servers.task(task.ref.value, task.id.to_i64).status)
    end

    # --- Facultatifs ---

    def find_by_ip(ip : String) : ServerRef?
      legacy.find_dedicated_server_by_ip(ip).try { |sn| ServerRef.new(name, sn) }
    end

    # Redémarrage déjà demandé chez OVH (commande relancée trop tôt) : sa
    # tâche, la plus récente, pour l'attendre au lieu d'échouer.
    def pending_task(ref : ServerRef) : Task?
      {"doing", "todo", "init"}.each do |status|
        ids = client.dedicated_servers.tasks(ref.value, function: "hardReboot", status: status)
        return task(ref, ids.max) unless ids.empty?
      end
      nil
    end

    def private_network_attach!(ref : ServerRef, network : String) : Task
      task(ref, legacy.attach_dedicated_server(network, ref.value), context: network)
    end

    def private_networks : Array(String)
      legacy.list_vracks
    end

    def reverse_dns!(ip : String, fqdn : String, block : String? = nil) : Nil
      legacy.set_reverse(ip, fqdn, block)
    end

    def servers : Array(ServerRef)
      legacy.dedicated_server_names.map { |sn| ServerRef.new(name, sn) }
    end

    # --- Traductions d'états (pures) ---

    # États d'une tâche de serveur dédié OVH.
    def self.server_state(status : String) : TaskState
      case status
      when "done"                                   then TaskState::Done
      when "cancelled", "customerError", "ovhError" then TaskState::Failed
      when "doing"                                  then TaskState::Running
      else                                               TaskState::Pending
      end
    end

    # États d'une tâche vRack ; nil = purgée, donc finie.
    def self.vrack_state(status : String?) : TaskState
      case status
      when nil, "done"          then TaskState::Done
      when "cancelled", "error" then TaskState::Failed
      when "doing"              then TaskState::Running
      else                           TaskState::Pending
      end
    end

    private def server_state(status : String) : TaskState
      self.class.server_state(status)
    end

    private def vrack_state(status : String?) : TaskState
      self.class.vrack_state(status)
    end

    # Provider sans client : métadonnées et amorçage des identifiants,
    # utilisables avant que ceux-ci existent (`beryl init`).
    private def meta : Beryl::Providers::Ovh
      Beryl::Providers::Ovh.new
    end

    # Provider sur le client de l'adaptateur : appels à l'API.
    private def legacy : Beryl::Providers::Ovh
      Beryl::Providers::Ovh.new(client)
    end
  end
end
