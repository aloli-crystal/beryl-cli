require "random/secure"
require "file_utils"

module Beryl
  # Gestion des clés de chiffrement ZFS (datasets data) côté opérateur.
  #
  # Modèle « SSH unlock manuel » :
  #
  #   - La clé (32 bytes / 256 bits) est générée *côté opérateur* au
  #     moment du bootstrap. Jamais sur le serveur.
  #   - Stockée dans `~/.config/beryl/<société>/<domaine>/keys/<host>.key`,
  #     chmod 0400 (lecture par owner uniquement). Dossier parent
  #     chmod 0700.
  #   - Format sur disque : 64 caractères hexadécimaux + newline.
  #     Lisible avec `cat`, copiable visuellement, audit possible.
  #   - Format ZFS correspondant : `keyformat=hex -O keylocation=prompt`.
  #     ZFS attend exactement 64 chars hex sur stdin (le `\n` final
  #     n'est PAS consommé).
  #   - Copiée aussi dans le coffre chiffré de la société (section
  #     `[tang]`) et sous séquestre papier (`beryl keys paper`) : voir
  #     `Beryl::ZfsKeys`.
  #
  # Voir `zpool-encryption-architecture.adoc` pour l'architecture
  # complète (pourquoi `keyformat=hex`, pourquoi pas `raw`, pourquoi
  # SSH unlock plutôt que keyfile sur le serveur, etc.).
  module Encryption
    # Taille en bytes de la clé symétrique. ZFS native encryption
    # accepte AES-256-{GCM,CCM} dont la clé fait 256 bits.
    KEY_SIZE_BYTES = 32

    # Permissions du fichier de clé. 0400 = lecture seule par owner,
    # rien pour group ni other. Toute clé qui n'aurait pas ce mode
    # exact est rejetée par `read` (sécurité par défaut).
    KEY_FILE_MODE = 0o400

    # Permissions du dossier parent (`~/.config/beryl/<société>/<domaine>/`).
    # 0700 : seul owner peut entrer. Si le dossier existe déjà avec
    # un autre mode, on ne le modifie pas (pas notre rôle d'écraser
    # les permissions d'un dossier existant), mais on log un warning.
    DIR_MODE = 0o700

    # Erreur générique pour les opérations de chiffrement.
    class Error < Exception
    end

    # Levée si on tente d'écrire une clé qui existe déjà — protection
    # anti-écrasement. Une clé écrasée = données du pool définitivement
    # perdues (le pool ne se déchiffrera plus). L'opérateur doit
    # explicitement supprimer ou renommer l'ancienne clé.
    class KeyAlreadyExists < Error
    end

    # Levée si la clé sur disque est mal formée (taille, encodage, mode
    # de fichier) — refus explicite plutôt que produire un comportement
    # subtil non détectable.
    class InvalidKey < Error
    end

    # Levée si une clé est restée hors du dossier `keys/` de son domaine
    # (ancien emplacement `<domaine>/<host>.key`).
    class MisplacedKey < Error
    end

    # Sous-dossier du domaine qui range les fichiers de clé.
    KEYS_DIR = "keys"

    # Génère une clé ZFS aléatoire en 64 chars hex. Source d'entropie :
    # `Random::Secure` (puise dans `/dev/urandom` sur les Unix). Pas
    # de seed reproductible — chaque appel donne une clé différente.
    def self.generate_hex : String
      Random::Secure.random_bytes(KEY_SIZE_BYTES).hexstring
    end

    # Chemin canonique du fichier de clé pour un host donné.
    #
    #   ~/.config/beryl/<société>/<domaine>/keys/<host>.key
    #
    # Le `<host>` est le short_name (ex: `quantas`), pas le FQDN. Toutes
    # les clés d'un domaine sont rangées ensemble dans son dossier `keys/`,
    # jamais éparpillées parmi les YAML host.
    def self.key_path(config_root : String, account : String, domain : String, host_short : String) : String
      File.join(config_root, account, domain, KEYS_DIR, "#{host_short}.key")
    end

    # Ancien emplacement (`<domaine>/<host>.key`, sans `keys/`). Plus
    # jamais lu ni écrit : seulement sondé, pour refuser d'agir tant
    # qu'une clé y traîne (cf. `misplaced!`).
    def self.legacy_key_path(config_root : String, account : String, domain : String, host_short : String) : String
      File.join(config_root, account, domain, "#{host_short}.key")
    end

    # Lève `MisplacedKey` si une clé est restée à l'ancien emplacement.
    # Sans ce refus, le serveur passerait pour « sans clé » et bootstrap
    # ou zpool-create en généreraient une NOUVELLE à côté de la bonne.
    # Jamais de déplacement automatique : l'opérateur range la clé.
    def self.misplaced!(config_root : String, account : String, domain : String, host_short : String) : Nil
      legacy = legacy_key_path(config_root, account, domain, host_short)
      return unless File.exists?(legacy)
      target = key_path(config_root, account, domain, host_short)
      raise MisplacedKey.new(
        "clé ZFS hors du dossier keys/ du domaine : #{legacy}. " \
        "Rangez-la (#{File.exists?(target) ? "#{target} existe déjà : comparez les deux avant d'en supprimer une" : "mkdir -m 700 -p #{File.dirname(target)} && mv #{legacy} #{target}"}) puis relancez."
      )
    end

    # Vrai si une clé existe déjà à cet emplacement (permet d'éviter
    # un `Errno::ENOENT` au moment d'`Open` quand on veut juste savoir).
    def self.exists?(path : String) : Bool
      File.exists?(path)
    end

    # Génère et écrit une nouvelle clé. Refuse si le fichier existe
    # déjà — une clé écrasée = pool définitivement illisible. Si
    # vraiment besoin de regénérer, l'opérateur supprime le `.key`
    # à la main puis relance (mais alors les datasets chiffrés
    # actuellement avec l'ancienne clé deviennent inaccessibles).
    #
    # Crée le dossier parent en 0700 si absent. Pose le fichier en
    # 0400. Retourne la clé hex générée.
    def self.write_new(path : String) : String
      if File.exists?(path)
        raise KeyAlreadyExists.new(
          "une clé existe déjà à #{path}. " \
          "Refus d'écraser : les datasets chiffrés avec l'ancienne clé deviendraient illisibles. " \
          "Si vous voulez vraiment regénérer (host neuf, pas encore en prod), " \
          "supprimez le fichier manuellement et relancez."
        )
      end
      dir = File.dirname(path)
      FileUtils.mkdir_p(dir, mode: DIR_MODE) unless Dir.exists?(dir)
      hex = generate_hex
      File.open(path, "w", perm: KEY_FILE_MODE) do |f|
        f.print(hex)
        f.print('\n')
      end
      # Force le mode même si le fichier existait via un umask
      # surprenant — File.open avec perm peut être altéré.
      File.chmod(path, KEY_FILE_MODE)
      hex
    end

    # Lit une clé depuis le disque. Vérifications :
    #
    #   - Le fichier existe.
    #   - Mode = 0400 strict. Si autre, erreur explicite (la clé est
    #     potentiellement compromise par un autre processus, on ne
    #     la touche plus).
    #   - 64 chars hex après strip du newline final.
    #
    # Retourne la chaîne hex (sans newline). C'est le format attendu
    # par `zfs load-key` quand `keyformat=hex`.
    def self.read(path : String) : String
      raise InvalidKey.new("clé absente : #{path}") unless File.exists?(path)
      stat = File.info(path)
      mode = stat.permissions.value & 0o777
      if mode != KEY_FILE_MODE
        raise InvalidKey.new(
          "clé #{path} : permissions 0#{mode.to_s(8)} (attendu : 0400). " \
          "La clé peut avoir été lue par un autre processus. " \
          "Régénérez si possible, ou corrigez avec `chmod 0400 #{path}` après audit."
        )
      end
      parse_hex(File.read(path), "clé #{path}")
    end

    # Valide une clé hex, quelle que soit sa source (fichier, coffre,
    # `--key-file`, entrée standard) : 64 caractères hexadécimaux une fois
    # les blancs retirés — une clé recopiée du papier peut être tapée par
    # groupes de 4, en majuscules. Retourne la clé en minuscules, sans
    # blanc (mêmes octets pour ZFS). `label` nomme la source dans l'erreur.
    def self.parse_hex(raw : String, label : String) : String
      content = raw.gsub(/\s+/, "").downcase
      unless content.size == KEY_SIZE_BYTES * 2
        raise InvalidKey.new(
          "#{label} : taille #{content.size} (attendu : #{KEY_SIZE_BYTES * 2} chars hex)"
        )
      end
      unless content.each_char.all? { |c| c.in?('a'..'f') || c.ascii_number? }
        raise InvalidKey.new("#{label} : caractères non hexadécimaux")
      end
      content
    end
  end
end
