module Beryl::Adapter
  # Capacité « hébergement de serveurs ». Les `abstract def` forment le
  # socle : un adaptateur qui inclut ce module sans les écrire ne compile
  # pas. Les autres verbes sont facultatifs et lèvent `Unsupported` tant
  # que l'adaptateur ne les redéfinit pas.
  module Compute
    # --- Socle ---

    # Redémarre sur le disque (inverse de `rescue!`).
    abstract def boot_disk!(ref : ServerRef) : Task

    # Ce que l'hébergeur déclare du serveur.
    abstract def inventory(ref : ServerRef) : Inventory

    # Redémarrage piloté par l'API ; `hard` : coupure électrique.
    abstract def reboot!(ref : ServerRef, hard : Bool) : Task

    # Redémarre en mode rescue avec la clé donnée.
    abstract def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task

    # Référence du serveur lue dans la fiche ; écrite par la macro
    # `server_ref`.
    abstract def server_ref(host : Beryl::Config::ResolvedHost) : ServerRef?

    # Champ de la fiche qui porte la référence (message de `MissingRef`).
    abstract def ref_field : String

    # Clés SSH enregistrées au panel.
    abstract def ssh_keys : Array(Beryl::SshKeyInfo)

    # État d'une tâche lancée par cet adaptateur.
    abstract def task_state(task : Task) : TaskState

    # Référence d'un serveur désigné par son seul identifiant chez
    # l'hébergeur (raccourci `<société>/<ID>`), sans appel à l'API ; nil si
    # `id` n'en a pas la forme, ou si l'hébergeur n'a pas de tel raccourci
    # (le nom du serveur suffit).
    def ref_from_id(id : String) : ServerRef?
      nil
    end

    # Référence complétée de ce que l'hébergeur exige en plus de
    # l'identifiant (zone…), quitte à le lui demander. Par défaut, telle
    # quelle.
    def located(ref : ServerRef) : ServerRef
      ref
    end

    # Exemple d'identifiant de serveur, pour le demander à l'opérateur
    # (`beryl scan`) quand ni la fiche ni l'IP ne le donnent ; nil si
    # l'hébergeur n'a pas d'identifiant qui se saisit (la réponse est
    # validée par `ref_from_id`).
    def ref_example : String?
      nil
    end

    # Réglages à écrire sous `<adaptateur>:` dans le fichier du domaine
    # (`beryl add-domain`) pour que le rescue sache quelle clé poser,
    # `key_id` venant de `ssh_keys`. Par défaut, `ssh_key_name` ; vide pour
    # un hébergeur qui injecte toutes ses clés.
    def ssh_key_settings(key_id : String) : Hash(String, String | Array(String))
      {"ssh_key_name" => key_id} of String => String | Array(String)
    end

    # Clé SSH du rescue lue dans la fiche (`<adaptateur>.ssh_key_name`).
    # Un adaptateur qui la range ailleurs redéfinit cette méthode.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      ref_value(host, "ssh_key_name").try { |v| SshKeyRef.new(v) }
    end

    # Moyen d'entrer sur le rescue lancé par `task` (cf. `RescueAccess`) ;
    # nil s'il n'est pas encore connu (courriel pas encore arrivé) : la
    # commande redemande. Par défaut, celui que porte la tâche, sinon root
    # par clé.
    def rescue_access(task : Task) : RescueAccess?
      task.access || RescueAccess.new
    end

    # Vrai si la fin de la tâche prouve que le serveur a redémarré. Faux
    # quand l'état suivi change dès la demande (mode de démarrage Dedibox,
    # statut Scaleway) : la commande guette alors la chute de sshd, pour ne
    # pas parler à l'ancien système.
    def confirms_reboot? : Bool
      true
    end

    # --- Facultatifs ---

    # Facturation du serveur : échéance, renouvellement, résiliation.
    def billing(ref : ServerRef) : Billing
      unsupported!("billing")
    end

    # Annule une résiliation pas encore échue : le serveur est de nouveau
    # renouvelé.
    def cancel_termination!(ref : ServerRef) : Nil
      unsupported!("cancel_termination!")
    end

    # Vérifie, avant tout redémarrage, que le rescue acceptera la clé
    # publique donnée (`RescueFailed` sinon). Pour les hébergeurs qui
    # posent sur le rescue des clés choisies ailleurs (Scaleway : celles de
    # l'installation).
    def check_rescue_key!(ref : ServerRef, public_key : String) : Nil
      unsupported!("check_rescue_key!")
    end

    # Pare-feu amont de l'hébergeur pour l'IP donnée (lecture seule).
    # IPv6 : `ipv6_block`, le bloc qui la contient (`inventory.ipv6_block`).
    def edge_firewall(ip : String, ipv6_block : String? = nil) : FirewallState
      unsupported!("edge_firewall")
    end

    # Pose l'état voulu sur les filtres présents qui en diffèrent ; n'en
    # crée jamais. Rend les libellés des filtres changés (vide : rien à
    # faire).
    def edge_firewall!(ip : String, enabled : Bool, ipv6_block : String? = nil) : Array(String)
      unsupported!("edge_firewall!")
    end

    def find_by_ip(ip : String) : ServerRef?
      unsupported!("find_by_ip")
    end

    # Modèles de système que l'hébergeur sait installer sur le serveur, triés.
    def os_images(ref : ServerRef) : Array(String)
      unsupported!("os_images")
    end

    # Installe le système demandé : le disque est EFFACÉ. Lève `Refused` si
    # la demande est impossible chez l'hébergeur.
    def os_install!(ref : ServerRef, request : OsInstall) : Task
      unsupported!("os_install!")
    end

    # Lignes du plan d'installation (disques, clés, requête) : rien n'est
    # écrit chez l'hébergeur (il peut être lu).
    # Lève `Refused` comme `os_install!`.
    def os_install_plan(ref : ServerRef, request : OsInstall) : Array(String)
      unsupported!("os_install_plan")
    end

    # Étapes de l'installation en cours : {libellé, état} ; vide hors
    # installation.
    def os_install_progress(ref : ServerRef) : Array({String, String})
      unsupported!("os_install_progress")
    end

    def pending_task(ref : ServerRef) : Task?
      unsupported!("pending_task")
    end

    # Réseau privé (vRack…) auquel le serveur est rattaché ; nil s'il n'est
    # dans aucun.
    def private_network(ref : ServerRef) : String?
      unsupported!("private_network")
    end

    def private_network_attach!(ref : ServerRef, network : String) : Task
      unsupported!("private_network_attach!")
    end

    def private_networks : Array(String)
      unsupported!("private_networks")
    end

    # Supervision de l'hébergeur : active, coupée, ou nil si illisible.
    def provider_monitoring(ref : ServerRef) : Bool?
      unsupported!("provider_monitoring")
    end

    def provider_monitoring!(ref : ServerRef, enabled : Bool) : Nil
      unsupported!("provider_monitoring!")
    end

    # Adresses publiques déclarées par l'hébergeur (`ipv4`, `ipv6`,
    # `ipv6_block` d'un `Inventory`, le reste à nil) : lecture plus légère
    # que `inventory`. Sans ce verbe, `Beryl::Server#public_addresses` lit
    # l'inventaire complet.
    def public_addresses(ref : ServerRef) : Inventory
      unsupported!("public_addresses")
    end

    # Reverse DNS de `ip` (une adresse du serveur `ref`) vers `fqdn`.
    # `block` : bloc IPv6 de l'adresse, chez qui le reverse se pose par
    # bloc (OVH). `ref` : chez qui il se pose par serveur (Scaleway).
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
      unsupported!("reverse_dns!")
    end

    # Nom du serveur dans la console de l'hébergeur (nom d'affichage).
    def rename!(ref : ServerRef, name : String) : Nil
      unsupported!("rename!")
    end

    def servers : Array(ServerRef)
      unsupported!("servers")
    end

    # Commentaire de l'hébergeur sur une tâche (cause d'un échec…), tel
    # quel ; nil s'il n'en donne pas.
    def task_comment(task : Task) : String?
      unsupported!("task_comment")
    end

    # Résilie le serveur : il n'est plus renouvelé et l'hébergeur le
    # supprime à son échéance. Réversible par `cancel_termination!` tant
    # que l'échéance n'est pas passée.
    def terminate!(ref : ServerRef) : Nil
      unsupported!("terminate!")
    end

    # Construit une tâche rattachée à cet adaptateur.
    protected def task(ref : ServerRef, id : String | Int, context : String? = nil, access : RescueAccess? = nil) : Task
      Task.new(self, id.to_s, ref, context, access)
    end

    private def unsupported!(verb : String) : NoReturn
      raise Unsupported.new(name, verb)
    end
  end
end
