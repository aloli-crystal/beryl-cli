require "yaml"
require "./shell"
require "./systems"
require "../dns_zone"

module Beryl::Apply
  # Issue de l'exécution d'un step (une invocation de primitive).
  #
  # * `skipped`  : l'état était déjà conforme, rien fait.
  # * `applied`  : une modification a été appliquée (ou le serait hors
  #   dry-run).
  # * `failed`   : l'exécution a échoué (réservé ; en pratique les
  #   primitives lèvent une exception, capturée par l'`Executor`).
  enum Outcome
    Skipped
    Applied
    Failed
  end

  # Contexte d'exécution transmis aux primitives, porteur d'infos
  # dérivées du host qui ne tiennent pas dans les params d'un step.
  #
  # * `protected_keys` : clés publiques SSH que beryl utilise pour se
  #   connecter (dérivées de `host.identity_file`). La primitive
  #   `user-update-keys` refuse de les retirer — garde-fou pour ne pas
  #   se couper la branche sur laquelle on est assis en plein apply.
  # * `vars` : variables built-in fournies par beryl (société/`company`,
  #   `fqdn`, `hostname`, `domain`, et `vrack_ip` si l'hôte est dans un
  #   vRack), interpolables `{{ … }}` dans toutes les recettes — ex.
  #   `VersionAddendum: "{{ company }}"`, `listen {{ vrack_ip }}:80`.
  #
  # * `dns` : pose d'un rrset DNS chez le fournisseur de la zone (primitive
  #   `dns-record`), fourni par `beryl sync` : (nom complet, type, valeurs,
  #   mode — ensemble exact, ajout ou retrait —, dry_run) → {changé ?,
  #   message}. Absent hors `beryl sync`.
  #
  # * `os` : système de l'hôte, détecté par `beryl sync` (`uname -s`) :
  #   `FREEBSD` (cas général) ou `LINUX` (systemd), cf. `Primitive#systems`.
  alias DnsHook = Proc(String, String, Array(String), Beryl::DnsZone::Mode, Bool, {Bool, String})

  # Commandes de lecture de fichiers, BSD ou GNU selon le système cible :
  # `stat` et l'empreinte SHA-256 n'ont pas la même syntaxe.
  module Posix
    # Permissions en octal (`644`).
    def self.mode(path : String, os : String) : String
      os == LINUX ? "stat -c %a #{Process.quote(path)}" : "stat -f %Lp #{Process.quote(path)}"
    end

    # Propriétaire, `user:groupe` ou `user` seul.
    def self.owner(path : String, os : String, with_group : Bool = true) : String
      fmt = os == LINUX ? (with_group ? "%U:%G" : "%U") : (with_group ? "%Su:%Sg" : "%Su")
      os == LINUX ? "stat -c #{fmt} #{Process.quote(path)}" : "stat -f #{fmt} #{Process.quote(path)}"
    end

    # Permissions et propriétaire sur une ligne : `644 user:groupe`.
    def self.mode_owner(path : String, os : String) : String
      os == LINUX ? "stat -c '%a %U:%G' #{Process.quote(path)}" : "stat -f '%Lp %Su:%Sg' #{Process.quote(path)}"
    end

    # Empreinte SHA-256 en hexadécimal, vide si le fichier est absent.
    def self.sha256(path : String, os : String) : String
      if os == LINUX
        "sha256sum #{Process.quote(path)} 2>/dev/null | cut -d' ' -f1"
      else
        "sha256 -q #{Process.quote(path)} 2>/dev/null"
      end
    end

    # État d'un chemin lu en UN seul appel distant (chaque appel coûte un
    # aller-retour réseau) : deux lignes, la première selon `first`
    # (empreinte SHA-256, ou nature `dir`/`other`/`absent`), la seconde
    # `mode user:groupe` (vide si absent). Cf. `PathState.parse`.
    def self.file_state(path : String, os : String) : String
      %(h=$(#{sha256(path, os)}); s=$(#{mode_owner(path, os)} 2>/dev/null); printf '%s\\n%s\\n' "$h" "$s")
    end

    def self.dir_state(path : String, os : String) : String
      q = Process.quote(path)
      %(if [ -d #{q} ]; then k=dir; elif [ -e #{q} ]; then k=other; else k=absent; fi; ) +
        %(s=$(#{mode_owner(path, os)} 2>/dev/null); printf '%s\\n%s\\n' "$k" "$s")
    end
  end

  # Sortie de `Posix.file_state` / `Posix.dir_state` : première ligne
  # (`head`), mode octal normalisé (`644`) et propriétaire `user:groupe`.
  record PathState, head : String, mode : String?, owner : String? do
    def self.parse(stdout : String) : PathState
      lines = stdout.lines
      mode, _, owner = (lines[1]? || "").strip.partition(' ')
      new((lines[0]? || "").strip, mode.to_i?(8).try(&.to_s(8)), owner.empty? ? nil : owner)
    end

    # Le propriétaire diffère-t-il de `wanted` (`user` ou `user:groupe`) ?
    # `user` seul ne compare que le propriétaire : sinon `postgres` ≠
    # `postgres:postgres` et un chown à chaque passage.
    def owner_differs?(wanted : String) : Bool
      current = owner
      return true unless current
      wanted.includes?(':') ? current != wanted : current.partition(':')[0] != wanted
    end

    def mode_differs?(wanted : String) : Bool
      wanted.to_i?(8).try(&.to_s(8)) != mode
    end
  end

  record Context,
    protected_keys : Array(String) = [] of String,
    vars : Hash(String, String) = {} of String => String,
    dns : DnsHook? = nil,
    os : String = FREEBSD,
    # `user-update-keys` : réécrire aussi la copie en clair
    # /etc/ssh/authorized_keys/<user> (/home chiffré). false quand la
    # connexion n'est pas root (rotate-key, connecté en tant que le compte) :
    # la copie est alors refaite ensuite, par sudo.
    mirror : Bool = true,
    # Lectures coûteuses mémorisées le temps d'un sync (ex. `sshd -T`), vidées
    # par l'exécuteur dès qu'une étape a agi sur le serveur.
    cache : Hash(String, String) = {} of String => String,
    # Dry-run : contenu des fichiers qu'une étape précédente AURAIT écrits
    # (`file-write`), par chemin. Une étape suivante qui lit le fichier
    # (`line-in-file`) le prend ici au lieu de le croire absent du serveur.
    dry_files : Hash(String, String) = {} of String => String,
    # authorized_keys rassemblés le temps d'un passage, installés en fin de
    # passage (cf. `AuthorizedKeysStage`) ; posé par l'exécuteur. nil (hors
    # exécuteur, ex. `rotate-key`) : les primitives écrivent tout de suite.
    staging : AuthorizedKeysStage? = nil

  # Variable du coffre PROPRE À UN SERVEUR : `<HÔTE>__<NOM>` (nom court en
  # majuscules, tout caractère hors [A-Z0-9] → `_`). Serveur en tête : dans
  # le coffre trié, tous les secrets d'un serveur se suivent. Ex. sur web1 :
  # `WEB1__APP_AGENT_TOKEN`.
  def self.host_secret_name(name : String, hostname : String) : String
    "#{host_secret_prefix(hostname)}__#{name}"
  end

  # Ancienne forme `<NOM>__<HÔTE>` (jusqu'à 0.6.140), encore lue en repli
  # le temps de renommer les secrets existants du coffre.
  def self.legacy_host_secret_name(name : String, hostname : String) : String
    "#{name}__#{host_secret_prefix(hostname)}"
  end

  private def self.host_secret_prefix(hostname : String) : String
    hostname.upcase.gsub(/[^A-Z0-9]/, "_")
  end

  # Valeur d'un secret du coffre (injecté dans ENV) pour ce serveur : la
  # variante propre au serveur d'abord (`<HÔTE>__<NOM>`, puis l'ancienne
  # forme `<NOM>__<HÔTE>`), puis, sauf `per_host`, la variable commune à la
  # société. nil si absente ou vide. Un secret qui doit être distinct par
  # serveur (jeton, clé) demande `per_host: true` : la valeur commune est
  # alors refusée, plutôt que de réutiliser celle d'un autre.
  # Une variante du serveur DÉCLARÉE VIDE (`SERVEUR__NOM = ''`) écarte la
  # valeur commune : « pas de valeur pour ce serveur » (ex. relais de mail
  # sans mot de passe sur un serveur, avec sur les autres).
  def self.secret(name : String, context : Context, per_host : Bool = false) : String?
    if (host = context.vars["hostname"]?) && !host.empty?
      {host_secret_name(name, host), legacy_host_secret_name(name, host)}.each do |key|
        if v = ENV[key]?
          return v.empty? ? nil : v
        end
      end
    end
    return if per_host
    v = ENV[name]?
    v && !v.empty? ? v : nil
  end

  # Résultat d'un step : son `outcome` et un message lisible pour le
  # rapport (« nginx déjà installé », « +2 packages : zsh, tmux »).
  record StepResult, outcome : Outcome, message : String do
    def self.skipped(message : String) : StepResult
      new(Outcome::Skipped, message)
    end

    def self.applied(message : String) : StepResult
      new(Outcome::Applied, message)
    end

    def self.failed(message : String) : StepResult
      new(Outcome::Failed, message)
    end
  end

  # Tâche élémentaire idempotente exécutée sur l'hôte distant. Chaque
  # primitive lit l'état réel via `shell` avant d'agir et retourne un
  # `StepResult`. En `dry_run`, elle calcule le delta mais n'applique
  # rien (`Outcome::Applied` annonce alors ce qui *serait* fait).
  abstract class Primitive
    # Nom kebab-case utilisé comme clé de step dans les recettes
    # (« pkg-install », « service-enable », …).
    abstract def name : String

    # `params` est le hash brut du step YAML (ex: `{"packages" => [...]}`),
    # déjà interpolé par l'`Executor`. `context` porte les infos
    # dérivées du host (cf. `Context`).
    abstract def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult

    # Systèmes sur lesquels la primitive sait agir. FreeBSD seul par défaut :
    # une primitive portable (ou portée) le déclare en redéfinissant cette
    # méthode. L'`Executor` refuse une primitive hors de sa liste.
    def systems : Array(String)
      [FREEBSD]
    end

    # Registre global nom → instance de primitive. Peuplé par chaque
    # fichier de primitive via `Primitive.register`.
    @@registry = {} of String => Primitive

    def self.register(primitive : Primitive) : Nil
      @@registry[primitive.name] = primitive
    end

    def self.[]?(name : String) : Primitive?
      @@registry[name]?
    end

    def self.registry : Hash(String, Primitive)
      @@registry
    end

    # Helpers de lecture typée des params, tolérants au YAML (`as_a?`,
    # `as_s?`) — factorisés ici pour toutes les primitives.

    # Liste de strings depuis `params[key]` (vide si absent ou mal typé).
    protected def string_array(params : Hash(String, YAML::Any), key : String) : Array(String)
      val = params[key]?
      return [] of String unless val
      if arr = val.as_a?
        arr.compact_map(&.as_s?)
      elsif (s = val.as_s?) && !s.empty?
        # Tolère un scalaire string seul → liste à un élément. On NE splitte
        # PAS sur les espaces : certains appelants (`keys` SSH) contiennent des
        # espaces légitimes. Permet `pkg-add: { packages: htop }` (+ fan-out
        # pour une liste).
        [s]
      else
        [] of String
      end
    end

    # Scalaire string depuis `params[key]` (nil si absent ou mal typé).
    # Tolère aussi un scalaire entier/booléen (rendu en string), pour
    # accepter `value: 22` ou `value: yes` sans guillemets côté YAML.
    protected def string(params : Hash(String, YAML::Any), key : String) : String?
      val = params[key]?
      return unless val
      if s = val.as_s?
        s
      elsif (i = val.as_i64?)
        i.to_s
      elsif !val.as_bool?.nil?
        val.as_bool.to_s
      end
    end

    # Commande `service <svc> <action>` qui ne retient PAS la session SSH : un
    # script rc.d qui lance son démon sans fermer ses descripteurs (daemon(8)
    # sans -f) lui transmet stdin/stdout de la session, et l'apply attend
    # alors indéfiniment la fin d'un démon qui ne finit jamais (cas réel
    # le 6 oct. 2026). Les descripteurs du démon pointent ici vers un
    # fichier temporaire, relu ensuite : la sortie et le code de retour de
    # `service` sont conservés. `timeout` (secondes) borne une action qui ne
    # rend pas la main : `timeout(1)` du système de base sort alors en 124.
    # `--foreground` : sans lui, timeout(1) de FreeBSD se fait « reaper » —
    # le démon lancé par le rc.d reste son descendant, timeout attend sa
    # fin (jamais) puis le TUE au bout du délai (loulou, 27 oct. 2026 :
    # partiduo, partiduo_admin arrêtés par la relance censée les
    # redémarrer). `-k 10` : KILL si le rc.d ignore le TERM.
    KILL_AFTER = 10

    def self.service_command(svc : String, action : String, timeout : Int32? = nil) : String
      limit = timeout ? "timeout --foreground -k #{KILL_AFTER} #{timeout} " : ""
      "out=$(mktemp \"${TMPDIR:-/tmp}/beryl-service.XXXXXX\") && " \
      "{ #{limit}service #{Process.quote(svc)} #{action} </dev/null >\"$out\" 2>&1; rc=$?; " \
      "cat \"$out\"; rm -f \"$out\"; exit $rc; }"
    end

    # Services dont le script rc refuse `restart` sans nom d'instance dès
    # que son fichier d'instances existe (socat :
    # /usr/local/etc/socat-instances.conf, canari loulou du 2 déc. 2026),
    # alors que `stop` puis `start` passent sur toutes les instances.
    # Partagé par `service-restart` et la relance de `beryl upgrade`.
    STOP_THEN_START = {"socat"}

    # Actions `service <svc> …` d'une relance (FreeBSD), dans l'ordre. Pur.
    def self.restart_actions(svc : String) : Array(String)
      STOP_THEN_START.includes?(svc) ? ["stop", "start"] : ["restart"]
    end

    # Codes qui disent que le SHELL n'a pas pu jouer une commande, pas qu'elle
    # répond « non » : décodage impossible (cf. `Apply.sh_line`), commande non
    # exécutable, commande introuvable.
    SHELL_FAILURE_CODES = {Apply::DECODE_FAILED, 126, 127}

    # Messages d'erreur du shell lui-même (sh FreeBSD, et csh quand il lit la
    # ligne — cas réel sur qwerty, 14 oct. 2026). Une sonde ou une garde
    # légitime ne les produit pas en répondant « non ».
    #
    # tcsh traduit les siens selon la locale : messages français repris de
    # `contrib/tcsh/nls/french/set1` de FreeBSD (CI FreeBSD, 3 déc. 2026 :
    # « ''' sans correspondance. », « Nom de variable incorrect. »).
    SHELL_ERROR_RE = /Unmatched ['"`]|Illegal variable name|Command not found|Syntax error|Bad substitution|Missing name for redirect|Undefined variable|parameter (null or )?not set|['"`] sans correspondance|Nom de variable incorrect|Commande introuvable|Erreur de syntaxe|Il manque un nom pour rediriger|Variable pas définie/i

    # Vrai si la commande ne s'est pas exécutée correctement (≠ « non ») :
    # l'étape doit alors être FAILED, jamais un « would apply » muet.
    def self.broken_probe?(exit_code : Int32, stderr : String) : Bool
      return false if exit_code == 0
      SHELL_FAILURE_CODES.includes?(exit_code) || stderr.matches?(SHELL_ERROR_RE)
    end

    # Sonde en LECTURE de l'état (`test -e`, `pkg info -e`, `sysrc -n`…) : le
    # résultat tel quel, que la commande réponde oui ou non, mais
    # `ProbeFailed` (→ étape FAILED) si le shell n'a pas pu la jouer. Sans ce
    # filtre, une sonde cassée passait pour « pas encore fait » : « would
    # apply » muet en dry-run.
    def self.read_probe(shell : Shell, command : String) : SSH::Result
      res = shell.exec(command, raise_on_error: false)
      if broken_probe?(res.exit_code, res.stderr)
        detail = res.stderr.strip.lines.map(&.strip).reject(&.empty?).last(3).join(" | ")
        raise ProbeFailed.new("sonde `#{command}` cassée (code #{res.exit_code}) : " \
                              "#{detail.empty? ? "aucune sortie" : detail}")
      end
      res
    end

    # Sonde oui/non : vrai si `command` sort en 0, faux si elle répond « non »,
    # `ProbeFailed` si elle n'a pas pu s'exécuter (cf. `read_probe`).
    def self.probe?(shell : Shell, command : String) : Bool
      read_probe(shell, command).success?
    end

    # `pkg install -y` des `packages`, avec `-r <dépôt>` : le dépôt que pkg
    # choisit lui-même pour chacun (plan `pkg install -n`, lignes
    # « \tnom: version [dépôt] »), un appel par dépôt. Sans `-r`, un paquet
    # offert par deux dépôts (gmp, mpfr… republiés par poudriere dans le
    # dépôt maison, copies de FreeBSD-ports) échappe à la règle « ne pas
    # installer ce qui n'est pas installé » du solveur de pkg (posée
    # seulement quand il n'en existe qu'UNE variante, libpkg/pkg_solve.c) :
    # `pkg install smartmontools` installait aussi gmp et mpfr, que rien ne
    # réclame (shingouz, 27 oct. 2026). Un paquet absent du plan : sans `-r`.
    def self.pkg_install(shell : Shell, packages : Array(String)) : Nil
      plan = shell.exec("pkg install -n #{packages.map { |p| Process.quote(p) }.join(" ")}", raise_on_error: false).stdout
      repo_groups(packages, planned_repos(plan)).each do |repo, group|
        from = repo ? "-r #{Process.quote(repo)} " : ""
        shell.exec("pkg install #{from}-y #{group.map { |p| Process.quote(p) }.join(" ")}")
      end
    end

    # Dépôt de chaque paquet d'un plan `pkg install -n` / `pkg upgrade -n`
    # (« \tnom: version [dépôt] » ou « \tnom: a -> b [dépôt] »). Pur.
    def self.planned_repos(plan : String) : Hash(String, String)
      plan.each_line.compact_map { |l| l.match(/^\s+(\S+): .*\[([^\]\s]+)\]\s*$/).try { |m| {m[1], m[2]} } }.to_h
    end

    # Groupes `{dépôt, paquets}` dans l'ordre de `names` ; nil = dépôt
    # inconnu (`pkg` sans `-r`). Pur.
    def self.repo_groups(names : Array(String), repo_of : Hash(String, String)) : Array({String?, Array(String)})
      groups = [] of {String?, Array(String)}
      names.each do |n|
        repo = repo_of[n]?
        if g = groups.find { |(r, _)| r == repo }
          g[1] << n
        else
          groups << {repo, [n]}
        end
      end
      groups
    end

    # Comme `string` mais lève `MissingParam` si absent — pour les
    # paramètres obligatoires (`name`, `path`, `key`, …).
    protected def required_string(params : Hash(String, YAML::Any), key : String) : String
      string(params, key) || raise MissingParam.new(
        "paramètre `#{key}` obligatoire et manquant pour la primitive `#{name}`."
      )
    end

    # Booléen depuis `params[key]` (défaut `default` si absent).
    protected def bool(params : Hash(String, YAML::Any), key : String, default : Bool = false) : Bool
      val = params[key]?
      return default unless val
      b = val.as_bool?
      b.nil? ? default : b
    end

    # Base des erreurs « métier » d'une primitive (param manquant,
    # garde-fou déclenché, …). L'`Executor` les traite comme un step
    # `failed` (stop net) plutôt que comme un crash inattendu.
    class PrimitiveError < Exception
    end

    # Levée quand un paramètre obligatoire d'un step est absent.
    class MissingParam < PrimitiveError
    end

    # Levée quand une sonde de lecture n'a pas pu s'exécuter (cf. `read_probe`).
    class ProbeFailed < PrimitiveError
    end
  end
end
