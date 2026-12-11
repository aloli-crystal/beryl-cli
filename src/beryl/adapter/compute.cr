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

    # Clé SSH du rescue lue dans la fiche (`<adaptateur>.ssh_key_name`).
    # Un adaptateur qui la range ailleurs redéfinit cette méthode.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      ref_value(host, "ssh_key_name").try { |v| SshKeyRef.new(v) }
    end

    # --- Facultatifs ---

    def edge_firewall(ip : String) : FirewallState
      unsupported!("edge_firewall")
    end

    def edge_firewall!(ip : String, enabled : Bool) : Nil
      unsupported!("edge_firewall!")
    end

    def find_by_ip(ip : String) : ServerRef?
      unsupported!("find_by_ip")
    end

    def os_install!(ref : ServerRef, image : String) : Task
      unsupported!("os_install!")
    end

    def pending_task(ref : ServerRef) : Task?
      unsupported!("pending_task")
    end

    def private_network_attach!(ref : ServerRef, network : String) : Task
      unsupported!("private_network_attach!")
    end

    def private_networks : Array(String)
      unsupported!("private_networks")
    end

    def provider_monitoring!(ref : ServerRef, enabled : Bool) : Nil
      unsupported!("provider_monitoring!")
    end

    def reverse_dns!(ip : String, fqdn : String, block : String? = nil) : Nil
      unsupported!("reverse_dns!")
    end

    def servers : Array(ServerRef)
      unsupported!("servers")
    end

    def terminate!(ref : ServerRef) : Nil
      unsupported!("terminate!")
    end

    # Construit une tâche rattachée à cet adaptateur.
    protected def task(ref : ServerRef, id : String | Int, context : String? = nil) : Task
      Task.new(self, id.to_s, ref, context)
    end

    private def unsupported!(verb : String) : NoReturn
      raise Unsupported.new(name, verb)
    end
  end
end
