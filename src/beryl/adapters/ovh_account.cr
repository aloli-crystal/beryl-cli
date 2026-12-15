module Beryl::Adapter
  # Compte OVH, commun aux serveurs dédiés et aux VPS : identifiants de
  # l'application, consumer key générée par `beryl add-provider` avec les
  # droits exacts dont beryl a besoin, révocation de la clé remplacée.
  abstract class OvhBase < Abstract
    credential :application_key, env: "OVH_APPLICATION_KEY", secret: true,
      help: "Clé applicative (générée à l'URL d'aide)"
    credential :application_secret, env: "OVH_APPLICATION_SECRET", secret: true,
      help: "Secret applicatif (donné une fois à la génération)"
    # Pas demandée à l'opérateur : `bootstrap_credentials` la génère
    # (`POST /auth/credential`), il n'a qu'à la valider dans le navigateur.
    credential :consumer_key, env: "OVH_CONSUMER_KEY", secret: true, optional: true,
      help: "Consumer key (générée auto par beryl init)"
    credential :endpoint, env: "OVH_ENDPOINT", optional: true, default: "eu",
      help: "Datacenter (eu|ca|us|kimsufi_eu|kimsufi_ca|soyoustart_eu|soyoustart_ca)"
    help_url "https://eu.api.ovh.com/createApp/ (pour générer l'APP_KEY + APP_SECRET initiaux)"

    # Routes OVH que beryl appelle. Injectées dans la `consumer_key`
    # au moment de la création via `POST /auth/credential`. Les `*`
    # sont des wildcards supportés par OVH (pattern « tout sous ce
    # préfixe avec un / »). ATTENTION : `/me/sshKey/*` NE matche PAS
    # `/me/sshKey` nu (endpoint de liste). Il faut les deux :
    #   - `/me/sshKey`   → GET pour lister les noms de clés
    #   - `/me/sshKey/*` → GET pour récupérer le détail d'une clé
    # Même logique pour `/dedicated/server` et `/domain/zone`.
    REQUIRED_ACCESS_RULES = [
      {verb: "GET", path: "/dedicated/server"},   # liste des serveurs
      {verb: "GET", path: "/dedicated/server/*"}, # détails + sous-routes
      {verb: "PUT", path: "/dedicated/server/*"},
      {verb: "POST", path: "/dedicated/server/*"},
      # Clé précédente révoquée après une régénération, anciennes clés
      # listées et révoquées (`beryl ovh-credentials`) : pas de clés orphelines.
      {verb: "DELETE", path: "/me/api/credential/*"},
      {verb: "GET", path: "/me/api/credential"},
      {verb: "GET", path: "/me/api/credential/*"},
      # Courriels d'OVH : lien vers le mot de passe du rescue d'un VPS.
      {verb: "GET", path: "/me/notification/email/history"},
      {verb: "GET", path: "/me/notification/email/history/*"},
      {verb: "GET", path: "/me/sshKey"},     # liste des clés SSH
      {verb: "GET", path: "/me/sshKey/*"},   # contenu d'une clé
      {verb: "GET", path: "/domain/zone"},   # liste des zones
      {verb: "GET", path: "/domain/zone/*"}, # records d'une zone
      {verb: "POST", path: "/domain/zone/*/record"},
      {verb: "PUT", path: "/domain/zone/*/record/*"},    # màj d'un record (ensure_record)
      {verb: "DELETE", path: "/domain/zone/*/record/*"}, # suppression d'un record
      {verb: "POST", path: "/domain/zone/*/refresh"},
      # Domaine (≠ zone) : fiche + serveurs DNS (/domain/{d}/nameServer…), et
      # leur remplacement (domaine transféré chez OVH, outil zimbra, oct. 2026).
      {verb: "GET", path: "/domain/*"},
      {verb: "POST", path: "/domain/*/nameServers/update"},
      # Filtres réseau d'OVH (`beryl firewall`) : mode pare-feu GAME et
      # pare-feu réseau, lecture (listes et détails) et changement d'état.
      # `GET /ip` (liste) : bloc d'une adresse, pour le reverse IPv6.
      {verb: "GET", path: "/ip"},
      {verb: "GET", path: "/ip/*"},
      {verb: "PUT", path: "/ip/*/firewall/*"},
      {verb: "PUT", path: "/ip/*/game/*"},
      {verb: "PUT", path: "/ip/*/reverse"},
      {verb: "POST", path: "/ip/*/reverse"},
      {verb: "GET", path: "/services/*"}, # prix/mois (billing) + infos service
      {verb: "PUT", path: "/services/*"}, # displayName rename (avril 2026)
      # VPS (feuille de route `adoc/vps-support.adoc`) : liste, fiche,
      # IP, tâches ; passage en rescue et retour sur le disque
      # (`PUT` de `netbootMode`), redémarrage (`POST …/reboot`).
      {verb: "GET", path: "/vps"},      # liste des VPS
      {verb: "GET", path: "/vps/*"},    # fiche + sous-routes (ips, tasks…)
      {verb: "POST", path: "/vps/*"},   # reboot, actions
      {verb: "PUT", path: "/vps/*"},    # netbootMode (rescue ↔ disque)
      {verb: "GET", path: "/vrack"},    # liste des vRacks
      {verb: "GET", path: "/vrack/*"},  # serveurs/interfaces du vRack + tasks
      {verb: "POST", path: "/vrack/*"}, # rattacher (dedicatedServer ET dedicatedServerInterface)
    ]

    # Détails affichés pendant `beryl init` : beryl génère la consumer
    # key automatiquement via `POST /auth/credential`, l'opérateur n'a
    # donc qu'à cocher « autoriser » dans le navigateur. Les routes
    # listées ci-dessous sont injectées automatiquement par le hook
    # `bootstrap_credentials` — documentation uniquement.
    def help_details : String?
      lines = [] of String
      lines << "Beryl générera la consumer key lui-même avec ces droits :"
      REQUIRED_ACCESS_RULES.each { |r| lines << "  #{r[:verb].ljust(5)} #{r[:path]}" }
      lines << "Après création, ouvrez l'URL de validation dans le navigateur."
      lines.join("\n")
    end

    def bootstrap_plan : String?
      "appel `POST /auth/credential` avec #{REQUIRED_ACCESS_RULES.size} droits → URL de validation à ouvrir dans le navigateur" # i18n: aide add-provider
    end

    # Génère la consumer key OVH si absente (ou si force_regen).
    # Utilise `POST /auth/credential` du shard ovh-api 0.4.0 avec
    # la liste exacte des access rules de `REQUIRED_ACCESS_RULES`.
    #
    # Flux utilisateur :
    #   1. Requête API → retourne une URL de validation
    #   2. Beryl ouvre le navigateur (macOS `open`, Linux `xdg-open`)
    #   3. L'utilisateur clique « autoriser » dans OVH
    #   4. Beryl attend une confirmation (Entrée)
    #   5. La consumer_key est stockée dans env
    #   6. La clé précédente (régénération) est révoquée chez OVH, une fois
    #      la nouvelle validée : pas de clés inutilisées qui s'accumulent
    def bootstrap_credentials(env : Hash(String, String), force_regen : Bool = false, interactive : Bool = true) : Hash(String, String)
      existing = env["OVH_CONSUMER_KEY"]?
      return env if existing && !existing.empty? && !force_regen

      app_key = env["OVH_APPLICATION_KEY"]?
      app_secret = env["OVH_APPLICATION_SECRET"]?
      endpoint = env["OVH_ENDPOINT"]? || "eu"
      if app_key.nil? || app_key.empty? || app_secret.nil? || app_secret.empty?
        raise "OVH_APPLICATION_KEY et OVH_APPLICATION_SECRET requis avant de générer la consumer key"
      end

      # Identifiant de la clé remplacée, lu AVANT la nouvelle demande (nil :
      # pas de clé, ou clé déjà invalide).
      previous = existing && !existing.empty? ? current_credential(app_key, app_secret, endpoint, existing) : nil

      rules = REQUIRED_ACCESS_RULES.map do |r|
        OvhApi::Endpoints::AccessRule.new(method: r[:verb], path: r[:path])
      end

      STDERR.puts "[beryl init] OVH : génération d'une consumer key avec #{rules.size} access rule(s)..."
      temp_client = OvhApi::Client.new(
        application_key: app_key,
        application_secret: app_secret,
        endpoint: self.class.endpoint_symbol(endpoint) || raise(I18n.t("adapter.ovh.bad_endpoint", endpoint: endpoint.inspect)),
      )
      result = temp_client.auth.request_consumer_key(rules)

      STDERR.puts "[beryl init] OVH : ouvrez cette URL dans votre navigateur pour valider :"
      STDERR.puts "             #{result.validation_url}"
      STDERR.puts "             (Après « Authorize », OVH affiche un message déconcertant"
      STDERR.puts "              « Authorize %!s(<nil>) » — c'est un bug d'affichage chez eux,"
      STDERR.puts "              la clé est bien créée et stockée par beryl.)"

      if interactive
        STDERR.print "[beryl init] OVH : Tapez Entrée une fois la clé validée côté OVH... "
        STDERR.flush
        STDIN.gets
      else
        STDERR.puts "[beryl init] OVH : --non-interactive → la clé est enregistrée telle quelle."
        STDERR.puts "             Elle sera utilisable une fois validée côté OVH."
      end

      # Interroge OVH pour confirmer la validation et afficher la
      # date d'expiration. Si l'appel échoue (clé pas encore validée,
      # API qui hoquette…), on continue — la clé est déjà stockée,
      # l'info d'expiration n'est qu'un confort.
      info = current_credential(app_key, app_secret, endpoint, result.consumer_key)
      report_credential_expiration(info) if info
      if previous
        signed = signed_client(app_key, app_secret, endpoint, result.consumer_key)
        STDERR.puts "[beryl init] OVH : #{revoke_previous(signed, previous.credential_id, info)}" # i18n: format
      end

      updated = env.dup
      updated["OVH_CONSUMER_KEY"] = result.consumer_key
      updated
    end

    # `GET /auth/currentCredential` avec une consumer key : identifiant,
    # état, expiration. nil sur erreur (clé en `pendingValidation` si
    # l'utilisateur a tapé Entrée trop vite, clé révoquée, API qui hoquette…)
    # — info annexe, on ne bloque pas le flux.
    private def current_credential(
      app_key : String,
      app_secret : String,
      endpoint : String,
      consumer_key : String,
    ) : OvhApi::Endpoints::CredentialInfo?
      signed_client(app_key, app_secret, endpoint, consumer_key).auth.current_credential
    rescue
      nil
    end

    private def signed_client(app_key : String, app_secret : String, endpoint : String, consumer_key : String) : OvhApi::Client
      OvhApi::Client.new(
        application_key: app_key,
        application_secret: app_secret,
        consumer_key: consumer_key,
        endpoint: self.class.endpoint_symbol(endpoint) || raise(I18n.t("adapter.ovh.bad_endpoint", endpoint: endpoint.inspect)),
      )
    end

    # Durée de validité restante de la nouvelle clé.
    private def report_credential_expiration(info : OvhApi::Endpoints::CredentialInfo) : Nil
      if days = info.days_until_expiration
        date = info.expiration.not_nil!.to_s("%d/%m/%Y")
        STDERR.puts "[beryl init] OVH : consumer key valide pendant #{days} jour(s) (jusqu'au #{date})."
        STDERR.puts "             Relancez `beryl init ovh --regen-credentials` pour renouveler."
      else
        STDERR.puts "[beryl init] OVH : consumer key en validité illimitée."
      end
    end

    # Révoque la clé remplacée (`DELETE /me/api/credential/{id}`), avec la
    # NOUVELLE clé (`client`) et seulement une fois celle-ci validée : tant
    # qu'elle ne l'est pas, l'ancienne reste la seule utilisable. Rend le
    # message pour l'utilisateur (échec : identifiant à révoquer à la main).
    def revoke_previous(client : OvhApi::Client, previous_id : Int64, info : OvhApi::Endpoints::CredentialInfo?) : String
      return I18n.t("add-provider.revoke.same", id: previous_id.to_s) if info && info.credential_id == previous_id
      unless info && info.status == "validated"
        return I18n.t("add-provider.revoke.kept", id: previous_id.to_s)
      end
      client.call("DELETE", "/me/api/credential/#{previous_id}")
      I18n.t("add-provider.revoke.done", id: previous_id.to_s)
    rescue ex : OvhApi::Error
      I18n.t("add-provider.revoke.failed", id: previous_id.to_s, message: ex.message.to_s)
    end

    # Convertit la String `OVH_ENDPOINT` en Symbol attendu par
    # `OvhApi::Client`. Les String pures sont interprétées comme
    # URLs par le shard, donc on doit mapper explicitement les noms
    # courts vers leurs symboles.
    def self.endpoint_symbol(endpoint : String) : Symbol?
      case endpoint
      when "eu"            then :eu
      when "ca"            then :ca
      when "us"            then :us
      when "kimsufi_eu"    then :kimsufi_eu
      when "kimsufi_ca"    then :kimsufi_ca
      when "soyoustart_eu" then :soyoustart_eu
      when "soyoustart_ca" then :soyoustart_ca
      end
    end
  end
end
