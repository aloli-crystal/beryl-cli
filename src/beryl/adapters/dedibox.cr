require "api-dedibox/dedibox_api"
require "../adapter"
require "../providers"

module Beryl::Adapter
  # Adaptateur Dedibox (Scaleway Dedibox, ex-Online) (adoc/provider-adapters-architecture.adoc).
  #
  # L'API Dedibox n'a pas de tâche à interroger : elle accepte ou refuse le
  # redémarrage, et expose le mode de démarrage du serveur (`boot_mode`).
  # La tâche porte en `context` le mode attendu ; l'arrivée réelle se
  # constate ensuite par SSH, comme aujourd'hui.
  #
  # Transition : clés SSH et identifiants lus par `Beryl::Providers::Dedibox`.
  class Dedibox < Abstract
    include Compute

    adapter :dedibox, "Scaleway Dedibox"
    api_error DediboxApi::ApiError
    # Jeton Bearer (console.online.net → API).
    client(DediboxApi::Client) { DediboxApi::Client.new(token: required_env("DEDIBOX_TOKEN")) }
    server_ref :server_id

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

    # Dedibox pose d'office toutes les clés du compte sur le rescue :
    # aucune clé à désigner. Référence vide, ignorée par `rescue!`.
    def rescue_key(host : Beryl::Config::ResolvedHost) : SshKeyRef?
      SshKeyRef.new("")
    end

    # Rien à écrire dans le fichier du domaine, pour la même raison.
    def ssh_key_settings(key_id : String) : Hash(String, String | Array(String))
      {} of String => String | Array(String)
    end

    # --- Socle ---

    # Un refus (`false`) n'arrête pas, comme pour `rescue!` : l'API le
    # renvoie parfois alors que le serveur redémarre ; l'attente SSH
    # tranche.
    def boot_disk!(ref : ServerRef) : Task
      client.servers.reboot_to_disk(id(ref), reason: "beryl boot-hd")
      task(ref, ref.value, context: "normal")
    end

    def inventory(ref : ServerRef) : Inventory
      srv = client.servers.info(id(ref))
      Inventory.new(
        commercial_range: srv.offer.presence,
        display_name: srv.hostname.presence,
        ipv4: srv.public_ip,
        ipv6: srv.ips.find { |ip| ip.public? && ip.address.includes?(':') }.try(&.address),
      )
    end

    # Dedibox ne connaît qu'un redémarrage, électrique : `hard` est sans
    # effet. Il démarre sur le disque, comme `beryl reboot --hard`.
    def reboot!(ref : ServerRef, hard : Bool) : Task
      boot_disk!(ref)
    end

    # Le rescue Dedibox s'ouvre à `sd-<id>`, par les clés du compte ; le
    # mot de passe rendu par `prepare_rescue` sert à `sudo` pour promouvoir
    # root. Un refus du redémarrage (`false`) n'arrête pas : l'API le
    # renvoie parfois alors que le serveur redémarre bel et bien (constaté
    # sur le terrain) ; la commande guette la chute de sshd, qui tranche.
    def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
      creds = client.servers.prepare_rescue(id(ref))
      client.servers.reboot(id(ref), reason: "beryl rescue")
      task(ref, ref.value, context: "rescue", access: RescueAccess.new(creds.login, creds.password))
    end

    def ssh_keys : Array(Beryl::SshKeyInfo)
      legacy.list_ssh_keys
    end

    def task_state(task : Task) : TaskState
      client.servers.info(id(task.ref)).boot_mode == task.context ? TaskState::Done : TaskState::Running
    end

    # Le mode de démarrage change dès la demande, avant le redémarrage.
    def confirms_reboot? : Bool
      false
    end

    # --- Facultatifs ---

    def find_by_ip(ip : String) : ServerRef?
      client.servers.list
        .find { |sid| client.servers.info(sid).public_ip == ip }
        .try { |sid| ServerRef.new(name, sid.to_s) }
    end

    # Nom du serveur dans la console (`PUT /server/{id}`, `hostname`).
    def rename!(ref : ServerRef, name : String) : Nil
      client.servers.update_hostname(id(ref), name)
    end

    def servers : Array(ServerRef)
      client.servers.list.map { |sid| ServerRef.new(name, sid.to_s) }
    end

    # Raccourci `<société>/<ID>` : l'identifiant entier du serveur.
    def ref_from_id(id : String) : ServerRef?
      id.matches?(/\A\d+\z/) ? ServerRef.new(name, id) : nil
    end

    def ref_example : String?
      "186260" # i18n: format
    end

    private def id(ref : ServerRef) : Int32
      ref.value.to_i? || raise InvalidRef.new(name, ref_field, ref.value)
    end

    # Provider sans client : métadonnées, lisibles avant que les
    # identifiants existent (`beryl init`).
    private def meta : Beryl::Providers::Dedibox
      Beryl::Providers::Dedibox.new
    end

    # Provider sur le client de l'adaptateur : appels à l'API.
    private def legacy : Beryl::Providers::Dedibox
      Beryl::Providers::Dedibox.new(client)
    end
  end
end
