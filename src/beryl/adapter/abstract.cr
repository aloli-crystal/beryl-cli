module Beryl::Adapter
  # Base de tout adaptateur d'hébergeur (adoc/provider-adapters-architecture.adoc).
  #
  # Un adaptateur hérite de cette classe, inclut `Compute`, `Dns` ou les
  # deux, et se décrit par quelques macros :
  #
  #     class Beryl::Adapter::Exemple < Beryl::Adapter::Abstract
  #       include Beryl::Adapter::Compute
  #
  #       adapter :exemple, "Exemple Cloud"
  #       api_error ExempleApi::Error
  #       client(ExempleApi::Client) { ExempleApi::Client.new(credential(:token)) }
  #       credential :token, env: "EXEMPLE_TOKEN", help: "Jeton d'API", secret: true
  #       help_url "https://console.exemple.test/api"
  #       server_ref :server_id
  #
  #       def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
  #         …
  #     end
  #
  # Les verbes obligatoires sont des `abstract def` de `Compute` et `Dns` :
  # un adaptateur incomplet ne compile pas. Les verbes facultatifs qu'il
  # définit sont relevés à la compilation (`defined_verbs`) : aucune liste
  # à tenir à la main. Comptent les méthodes écrites dans la classe de
  # l'adaptateur et dans ses bases communes (`OvhBase`), pas celles
  # d'`Abstract` ou des capacités, qui lèvent `Unsupported`.
  abstract class Abstract
    # Nom stable : valeur de `provider:` dans la fiche, nom du bloc
    # `<adaptateur>:`, clé du registre.
    abstract def name : String

    # Nom affiché (« OVHcloud »).
    abstract def display_name : String
    # Valeur de `provider:` dans la fiche, et nom de son bloc : le nom de
    # l'adaptateur, sauf pour une variante (`ovh_vps` → `ovh`).
    abstract def provider_name : String
    # Sorte de machine servie (`kind:` de la fiche) ; nil = serveurs
    # dédiés (`kind: dedicated`).
    abstract def machine_kind : String?

    # Variables d'environnement attendues, pour `beryl init`.
    abstract def credentials : Array(Beryl::EnvVarSpec)

    # Verbes facultatifs définis par la classe de l'adaptateur.
    abstract def defined_verbs : Array(String)

    @env_override : Hash(String, String)? = nil

    # `--debug` : l'adaptateur y écrit chaque requête à l'API et sa
    # réponse brute (nil : rien). Sans effet chez qui ne trace pas.
    property trace : IO? = nil

    # Remplace l'environnement lu par `credential` (specs, comptes).
    def env=(env : Hash(String, String)) : Nil
      @env_override = env
    end

    # Amorçage des identifiants par `beryl init`, une fois les variables de
    # base saisies (ex. OVH : consumer key générée par l'API). Rend `env`,
    # complété au besoin ; idempotent. Par défaut : rien à faire.
    def bootstrap_credentials(env : Hash(String, String), force_regen : Bool = false, interactive : Bool = true) : Hash(String, String)
      env
    end

    # Ce que fera `bootstrap_credentials`, pour l'essai à blanc de
    # `beryl add-provider` ; nil s'il ne fait rien.
    def bootstrap_plan : String?
      nil
    end

    # Aide affichée par `beryl init` (droits à cocher…) ; nil si aucune.
    def help_details : String?
      nil
    end

    # Page du panel où créer les identifiants ; nil si aucune.
    def help_url : String?
      nil
    end

    # Capacités, déduites des modules inclus.
    def capabilities : Array(Symbol)
      caps = [] of Symbol
      caps << :compute if is_a?(Compute)
      caps << :dns if is_a?(Dns)
      caps
    end

    # Vrai si l'adaptateur sait faire `verb` : verbe obligatoire d'une
    # capacité incluse, ou verbe facultatif défini par la classe.
    def supports?(verb : String | Symbol) : Bool
      v = verb.to_s
      return true if is_a?(Compute) && COMPUTE_VERBS.includes?(v)
      return true if is_a?(Dns) && DNS_VERBS.includes?(v)
      defined_verbs.includes?(v)
    end

    # Vrai si tous les identifiants obligatoires sont présents.
    def available? : Bool
      credentials.all? { |spec| spec.optional || !env_value(spec.name).presence.nil? }
    end

    # Valeur d'un identifiant déclaré par `credential`. Lève `AuthError`
    # s'il manque.
    def credential(key : Symbol) : String
      spec = credentials.find { |s| s.name == credential_env(key) } ||
             raise ArgumentError.new("#{name} : credential :#{key} non déclaré") # i18n: erreur de programmation
      env_value(spec.name).presence || spec.default || raise AuthError.new(name, spec.name)
    end

    # Variable d'identifiant de l'hébergeur (`.env` du compte, ou `env=`),
    # pour construire le client : `AuthError` si elle manque.
    protected def required_env(var : String) : String
      env_value(var).presence || raise AuthError.new(name, var)
    end

    # Variable d'identifiant facultative ; nil si absente ou vide.
    protected def optional_env(var : String) : String?
      env_value(var).presence
    end

    # Exécute un appel à l'API en traduisant ses erreurs en `ApiError`.
    # Redéfini par la macro `api_error`.
    def guard(&)
      yield
    end

    private def env_value(var : String) : String?
      if env = @env_override
        env[var]?
      else
        ENV[var]?
      end
    end

    # Nom de la variable d'environnement d'un identifiant. Redéfini par la
    # macro `credential`.
    protected def credential_env(key : Symbol) : String?
      nil
    end

    # Lit une valeur du bloc `<adaptateur>:` de la fiche, chaîne ou entier.
    protected def ref_value(host : Beryl::Config::ResolvedHost, field : String) : String?
      block = host.merged[YAML::Any.new(provider_name)]?.try(&.as_h?)
      return unless block
      raw = block[YAML::Any.new(field)]?
      return unless raw
      (raw.as_s? || raw.as_i64?.try(&.to_s)).presence
    end

    # --- DSL ---

    # Nom stable et nom affiché ; enregistre une instance dans le registre.
    #
    # Variante d'un hébergeur pour une sorte de machine : `provider:` donne
    # le `provider:` de la fiche, `kind:` la sorte servie. Ex. :
    # `adapter :ovh_vps, "OVHcloud VPS", provider: :ovh, kind: :vps`.
    macro adapter(name, display_name, provider = nil, kind = nil)
      def name : String
        {{ name.id.stringify }}
      end

      def display_name : String
        {{ display_name }}
      end

      def provider_name : String
        {{ (provider || name).id.stringify }}
      end

      def machine_kind : String?
        {{ kind ? kind.id.stringify : nil }}
      end

      ::Beryl::Adapter.register(new)
    end

    # Classe d'erreur de l'API de l'hébergeur, traduite en `ApiError`.
    macro api_error(klass)
      def guard(&)
        yield
      rescue ex : {{ klass }}
        raise ::Beryl::Adapter::ApiError.new(name, ex.message, ex)
      end
    end

    # Client d'API construit à la demande, une fois ; `client=` l'injecte
    # dans les specs.
    macro client(type, &block)
      @__client : {{ type }}? = nil

      def client=(@__client : {{ type }}) : Nil
      end

      def client : {{ type }}
        @__client ||= begin
          {{ block.body }}
        end
      end
    end

    # Identifiant lu dans l'environnement (`.env` du compte).
    macro credential(key, env, help, secret = false, optional = false, default = nil)
      CREDENTIALS << ::Beryl::EnvVarSpec.new(
        name: {{ env }},
        description: {{ help }},
        optional: {{ optional }},
        default: {{ default }},
        secret: {{ secret }},
      )
      CREDENTIAL_KEYS[{{ key }}] = {{ env }}

      def credentials : Array(::Beryl::EnvVarSpec)
        CREDENTIALS
      end

      protected def credential_env(key : Symbol) : String?
        CREDENTIAL_KEYS[key]?
      end
    end

    # Page du panel où créer les identifiants.
    macro help_url(url)
      def help_url : String?
        {{ url }}
      end
    end

    # Champ du bloc `<adaptateur>:` qui identifie le serveur.
    macro server_ref(field)
      def ref_field : String
        {{ field.id.stringify }}
      end

      def server_ref(host : ::Beryl::Config::ResolvedHost) : ::Beryl::Adapter::ServerRef?
        ref_value(host, ref_field).try { |v| ::Beryl::Adapter::ServerRef.new(name, v) }
      end
    end

    macro inherited
      CREDENTIALS     = [] of ::Beryl::EnvVarSpec
      CREDENTIAL_KEYS = {} of Symbol => String

      # `credentials` et `credential_env` sont définis par la macro
      # `credential` : les définir ici écraserait, dans une sous-classe,
      # ceux d'une base commune (`OvhBase`).
      macro finished
        # Verbes écrits dans la classe ou dans une base commune entre elle
        # et `Abstract`.
        def defined_verbs : Array(String)
          names = [] of String
          \{% for t in [@type] + @type.ancestors %}
            \{% if t < ::Beryl::Adapter::Abstract %}
              \{% for m in t.methods %}
                names << \{{ m.name.stringify }}
              \{% end %}
            \{% end %}
          \{% end %}
          ::Beryl::Adapter::OPTIONAL_VERBS.select { |v| names.includes?(v) }
        end
      end
    end
  end
end
