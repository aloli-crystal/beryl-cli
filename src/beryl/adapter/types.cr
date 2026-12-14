module Beryl::Adapter
  # Référence d'un serveur chez son hébergeur, telle que l'adaptateur la
  # comprend : `service_name` OVH, UUID Scaleway, entier Dedibox mis en
  # chaîne… `value` est opaque pour le reste de beryl. `zone` sert aux
  # hébergeurs qui l'exigent en plus de l'identifiant (Scaleway).
  record ServerRef, adapter : String, value : String, zone : String? = nil do
    def to_s(io : IO) : Nil
      io << adapter << ':' << value
      if z = zone
        io << " (" << z << ')'
      end
    end
  end

  # Moyen d'entrer sur un rescue démarré, pour y rendre root joignable par
  # la clé locale (`beryl rescue`) :
  #
  # * `root`, sans mot de passe : root entre déjà par clé (OVH dédié) ;
  # * `root`, avec mot de passe : on se connecte par mot de passe pour
  #   poser la clé (VPS OVH, mot de passe lu dans le courriel d'OVH) ;
  # * un autre utilisateur : il entre par clé, puis `sudo` (avec
  #   `password` s'il est donné) promeut root (Scaleway, Dedibox).
  #
  # `password` ne va jamais au journal ni sur une ligne de commande.
  record RescueAccess, user : String = "root", password : String? = nil do
    # Vrai si root entre déjà par clé : rien à faire.
    def root_by_key? : Bool
      user == "root" && password.nil?
    end

    # Masque le mot de passe (`inspect`, journal, messages d'erreur).
    def inspect(io : IO) : Nil
      io << "RescueAccess(" << user << (password ? ", password: ***" : "") << ')'
    end

    def to_s(io : IO) : Nil
      inspect(io)
    end
  end

  # Référence d'une clé SSH du panel, telle que l'adaptateur l'attend pour
  # un rescue : label OVH, UUID Scaleway…
  record SshKeyRef, value : String

  # État d'une tâche asynchrone de l'hébergeur (rescue, reboot…), ramené à
  # quatre valeurs par l'adaptateur.
  enum TaskState
    Done
    Failed
    Pending
    Running

    def terminal? : Bool
      done? || failed?
    end
  end

  # Prix de renouvellement déclaré par l'hébergeur. `currency` : nil si
  # l'API ne la donne pas (devise du compte).
  record Price, amount : Float64, currency : String?, period_months : Int32 do
    # Montant ramené au mois, pour les totaux du parc.
    def monthly : Float64
      period_months > 1 ? amount / period_months : amount
    end

    # « 89.99 € », « 79.00 USD », « 960.00 € / 12 mois » ; sans devise
    # connue, le montant seul.
    def to_s(io : IO) : Nil
      io << "%.2f" % amount
      case currency
      when nil   then nil
      when "EUR" then io << " €"
      else            io << ' ' << currency
      end
      io << " / " << period_months << " mois" if period_months > 1
    end
  end

  # Facturation d'un serveur chez l'hébergeur (`beryl terminate`). Dates
  # au format AAAA-MM-JJ.
  #
  # * `can_terminate` : faux si l'hébergeur refuse la résiliation par
  #   l'API (seul son espace client la fait) ;
  # * `expired` : échéance passée, plus rien ne se rétablit par l'API ;
  # * `status` : écart signalé par l'hébergeur, tel quel, pour l'affichage
  #   (nil quand tout est normal) ;
  # * `terminating` : le serveur ne sera plus renouvelé, l'hébergeur le
  #   supprime à `expiration`.
  record Billing,
    automatic_renewal : Bool? = nil,
    can_terminate : Bool = true,
    engaged_up_to : String? = nil,
    expiration : String? = nil,
    expired : Bool = false,
    price : Price? = nil,
    status : String? = nil,
    terminating : Bool = false

  # Un filtre du pare-feu amont de l'hébergeur sur une IP (OVH : mode
  # pare-feu GAME, pare-feu réseau). `label` : nom lisible, donné par
  # l'adaptateur. `present` faux : le filtre n'existe pas pour cette IP ;
  # `enabled` nil : réponse sans l'état. `error` : l'hébergeur n'a pas su
  # répondre, message tel quel ; rien n'en est déduit (ni absent, ni coupé)
  # et rien n'est changé.
  record FirewallFilter, label : String, present : Bool, enabled : Bool?, error : String? = nil do
    # Vrai si le filtre existe et diffère de l'état voulu. Un filtre absent
    # n'est jamais créé.
    def to_change?(on : Bool) : Bool
      present && enabled != on
    end
  end

  # État du pare-feu amont de l'hébergeur pour une IP : ses filtres, et
  # des remarques en lecture seule (absorption anti-DDoS en cours…).
  record FirewallState, filters : Array(FirewallFilter), notes : Array(String) = [] of String do
    # Filtres présents qui diffèrent de l'état voulu.
    def to_change(on : Bool) : Array(FirewallFilter)
      filters.select(&.to_change?(on))
    end
  end

  # Ce que l'hébergeur déclare d'un serveur, au format neutre. Un champ que
  # l'hébergeur ne fournit pas reste à nil : jamais de valeur inventée.
  record Inventory,
    commercial_range : String? = nil,
    datacenter : String? = nil,
    disks : Beryl::DiskInventory? = nil,
    display_name : String? = nil,
    hardware : Beryl::HardwareSpec? = nil,
    ipv4 : String? = nil,
    ipv6 : String? = nil,
    ipv6_block : String? = nil,
    ipv6_gateway : String? = nil,
    price : Price? = nil,
    rack : String? = nil

  # Tâche lancée chez l'hébergeur. `wait!` interroge l'adaptateur jusqu'à
  # un état terminal. `sleeper` est remplaçable dans les specs.
  #
  # `context` : donnée propre à l'adaptateur, opaque pour beryl (état
  # attendu, file de tâches à interroger…). `access` : moyen d'entrer sur
  # le rescue, quand l'hébergeur le donne dès la demande (Dedibox).
  # Demande d'installation d'un système par l'hébergeur (`os_install!`) :
  # modèle de son catalogue, nom d'hôte, clé SSH publique posée pour root,
  # pools ZFS de la fiche (`linux.zfs` ; vide → partitionnement par défaut
  # du modèle) et swap en Gio.
  record OsInstall,
    image : String,
    hostname : String,
    ssh_key : String,
    pools : Array(Beryl::Config::Pool) = [] of Beryl::Config::Pool,
    swap_gb : Int32 = 4

  class Task
    getter access : RescueAccess?
    getter adapter : Compute
    getter context : String?
    getter id : String
    getter ref : ServerRef

    def initialize(@adapter : Compute, @id : String, @ref : ServerRef, @context : String? = nil, @access : RescueAccess? = nil)
    end

    # État de la tâche ; une erreur d'API devient `ApiError`.
    def state : TaskState
      a = @adapter
      a.is_a?(Abstract) ? a.guard { a.task_state(self) } : a.task_state(self)
    end

    # Commentaire de l'hébergeur sur la tâche (cause d'un échec…), tel
    # quel ; nil s'il n'en donne pas, ou s'il est illisible : il ne sert
    # qu'à l'affichage.
    def comment : String?
      a = @adapter
      return unless a.is_a?(Abstract) && a.supports?("task_comment")
      a.guard { a.task_comment(self) }.presence
    rescue Error
      nil
    end

    # Attend la fin de la tâche. Lève `TaskFailed` si l'hébergeur la
    # déclare en échec, `TaskTimeout` au-delà de `timeout`. `on_state` est
    # appelé à chaque changement d'état, le premier compris (journal).
    def wait!(
      timeout : Time::Span = 15.minutes,
      interval : Time::Span = 10.seconds,
      sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep(span); nil },
      on_state : Proc(TaskState, Nil)? = nil,
    ) : self
      deadline = Time.instant + timeout
      last = nil
      loop do
        current = state
        on_state.try(&.call(current)) if current != last
        last = current
        return self if current.done?
        raise TaskFailed.new(self, comment) if current.failed?
        raise TaskTimeout.new(self, timeout) if Time.instant >= deadline
        sleeper.call(interval)
      end
    end
  end
end

# Types partagés par les adaptateurs et la CLI, hors de `Beryl::Adapter`
# pour garder leurs noms historiques.
module Beryl
  # Variable d'environnement attendue par un adaptateur (macro
  # `credential`) : `beryl add-provider` la demande, l'enregistre dans le
  # compte et affiche son aide.
  struct EnvVarSpec
    getter name : String        # "OVH_APPLICATION_KEY"
    getter description : String # "Clé applicative (panel OVH → Mes APIs)"
    getter optional : Bool
    getter default : String?
    getter secret : Bool # masque l'écho à l'écran (tokens)

    def initialize(
      @name : String,
      @description : String,
      @optional : Bool = false,
      @default : String? = nil,
      @secret : Bool = false,
    )
    end
  end

  # Clé SSH enregistrée chez un hébergeur (`Compute#ssh_keys`).
  #
  # `id` : identifiant stable chez l'hébergeur (label OVH, UUID
  # Scaleway…), réutilisé par `Compute#ssh_key_settings`.
  # `name` : nom lisible pour l'humain (souvent égal à `id` chez OVH,
  # distinct chez Scaleway où `id` est un UUID).
  # `public_key` : contenu complet `ssh-ed25519 AAAA... commentaire`,
  # tel que renvoyé par l'API de l'hébergeur. Permet à `beryl init` de
  # matcher avec les `.pub` locaux.
  struct SshKeyInfo
    getter id : String
    getter name : String
    getter public_key : String

    def initialize(@id, @name, @public_key)
    end

    # Extrait le couple « type algo + base64 » d'une clé publique.
    # Ignore le commentaire final (qui peut différer entre la version
    # OVH et le fichier local sans que ce soit la « même » clé au
    # sens cryptographique).
    #
    # Exemple : `"ssh-ed25519 AAAA... philippe@example.com"` → `"ssh-ed25519 AAAA..."`.
    def crypto_fingerprint : String
      tokens = public_key.strip.split(/\s+/, limit: 3)
      tokens.size >= 2 ? "#{tokens[0]} #{tokens[1]}" : public_key.strip
    end
  end

  # Inventaire disques DÉCLARÉ par l'API matériel d'un hébergeur (ex. OVH
  # `specifications/hardware`). Sert à croiser avec les disques réellement
  # vus par l'OS (`lsblk`) pour repérer un disque défaillant non énuméré.
  # `flash` = SSD + NVMe, `spinning` = HDD ; `total` = somme de TOUS les
  # disques déclarés (peut dépasser flash+spinning si un type est inconnu).
  record DiskInventory, flash : Int32, spinning : Int32, total : Int32

  # Caractéristiques matérielles DÉCLARÉES par l'API de l'hébergeur (ex. OVH
  # `specifications/hardware`). Sert à `beryl info` (inventaire hors-ligne,
  # écrit dans le host.yml par `beryl scan`). `disks` = lignes lisibles
  # (ex. "2 x 960 GB SSD"). `raid` = contrôleur RAID matériel, nil si aucun.
  record HardwareSpec,
    cpu : String,
    cores : Int32,
    threads : Int32,
    ram_gb : Int32,
    disks : Array(String),
    raid : String? = nil
end
