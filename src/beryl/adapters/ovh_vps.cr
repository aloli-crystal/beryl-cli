require "./ovh_base"
require "./ovh_vps_rescue_mail"

module Beryl::Adapter
  # Adaptateur OVHcloud, VPS (`/vps`). Servi pour `provider: ovh` avec
  # `kind: vps` : la fiche garde son bloc `ovh:`. Compte, clés SSH,
  # référence et reverse DNS : `OvhBase`, commune avec `Ovh`.
  #
  # Un VPS n'a pas de tâche à suivre comme un dédié : on bascule son mode
  # de démarrage (`netbootMode`), OVH redémarre (de lui-même ou sur
  # demande), et l'état du VPS dit où il en est. La tâche porte donc l'état
  # attendu en `context` : « rescued » pour le rescue, « running » pour le
  # disque.
  #
  # Le rescue d'un VPS ne prend pas de clé : OVH envoie par courriel un
  # lien vers le mot de passe root temporaire. `rescue_access` le lit
  # (`OvhVpsRescueMail`) ; `beryl rescue` s'en sert une fois pour poser la
  # clé locale.
  class OvhVps < OvhBase
    adapter :ovh_vps, "OVHcloud VPS", provider: :ovh, kind: :vps

    RESCUED = "rescued"
    RUNNING = "running"
    # Délai laissé à OVH pour lancer de lui-même le redémarrage après le
    # changement de `netbootMode`.
    NETBOOT_SETTLE = 10.seconds

    # Attente entre la bascule et la vérification ; remplaçable (specs).
    property sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep(span); nil }

    # Courriels du rescue demandé, par VPS : ceux déjà reçus avant la
    # demande sont écartés.
    @rescue_mails = {} of String => OvhVpsRescueMail

    # Aucune clé à désigner chez OVH : référence vide, ignorée par `rescue!`.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      SshKeyRef.new("")
    end

    # --- Socle ---

    def boot_disk!(ref : ServerRef) : Task
      switch_netboot(ref, "local", RUNNING)
    end

    def inventory(ref : ServerRef) : Inventory
      d = legacy.vps_detail(ref.value)
      Inventory.new(
        commercial_range: d[:commercial],
        datacenter: d[:datacenter],
        display_name: d[:display_name],
        ipv4: d[:ipv4],
        ipv6: d[:ipv6],
        ipv6_gateway: d[:ipv6_gateway],
      )
    end

    # Redémarre toujours, sur le disque : un VPS resté en rescue y
    # redémarrerait sinon. `hard` est sans effet.
    def reboot!(ref : ServerRef, hard : Bool) : Task
      sn = ref.value
      legacy.vps_netboot!(sn, "local")
      task(ref, legacy.vps_reboot!(sn) || "reboot", context: RUNNING)
    end

    # Les courriels déjà reçus sont relevés avant la demande : seul un
    # courriel postérieur portera le bon mot de passe. Un droit d'API
    # manquant sur `/me/notification` est ainsi signalé avant tout
    # redémarrage. VPS déjà en rescue : pas de nouveau courriel, le
    # dernier reçu vaut.
    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      sn = ref.value
      mail = OvhVpsRescueMail.new(legacy, sn)
      mail.remember_existing unless legacy.vps_state(sn) == RESCUED
      @rescue_mails[sn] = mail
      switch_netboot(ref, "rescue", RESCUED)
    end

    # Une tâche OVH à faire ou en cours : le redémarrage n'a pas fini.
    # Sinon, l'état du VPS doit être celui attendu.
    def task_state(task : Task) : TaskState
      sn = task.ref.value
      return TaskState::Running if legacy.vps_task_pending?(sn)
      legacy.vps_state(sn) == task.context ? TaskState::Done : TaskState::Running
    end

    # --- Facultatifs ---

    # Root, avec le mot de passe du courriel d'OVH ; nil tant que le
    # courriel n'est pas arrivé.
    def rescue_access(task : Task) : RescueAccess?
      sn = task.ref.value
      mail = @rescue_mails[sn]? || OvhVpsRescueMail.new(legacy, sn)
      mail.password.try { |pw| RescueAccess.new("root", pw) }
    end

    def find_by_ip(ip : String) : ServerRef?
      wanted = ip.split('/').first
      legacy.vps_names.each do |sn|
        ips = client.call("GET", "/vps/#{sn}/ips").try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
        return ServerRef.new(name, sn) if ips.any? { |a| a.split('/').first == wanted }
      end
      nil
    end

    def servers : Array(ServerRef)
      legacy.vps_names.map { |sn| ServerRef.new(name, sn) }
    end

    # Bascule le mode de démarrage puis redémarre, sauf si OVH l'a fait de
    # lui-même ou si le VPS est déjà dans l'état voulu (commande relancée :
    # pas de second redémarrage).
    private def switch_netboot(ref : ServerRef, mode : String, expected : String) : Task
      sn = ref.value
      return task(ref, "none", context: expected) if legacy.vps_state(sn) == expected
      legacy.vps_netboot!(sn, mode)
      @sleeper.call(NETBOOT_SETTLE)
      return task(ref, "netboot", context: expected) if legacy.vps_task_pending?(sn)
      task(ref, legacy.vps_reboot!(sn) || "reboot", context: expected)
    end
  end
end
