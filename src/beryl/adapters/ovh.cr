require "./ovh_base"
require "./ovh_dedicated_api"
require "./ovh_os_install"

module Beryl::Adapter
  # Adaptateur OVHcloud, serveurs dédiés (`/dedicated/server`). Compte,
  # clés SSH, référence, DNS et reverse : `OvhBase`, commune avec `OvhVps`.
  # Lectures de l'inventaire et du vRack : `ovh_dedicated_api.cr`.
  class Ovh < OvhBase
    adapter :ovh, "OVHcloud"

    # --- Socle ---

    def boot_disk!(ref : ServerRef) : Task
      unless_busy(ref) { task(ref, client.dedicated_servers.boot_from_disk(ref.value).id) }
    end

    def inventory(ref : ServerRef) : Inventory
      sn = ref.value
      detail = server_detail(sn)
      Inventory.new(
        commercial_range: detail[:commercial],
        datacenter: detail[:datacenter],
        disks: hardware_disk_inventory(sn),
        display_name: server_display_name(sn),
        hardware: server_hardware(sn),
        ipv4: detail[:ipv4],
        ipv6: ipv6_address(sn),
        ipv6_block: ipv6_block(sn),
        ipv6_gateway: ipv6_gateway(sn),
        price: price(sn),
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
      unless_busy(ref) do
        task(ref, client.dedicated_servers.prepare_rescue(service_name: ref.value, ssh_key_name: ssh_key.value).id)
      end
    end

    # Tâche du serveur, ou tâche du vRack quand `context` nomme un vRack
    # (`private_network_attach!`).
    def task_state(task : Task) : TaskState
      if vrack = task.context
        # Une tâche vRack terminée est purgée par OVH : introuvable = finie.
        return vrack_state(vrack_task_status(vrack, task.id))
      end
      server_state(client.dedicated_servers.task(task.ref.value, task.id.to_i64).status)
    end

    # --- Facultatifs ---

    # Échéance, engagement et renouvellement lus dans `serviceInfos` ; prix
    # par `/services` (best-effort).
    def billing(ref : ServerRef) : Billing
      self.class.billing_from(client.call("GET", service_infos_path(ref)), price(ref.value))
    end

    def cancel_termination!(ref : ServerRef) : Nil
      delete_at_expiration!(ref, false)
    end

    def find_by_ip(ip : String) : ServerRef?
      # Un GET par serveur du compte, jusqu'à celui dont l'IPv4 principale
      # est `ip`.
      client.dedicated_servers.list.each do |sn|
        details = client.call("GET", "/dedicated/server/#{sn}") rescue next
        return ServerRef.new(name, sn) if details.try(&.["ip"]?).try(&.as_s?) == ip
      end
      nil
    end

    # Redémarrage déjà demandé chez OVH (commande relancée trop tôt) : sa
    # tâche, la plus récente, pour l'attendre au lieu d'échouer.
    def os_images(ref : ServerRef) : Array(String)
      OvhOsInstall.templates(client.call("GET", "#{install_path(ref)}/compatibleTemplates"))
    end

    def os_install!(ref : ServerRef, request : OsInstall) : Task
      body = OvhOsInstall.body(request)
      result = client.call("POST", reinstall_path(ref), body: body)
      id = result.try(&.["taskId"]?).try(&.as_i64?)
      raise ApiError.new(name, I18n.t("adapter.ovh.os_install.no_task", response: result.to_json)) unless id
      task(ref, id)
    end

    def os_install_plan(ref : ServerRef, request : OsInstall) : Array(String)
      OvhOsInstall.plan(request) + ["POST #{reinstall_path(ref)}"] # i18n: format
    end

    # Hors installation (avant son début, après sa fin), OVH répond par une
    # erreur : aucune étape.
    def os_install_progress(ref : ServerRef) : Array({String, String})
      OvhOsInstall.steps(client.call("GET", "#{install_path(ref)}/status"))
    rescue OvhApi::Error
      [] of {String, String}
    end

    def pending_task(ref : ServerRef) : Task?
      {"doing", "todo", "init"}.each do |status|
        ids = client.dedicated_servers.tasks(ref.value, function: "hardReboot", status: status)
        return task(ref, ids.max) unless ids.empty?
      end
      nil
    end

    def private_network(ref : ServerRef) : String?
      vrack_interface(ref.value).try(&.[1])
    end

    # Tâche du vRack (`context`) : OVH la purge une fois finie.
    def private_network_attach!(ref : ServerRef, network : String) : Task
      iface = vrack_interface(ref.value) || raise ApiError.new(name, I18n.t("adapter.ovh.vrack.no_interface", server: ref.value))
      resp = client.call("POST", "/vrack/#{network}/dedicatedServerInterface", body: {"dedicatedServerInterface" => iface[0]})
      id = resp.try(&.["id"]?).try(&.to_s) || ""
      raise ApiError.new(name, I18n.t("adapter.ovh.vrack.no_task")) if id.empty?
      task(ref, id, context: network)
    end

    def private_networks : Array(String)
      client.call("GET", "/vrack").try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
    end

    # Propriété `monitoring` du serveur ; nil si la réponse ne la porte pas.
    # Appel direct (`client.call`) : le shard api-ovh n'expose pas encore
    # cette propriété.
    def provider_monitoring(ref : ServerRef) : Bool?
      client.call("GET", "/dedicated/server/#{ref.value}").try(&.["monitoring"]?.try(&.as_bool?))
    end

    # Sonde de disponibilité d'OVH : coupée pendant un rescue (sinon OVH
    # intervient sur un serveur qu'il croit en panne), remise ensuite.
    def provider_monitoring!(ref : ServerRef, enabled : Bool) : Nil
      client.call("PUT", "/dedicated/server/#{ref.value}", body: {"monitoring" => enabled})
      nil
    end

    # IPv4 du serveur, bloc IPv6 routé et son adresse usuelle (`::1`) :
    # trois appels, au lieu de la dizaine de `inventory`.
    def public_addresses(ref : ServerRef) : Inventory
      sn = ref.value
      block = ipv6_block(sn)
      Inventory.new(
        ipv4: client.dedicated_servers.info(sn)["ip"]?.try(&.as_s?),
        ipv6: block.try { |b| self.class.host_ipv6(b) },
        ipv6_block: block,
      )
    end

    def servers : Array(ServerRef)
      client.dedicated_servers.list.map { |sn| ServerRef.new(name, sn) }
    end

    # Tâche vRack : pas de commentaire lu.
    def task_comment(task : Task) : String?
      return if task.context
      client.dedicated_servers.task(task.ref.value, task.id.to_i64).comment
    end

    # Plus de renouvellement : OVH supprime le serveur à son échéance
    # (`renew.deleteAtExpiration`). Rien n'est remboursé ; la période en
    # cours et un engagement restent dus.
    #
    # Pas la résiliation « formelle » (`POST …/terminate`) : même effet,
    # mais un courriel à jeton par serveur, à recopier dans
    # `POST …/confirmTermination`.
    def terminate!(ref : ServerRef) : Nil
      delete_at_expiration!(ref, true)
    end

    # --- Traductions des réponses et des états (pures) ---

    # Refus d'OVH quand un redémarrage est déjà demandé. HTTP 403, que le
    # client lève en `AuthenticationError` (pas en `ApiError`) : seul le
    # texte d'OVH distingue ce refus d'un vrai défaut de droits.
    def self.already_requested?(ex : Exception) : Bool
      return false if ex.is_a?(OvhApi::ApiError) && ex.http_status != 403
      ex.is_a?(OvhApi::Error) && ex.message.to_s.includes?("already been requested")
    end

    # Réponse de `serviceInfos` → `Billing`. `status` n'est gardé que s'il
    # signale un écart (autre que `ok`).
    def self.billing_from(json : JSON::Any?, price : Price? = nil) : Billing
      renew = json.try(&.["renew"]?)
      status = json.try(&.["status"]?).try(&.as_s?)
      Billing.new(
        automatic_renewal: renew.try(&.["automatic"]?).try(&.as_bool?),
        # Champ absent (ancienne réponse) : on laisse OVH trancher au PUT.
        can_terminate: json.try(&.["canDeleteAtExpiration"]?).try(&.as_bool?) != false,
        engaged_up_to: json.try(&.["engagedUpTo"]?).try(&.as_s?),
        expiration: json.try(&.["expiration"]?).try(&.as_s?),
        # Échéance passée : OVH refuse le PUT (HTTP 460 « This service is
        # expired », qui et ren, 3 déc. 2026) ; seul le manager renouvelle,
        # contre un nouveau paiement.
        expired: status == "expired",
        price: price,
        status: status == "ok" ? nil : status,
        terminating: renew.try(&.["deleteAtExpiration"]?).try(&.as_bool?) || false,
      )
    end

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

    # Pose `renew.deleteAtExpiration` : l'objet `renew` lu est renvoyé tel
    # quel, ce seul champ changé (OVH attend l'objet entier).
    private def delete_at_expiration!(ref : ServerRef, value : Bool) : Nil
      info = client.call("GET", service_infos_path(ref))
      renew = info.try(&.["renew"]?).try(&.as_h?).try(&.dup) || {} of String => JSON::Any
      renew["deleteAtExpiration"] = JSON::Any.new(value)
      client.call("PUT", service_infos_path(ref), body: {"renew" => renew})
      nil
    end

    private def install_path(ref : ServerRef) : String
      "/dedicated/server/#{ref.value}/install"
    end

    private def reinstall_path(ref : ServerRef) : String
      "/dedicated/server/#{ref.value}/reinstall"
    end

    private def server_state(status : String) : TaskState
      self.class.server_state(status)
    end

    private def service_infos_path(ref : ServerRef) : String
      "/dedicated/server/#{ref.value}/serviceInfos"
    end

    # Commande relancée pendant qu'un redémarrage est encore en cours chez
    # OVH : `Busy`, avec ce redémarrage, que l'appelant attend avant de
    # redemander.
    private def unless_busy(ref : ServerRef, &) : Task
      yield
    rescue ex : OvhApi::Error
      raise ex unless self.class.already_requested?(ex)
      raise Busy.new(pending_task(ref) || raise ex)
    end

    private def vrack_state(status : String?) : TaskState
      self.class.vrack_state(status)
    end
  end
end
