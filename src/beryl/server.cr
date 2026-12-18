require "./adapter"

module Beryl
  # Modèle neutre d'un serveur : la fiche résolue et l'adaptateur de son
  # hébergeur, choisi par `provider:` (adoc/provider-adapters-architecture.adoc).
  #
  # Les commandes ne parlent qu'à ce modèle. Chaque verbe vérifie d'abord
  # que l'adaptateur le sait faire (`Unsupported` sinon, avant tout appel),
  # puis traduit les erreurs de l'API en `Adapter::ApiError`.
  class Server
    getter adapter : Adapter::Abstract
    getter host : Config::ResolvedHost

    # `ref_override` : référence imposée (option `--server-id`), à la place
    # de celle de la fiche.
    def initialize(@host : Config::ResolvedHost, @adapter : Adapter::Abstract, @ref_override : Adapter::ServerRef? = nil)
    end

    # Serveur d'une fiche résolue, avec l'adaptateur de `provider:` qui
    # sert sa sorte de machine (`kind:`). `provider` remplace celui de la
    # fiche (option `--provider` des commandes).
    def self.for(host : Config::ResolvedHost, provider : String? = nil) : Server
      name = provider || host.provider || raise Adapter::NotDeclared.new(host.fqdn)
      if adapter = Adapter.for_host(name, host.kind)
        return new(host, adapter)
      end
      raise Adapter::UnsupportedKind.new(name, host.kind, host.fqdn) if host.vm? || Adapter.provider_names.includes?(name)
      raise Adapter::UnknownAdapter.new(name, Adapter.provider_names)
    end

    # Serveur nommé, résolu dans la configuration.
    def self.find(root : Config::Root, name : String, account_hint : String? = nil) : Server
      self.for(root.resolve(name, account_hint: account_hint))
    end

    def fqdn : String
      @host.fqdn
    end

    # Le même serveur, désigné par `value` chez l'hébergeur plutôt que par
    # la fiche (serveur pas encore déclaré, option `--server-id`). `zone` :
    # celle que l'on connaît, à défaut celle de la fiche.
    def with_ref(value : String, zone : String? = nil) : Server
      zone ||= compute("server_ref").server_ref(@host).try(&.zone)
      Server.new(@host, @adapter, Adapter::ServerRef.new(@adapter.name, value, zone))
    end

    def supports?(verb : String | Symbol) : Bool
      @adapter.supports?(verb)
    end

    # Référence du serveur chez l'hébergeur ; `MissingRef` si la fiche ne
    # la donne pas.
    def ref : Adapter::ServerRef
      return @ref_override.not_nil! if @ref_override
      c = compute("server_ref")
      c.server_ref(@host) || raise Adapter::MissingRef.new(@adapter.provider_name, c.ref_field, fqdn)
    end

    # Référence du serveur, ou nil si la fiche ne la donne pas (sans appel
    # à l'API) : choix des serveurs d'une portée.
    def ref? : Adapter::ServerRef?
      ref
    rescue Adapter::MissingRef | Adapter::Unsupported
      nil
    end

    # Clé SSH du rescue déclarée dans la fiche ; nil si absente.
    def rescue_key : Adapter::SshKeyRef?
      compute("rescue!").rescue_key(@host)
    end

    # Adaptateur typé, pour une fonction propre à un hébergeur. Le code qui
    # s'en sert n'est pas portable : c'est voulu, et visible.
    def adapter_as(klass : T.class) : T forall T
      @adapter.as?(T) || raise Adapter::Unsupported.new(@adapter.name, klass.name)
    end

    # --- Socle ---

    def boot_disk! : Adapter::Task
      call("boot_disk!") { |c| c.boot_disk!(ref) }
    end

    def inventory : Adapter::Inventory
      call("inventory") { |c| c.inventory(ref) }
    end

    def reboot!(hard : Bool = false) : Adapter::Task
      call("reboot!") { |c| c.reboot!(ref, hard) }
    end

    # Rescue avec la clé donnée, ou à défaut celle de la fiche.
    def rescue!(ssh_key : Adapter::SshKeyRef? = nil) : Adapter::Task
      call("rescue!") do |c|
        key = ssh_key || c.rescue_key(@host) ||
              raise Adapter::MissingRef.new(@adapter.provider_name, "ssh_key_name", fqdn) # i18n: nom de champ
        c.rescue!(ref, key)
      end
    end

    # Moyen d'entrer sur le rescue lancé par `task` ; nil s'il n'est pas
    # encore connu (cf. `Adapter::Compute#rescue_access`).
    def rescue_access(task : Adapter::Task) : Adapter::RescueAccess?
      c = compute("rescue_access")
      @adapter.guard { c.rescue_access(task) }
    end

    # Vrai si la fin d'une tâche prouve le redémarrage
    # (cf. `Adapter::Compute#confirms_reboot?`).
    def confirms_reboot? : Bool
      compute("rescue!").confirms_reboot?
    end

    # --- Facultatifs ---

    def billing : Adapter::Billing
      call("billing") { |c| c.billing(ref) }
    end

    def cancel_termination! : Nil
      call("cancel_termination!") { |c| c.cancel_termination!(ref) }
    end

    def check_rescue_key!(public_key : String) : Nil
      call("check_rescue_key!") { |c| c.check_rescue_key!(ref, public_key) }
    end

    def edge_firewall(ip : String, ipv6_block : String? = nil) : Adapter::FirewallState
      call("edge_firewall") { |c| c.edge_firewall(ip, ipv6_block) }
    end

    def edge_firewall!(ip : String, enabled : Bool, ipv6_block : String? = nil) : Array(String)
      call("edge_firewall!") { |c| c.edge_firewall!(ip, enabled, ipv6_block) }
    end

    def os_images : Array(String)
      call("os_images") { |c| c.os_images(ref) }
    end

    def os_install!(request : Adapter::OsInstall) : Adapter::Task
      call("os_install!") { |c| c.os_install!(ref, request) }
    end

    def os_install_plan(request : Adapter::OsInstall) : Array(String)
      call("os_install_plan") { |c| c.os_install_plan(ref, request) }
    end

    def os_install_progress : Array({String, String})
      call("os_install_progress") { |c| c.os_install_progress(ref) }
    end

    def pending_task : Adapter::Task?
      call("pending_task") { |c| c.pending_task(ref) }
    end

    def private_network : String?
      call("private_network") { |c| c.private_network(ref) }
    end

    def private_network_attach!(network : String) : Adapter::Task
      call("private_network_attach!") { |c| c.private_network_attach!(ref, network) }
    end

    # Réseaux privés du compte chez l'hébergeur du serveur.
    def private_networks : Array(String)
      call("private_networks", &.private_networks)
    end

    def provider_monitoring : Bool?
      call("provider_monitoring") { |c| c.provider_monitoring(ref) }
    end

    def provider_monitoring!(enabled : Bool) : Nil
      call("provider_monitoring!") { |c| c.provider_monitoring!(ref, enabled) }
    end

    # Adresses publiques déclarées par l'hébergeur ; son inventaire complet
    # s'il n'a pas de lecture plus légère.
    def public_addresses : Adapter::Inventory
      return inventory unless supports?("public_addresses")
      call("public_addresses") { |c| c.public_addresses(ref) }
    end

    def rename!(name : String) : Nil
      call("rename!") { |c| c.rename!(ref, name) }
    end

    def reverse_dns!(ip : String, fqdn : String, block : String? = nil) : Nil
      call("reverse_dns!") { |c| c.reverse_dns!(ref, ip, fqdn, block) }
    end

    def terminate! : Nil
      call("terminate!") { |c| c.terminate!(ref) }
    end

    private def compute(verb : String) : Adapter::Compute
      @adapter.as?(Adapter::Compute) || raise Adapter::Unsupported.new(@adapter.name, verb)
    end

    private def call(verb : String, &)
      raise Adapter::Unsupported.new(@adapter.name, verb) unless supports?(verb)
      c = compute(verb)
      @adapter.guard { yield c }
    end
  end
end
