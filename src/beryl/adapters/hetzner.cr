require "api-hetzner/hetzner_api"
require "../adapter"

module Beryl::Adapter
  # Adaptateur Hetzner Robot : serveurs dédiés (adoc/provider-adapters-architecture.adoc,
  # étape 7). Écrit avec le seul contrat, sans toucher à la CLI.
  #
  # L'API Robot n'a pas de tâche à interroger. Le rescue y est un ordre
  # de démarrage à usage unique (`/boot/<n>/rescue`, `active`) : Hetzner
  # l'efface quand le serveur démarre dessus. Une tâche est finie quand
  # aucun ordre de rescue n'attend plus : rescue réellement démarré, ou
  # retour au disque (ordre retiré avant le redémarrage).
  class Hetzner < Abstract
    include Compute

    # Passerelle IPv6 de tout serveur dédié Hetzner (documentation Robot).
    IPV6_GATEWAY = "fe80::1"
    # Préfixe du bloc IPv6 de tout serveur dédié Hetzner ; l'API ne donne
    # que l'adresse du réseau (`server_ipv6_net`).
    IPV6_PREFIX = 64

    adapter :hetzner, "Hetzner Robot"
    api_error HetznerApi::Error
    # Web service user du panel Robot (authentification HTTP Basic).
    client(HetznerApi::Client) { HetznerApi::Client.new(username: credential(:user), password: credential(:password)) }
    # Ordre de saisie de `beryl init` : l'utilisateur, puis son mot de passe.
    credential :user, env: "HETZNER_ROBOT_USER",
      help: "Web service user Robot (Settings → Web service and app settings), distinct du compte Robot"
    credential :password, env: "HETZNER_ROBOT_PASSWORD", secret: true,
      help: "Mot de passe du web service user Robot"
    help_url "https://robot.hetzner.com/preferences/index"
    server_ref :server_number

    def help_details : String?
      <<-TXT
        Créez un web service user dans le panel Robot :
          1. Ouvrez https://robot.hetzner.com/preferences/index
          2. « Web service and app settings » → créez l'utilisateur
          3. Notez l'identifiant (#ws+…) et le mot de passe choisi

        Attention : trois échecs d'authentification depuis une même IP
        la bloquent dix minutes chez Hetzner.
        TXT
    end

    # --- Socle ---

    # Retire l'ordre de rescue s'il attend encore, puis redémarre : sans
    # ordre, le serveur démarre sur son disque.
    def boot_disk!(ref : ServerRef) : Task
      n = id(ref)
      client.boot.deactivate_rescue(n) if client.boot.rescue_status(n).active
      client.reset.execute(n, HetznerApi::Endpoints::ResetType::HW)
      task(ref, ref.value, context: "disk")
    end

    # Hetzner ne déclare ni disques, ni matériel, ni prix dans l'API des
    # serveurs : ces champs restent à nil.
    def inventory(ref : ServerRef) : Inventory
      srv = client.servers.get(id(ref))
      block = ipv6_block(srv)
      Inventory.new(
        commercial_range: srv.product.presence,
        datacenter: srv.dc.presence,
        display_name: srv.server_name.presence,
        ipv4: srv.server_ip.presence,
        ipv6_block: block,
        ipv6_gateway: block ? IPV6_GATEWAY : nil,
      )
    end

    # `hard` : bouton reset ; sinon Ctrl+Alt+Suppr, que tous les serveurs
    # n'acceptent pas (refus clair plutôt qu'un reset dur à la place).
    def reboot!(ref : ServerRef, hard : Bool) : Task
      n = id(ref)
      type = HetznerApi::Endpoints::ResetType::HW
      unless hard
        type = HetznerApi::Endpoints::ResetType::SW
        raise Refused.new(I18n.t("adapter.hetzner.no_soft_reset", id: ref.value)) unless client.reset.types_for(n).includes?(type)
      end
      client.reset.execute(n, type)
      task(ref, ref.value, context: "reboot")
    end

    # Ordre de rescue Linux avec la clé donnée, puis bouton reset. Un
    # ordre déjà en attente est remplacé, pour que la clé soit la bonne.
    # Sans clé, Hetzner rend un mot de passe root, à usage unique.
    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      n = id(ref)
      client.boot.deactivate_rescue(n) if client.boot.rescue_status(n).active
      keys = ssh_key.value.empty? ? [] of String : [ssh_key.value]
      order = client.boot.activate_rescue(n, os: "linux", authorized_keys: keys)
      client.reset.execute(n, HetznerApi::Endpoints::ResetType::HW)
      access = keys.empty? ? order.password.try { |pw| RescueAccess.new("root", pw) } : nil
      task(ref, ref.value, context: "rescue", access: access)
    end

    # Clés du panel ; l'identifiant est leur empreinte MD5, celle que
    # l'ordre de rescue attend.
    def ssh_keys : Array(Beryl::SshKeyInfo)
      client.ssh_keys.list.map { |k| Beryl::SshKeyInfo.new(id: k.fingerprint, name: k.name, public_key: k.data) }
    end

    def task_state(task : Task) : TaskState
      client.boot.rescue_status(id(task.ref)).active ? TaskState::Running : TaskState::Done
    end

    # --- Facultatifs ---

    def find_by_ip(ip : String) : ServerRef?
      client.servers.list
        .find(&.server_ip.==(ip))
        .try { |srv| ServerRef.new(name, srv.server_number.to_s) }
    end

    # Raccourci `<société>/<ID>` : le numéro du serveur.
    def ref_from_id(id : String) : ServerRef?
      id.matches?(/\A\d+\z/) ? ServerRef.new(name, id) : nil
    end

    def ref_example : String?
      "2345678" # i18n: format
    end

    # Nom du serveur dans le panel Robot (`POST /server/<n>`, `server_name`).
    def rename!(ref : ServerRef, name : String) : Nil
      client.call("POST", "/server/#{id(ref)}", body_form: {"server_name" => name})
      nil
    end

    # Reverse posé par adresse, IPv4 comme IPv6 (`block` sans objet).
    def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
      client.rdns.set(ip, fqdn.rchop('.'))
      nil
    end

    def servers : Array(ServerRef)
      client.servers.list.map { |srv| ServerRef.new(name, srv.server_number.to_s) }
    end

    private def id(ref : ServerRef) : Int32
      ref.value.to_i? || raise InvalidRef.new(name, ref_field, ref.value)
    end

    private def ipv6_block(srv : HetznerApi::Endpoints::Server) : String?
      net = srv.server_ipv6_net.presence
      return unless net
      net.includes?('/') ? net : "#{net}/#{IPV6_PREFIX}"
    end
  end
end
