require "./primitive"
require "./recipe"
require "./template"

module Beryl::Apply
  # Levée AVANT toute exécution quand deux recettes (ou deux jeux d'arguments
  # d'une même recette) écriraient le MÊME fichier : la dernière écraserait
  # silencieusement la première à chaque apply (cf. `Executor.check_paths!`).
  class DuplicatePath < Exception
  end

  # Levée quand deux recettes imposent des valeurs différentes au même
  # argument d'une dépendance commune (forme map de `requires:`).
  class ConflictingRequiredArgs < Exception
  end

  # Levée quand une recette référence une variable `{{ … }}` que l'hôte ne
  # fournit pas : nomme la recette, pour que la CLI dise quoi renseigner.
  #
  # `parameter` : la variable est un paramètre DÉCLARÉ de la recette, que la
  # fiche n'a pas écrit ; `suggested` : sa valeur proposée (`suggested:` de
  # la déclaration), affichée seulement, jamais utilisée.
  class MissingVariable < Exception
    getter recipe : String
    getter variable : String
    getter known : Array(String)
    getter? parameter : Bool
    getter suggested : String?

    def initialize(@recipe : String, @variable : String, @known : Array(String),
                   @parameter : Bool = false, @suggested : String? = nil)
      super("recette `#{@recipe}` : variable `#{@variable}` non définie " \
            "(variables connues : #{@known.empty? ? "aucune" : @known.join(", ")})")
    end
  end

  # Levée quand un step référence une primitive inconnue du registre.
  class UnknownPrimitive < Exception
  end

  # Rapport d'exécution : un enregistrement par step + des compteurs
  # agrégés pour la ligne finale (« N étapes : X skipped, Y applied,
  # Z failed »).
  class Report
    record Entry, recipe : String, step : String, result : StepResult

    getter entries = [] of Entry

    def <<(entry : Entry) : Nil
      @entries << entry
    end

    def total : Int32
      @entries.size
    end

    def skipped : Int32
      @entries.count(&.result.outcome.skipped?)
    end

    def applied : Int32
      @entries.count(&.result.outcome.applied?)
    end

    def failed : Int32
      @entries.count(&.result.outcome.failed?)
    end

    def summary_line : String
      "#{total} étape(s) : #{skipped} skipped, #{applied} applied, #{failed} failed"
    end

    # Durée totale du déroulé et nombre d'appels distants (`exec` +
    # `write_file`) : la mesure de ce que coûte un sync.
    property elapsed : Time::Span = Time::Span.zero
    property calls : Int32 = 0

    def timing_line : String
      "#{Report.seconds(elapsed)}, #{Report.calls(calls)} distant(s)"
    end

    # « 0,42 s » (virgule décimale).
    def self.seconds(span : Time::Span) : String
      "#{("%.2f" % span.total_seconds).tr(".", ",")} s"
    end

    def self.calls(count : Int32) : String
      "#{count} appel#{count > 1 ? "s" : ""}"
    end
  end

  # Décorateur qui compte les appels distants (cf. `Report#calls`).
  class CountingShell < Shell
    getter count = 0

    def initialize(@inner : Shell)
    end

    def exec(command : String, raise_on_error : Bool = true) : SSH::Result
      @count += 1
      @inner.exec(command, raise_on_error)
    end

    def write_file(remote_path : String, content : String, mode : String? = nil) : Nil
      @count += 1
      @inner.write_file(remote_path, content, mode)
    end
  end

  # Déroule des recettes déjà ordonnées (cf. `Resolver`) : pour chaque
  # recette, chaque step est dispatché vers sa primitive. Les valeurs
  # string des params sont interpolées (`{{ var }}`) à partir des
  # `arguments`/`parameters` de la recette.
  #
  # Idempotence : c'est chaque primitive qui lit l'état réel et décide
  # skip/apply. En `dry_run`, rien n'est modifié.
  #
  # Stop net sur erreur (décision de design) : un step qui échoue
  # (`SSH::CommandFailed`) est marqué `failed`, le déroulé s'arrête, le
  # rapport partiel est retourné. L'opérateur corrige et relance —
  # l'idempotence skippe ce qui était déjà OK.
  class Executor
    @shell : CountingShell

    def initialize(shell : Shell, @dry_run : Bool = false, @context : Context = Context.new)
      @shell = CountingShell.new(shell)
    end

    def run(recipes : Array(Recipe), recipe_args : Hash(String, Array(Hash(String, String))) = {} of String => Array(Hash(String, String))) : Report
      report = Report.new
      started = Time.instant
      run_recipes(report, recipes, recipe_args)
      report.elapsed = Time.instant - started
      report.calls = @shell.count
      report
    end

    private def run_recipes(report : Report, recipes : Array(Recipe), recipe_args : Hash(String, Array(Hash(String, String)))) : Report
      recipe_args = self.class.merge_required_args(recipes, recipe_args)
      check_paths!(recipes, recipe_args)
      # Fichiers à plusieurs auteurs (authorized_keys) : rassemblés pendant
      # le passage, installés à la fin seulement s'il va jusqu'au bout.
      @context = @context.copy_with(staging: AuthorizedKeysStage.new) if @context.staging.nil?
      deferred = [] of Deferred
      recipes.each do |recipe|
        # Une recette peut être jouée PLUSIEURS fois — un fan-out sur un
        # argument liste (ex. `oh-my-zsh: { user: [deploy, pne] }` → une
        # fois par user). Sans args explicites : une seule fois, jeu vide.
        combos = recipe_args[recipe.name]? || [{} of String => String]
        combos.each do |combo|
          vars = begin
            build_vars(recipe, combo)
          rescue ex : Template::UnknownVariable
            raise self.class.missing_variable(recipe, ex)
          end
          # Une étape a-t-elle déjà modifié quelque chose dans CETTE recette ?
          # Sert l'option `if_changed: true` (cf. `skip_unchanged?`).
          changed = false
          recipe.steps.each do |step|
            primitive = Primitive[step.name]? || raise UnknownPrimitive.new(
              "primitive `#{step.name}` inconnue (recette `#{recipe.name}`). " \
              "Primitives connues : #{Primitive.registry.keys.sort.join(", ")}."
            )
            params = begin
              interpolate(step.params, vars)
            rescue ex : Template::UnknownVariable
              raise self.class.missing_variable(recipe, ex)
            end
            if self.class.skip_other_system?(params, @context.os)
              record(report, recipe.name, step.name,
                StepResult.skipped("étape pour #{self.class.step_systems(params).join(", ")} seulement (hôte #{@context.os})"))
              next
            end
            if why = self.class.skip_by_secret(params, @context)
              record(report, recipe.name, step.name, StepResult.skipped(why))
              next
            end
            if why = self.class.skip_by_value(params)
              record(report, recipe.name, step.name, StepResult.skipped(why))
              next
            end
            if self.class.skip_unchanged?(params, changed)
              record(report, recipe.name, step.name,
                StepResult.skipped("rien n'a changé dans la recette — #{step.name} inutile (if_changed)"))
              next
            end
            clean = params.reject(IF_CHANGED, DEFERRED, SYSTEMS, IF_SECRET, UNLESS_SECRET, IF_EQ, UNLESS_EQ)
            if params[DEFERRED]?.try(&.as_bool?) == true
              # Reporté en fin d'apply, une seule fois par (primitive, params).
              unless deferred.any? { |d| d.step == step.name && d.params == clean }
                deferred << Deferred.new(recipe.name, step.name, primitive, clean)
              end
              log("#{recipe.name} › #{step.name} : reporté en fin d'apply (deferred)")
              next
            end
            result, cost = timed_step(primitive, clean)
            changed ||= result.outcome.applied?
            record(report, recipe.name, step.name, result, cost)
            if result.outcome.failed?
              abandon_staged
              run_deferred(report, deferred)
              return report
            end
          end
        end
      end
      return report unless finalize_staged(report)
      run_deferred(report, deferred)
      report
    end

    # Fin de passage : chaque authorized_keys rassemblé est comparé au
    # fichier réel et installé d'un coup s'il diffère. Faux si l'un échoue
    # (rapport `failed`, étapes reportées non jouées).
    private def finalize_staged(report : Report) : Bool
      return true unless stage = @context.staging
      ok = true
      stage.entries.each_value do |entry|
        started = Time.instant
        before = @shell.count
        result = begin
          AuthorizedKeys.finalize_entry(@shell, entry, @dry_run, @context)
        rescue ex : SSH::CommandFailed
          StepResult.failed(ex.message || "commande distante échouée")
        end
        record(report, FINALIZE, "authorized_keys", result,
          "[#{Report.seconds(Time.instant - started)}, #{Report.calls(@shell.count - before)}]")
        ok = false if result.outcome.failed?
      end
      stage.entries.clear
      ok
    end

    # Passage interrompu : rien de ce qui était rassemblé n'est installé.
    private def abandon_staged : Nil
      return unless (stage = @context.staging) && !stage.empty?
      log("#{FINALIZE} : passage interrompu — authorized_keys de #{stage.entries.keys.join(", ")} laissé(s) tel(s) quel(s), rien installé")
      stage.entries.clear
    end

    # Nom de la phase de fin de passage dans le journal et le rapport.
    FINALIZE = "fin de passage"

    # Option d'étape `deferred: true` (valable pour TOUTE primitive) : l'étape
    # n'est pas jouée sur place mais UNE SEULE FOIS en fin d'apply, même si
    # plusieurs recettes la demandent (dédoublonnage sur primitive + params).
    # Sert au rechargement de monit : chaque recette qui dépose une sonde le
    # demandait, et chaque rechargement envoie une alerte « Monit instance
    # changed » (deux courriels identiques sur le builder, 6 oct. 2026).
    # Combinable avec `if_changed: true` (reporté seulement si la recette a
    # changé quelque chose). Jouée aussi après un échec, pour qu'une sonde déjà
    # posée soit chargée (sinon `if_changed` la sauterait au prochain apply).
    # ⚠️ Pas pour nginx : une recette suivante peut avoir besoin de la conf
    # rechargée tout de suite (défi ACME en webroot).
    DEFERRED = "deferred"

    private record Deferred, recipe : String, step : String, primitive : Primitive, params : Hash(String, YAML::Any)

    private def run_deferred(report : Report, deferred : Array(Deferred)) : Nil
      deferred.each do |d|
        result, cost = timed_step(d.primitive, d.params)
        record(report, d.recipe, d.step, result, cost)
      end
      deferred.clear
    end

    # `apply_step` chronométré : rend aussi « [0,42 s, 3 appels] » pour le
    # journal. Une étape qui a agi vide `context.cache` : ce qui y était lu
    # (`sshd -T`…) peut avoir changé.
    private def timed_step(primitive : Primitive, params : Hash(String, YAML::Any)) : Tuple(StepResult, String)
      started = Time.instant
      before = @shell.count
      result = apply_step(primitive, params)
      @context.cache.clear if result.outcome.applied?
      {result, "[#{Report.seconds(Time.instant - started)}, #{Report.calls(@shell.count - before)}]"}
    end

    private def apply_step(primitive : Primitive, params : Hash(String, YAML::Any)) : StepResult
      unless primitive.systems.includes?(@context.os)
        return StepResult.failed("primitive `#{primitive.name}` non prise en charge sur #{@context.os} " \
                                 "(#{primitive.systems.join(", ")} seulement)")
      end
      primitive.apply(@shell, params, @dry_run, @context)
    rescue ex : SSH::CommandFailed
      StepResult.failed(ex.message || "commande distante échouée")
    rescue ex : Primitive::PrimitiveError
      StepResult.failed(ex.message || "erreur de primitive")
    end

    private def record(report : Report, recipe : String, step : String, result : StepResult, cost : String? = nil) : Nil
      report << Report::Entry.new(recipe: recipe, step: step, result: result)
      log("#{recipe} › #{step} : #{describe(result)}#{cost ? " #{cost}" : ""}")
    end

    # Option d'étape `if_changed: true` (valable pour TOUTE primitive) :
    # l'étape n'est jouée que si une étape PRÉCÉDENTE de la même recette a
    # modifié quelque chose — l'équivalent des « handlers » d'Ansible. Sert
    # surtout aux rechargements (`service-reload`) : recharger nginx ou monit
    # à chaque apply sans changement est inutile (et, pour monit, chaque
    # rechargement envoie une alerte « instance changed »).
    #
    #     - file-write: { path: /usr/local/etc/nginx/nginx.conf, content: … }
    #     - service-reload: { name: nginx, if_changed: true }
    IF_CHANGED = "if_changed"

    def self.skip_unchanged?(params : Hash(String, YAML::Any), changed : Bool) : Bool
      params[IF_CHANGED]?.try(&.as_bool?) == true && !changed
    end

    # Option d'étape `systems:` (valable pour TOUTE primitive) : l'étape n'est
    # jouée que sur les systèmes listés (`freebsd`, `linux`, ou une liste).
    # Sert aux recettes portables dont UNE étape diffère d'un système à
    # l'autre (chemin du shell, nom du paquet) ; les autres restent communes.
    #
    #     - user-shell: { user: deploy, shell: /usr/local/bin/zsh, systems: freebsd }
    #     - user-shell: { user: deploy, shell: /usr/bin/zsh, systems: linux }
    SYSTEMS = "systems"

    def self.step_systems(params : Hash(String, YAML::Any)) : Array(String)
      raw = params[SYSTEMS]?
      return [] of String unless raw
      raw.as_a?.try(&.compact_map(&.as_s?)) || [raw.as_s? || ""]
    end

    def self.skip_other_system?(params : Hash(String, YAML::Any), os : String) : Bool
      wanted = step_systems(params)
      !wanted.empty? && !wanted.includes?(os)
    end

    # Options d'étape `if_eq` / `unless_eq` (valables pour TOUTE primitive) :
    # une valeur (interpolée) puis les valeurs admises. `if_eq` : l'étape
    # n'est jouée que si la valeur est l'une d'elles ; `unless_eq` : que si
    # elle n'en est aucune. Sert aux recettes à `state: present|absent` (une
    # branche d'étapes par état) et à leur garde contre une valeur inconnue :
    #
    #     - file-write: { path: …, content: …, if_eq: ["{{ state }}", present] }
    #     - file-absent: { path: …, if_eq: ["{{ state }}", absent] }
    #     - command: { run: "echo state inconnu >&2; exit 1", unless: "false",
    #                  unless_eq: ["{{ state }}", present, absent] }
    IF_EQ     = "if_eq"
    UNLESS_EQ = "unless_eq"

    # Raison du saut d'une étape par `if_eq` / `unless_eq`, nil si elle est
    # jouée. Pur.
    def self.skip_by_value(params : Hash(String, YAML::Any)) : String?
      if (list = eq_list(params, IF_EQ)) && !list[1..].includes?(list[0])
        return "#{IF_EQ} : « #{list[0]} » n'est pas #{list[1..].join(" ni ")}"
      end
      if (list = eq_list(params, UNLESS_EQ)) && list[1..].includes?(list[0])
        return "#{UNLESS_EQ} : « #{list[0]} » est l'une des valeurs #{list[1..].join(", ")}"
      end
      nil
    end

    # Liste `[valeur, admise…]` d'une option ; au moins deux éléments.
    private def self.eq_list(params : Hash(String, YAML::Any), key : String) : Array(String)?
      return nil unless raw = params[key]?
      list = raw.as_a?.try(&.map { |v| v.as_s? || v.raw.to_s })
      raise Recipe::InvalidRecipe.new("option d'étape `#{key}` : liste [valeur, admise…] attendue (reçu : #{raw.to_json})") unless list && list.size >= 2
      list
    end

    # Options d'étape `if_secret: VAR` / `unless_secret: VAR` (valables pour
    # TOUTE primitive) : l'étape n'est jouée que si la variable du coffre
    # existe / n'existe pas pour ce serveur (variante `VAR__HÔTE` d'abord,
    # cf. `Apply.secret`). Sert aux variantes d'un même fichier selon ce que
    # le coffre contient : relais de mail avec ou sans authentification.
    #
    #     - secret-file: { path: …, env: { … }, if_secret: SMTP_RELAY_PASSWORD }
    #     - file-write: { path: …, content: …, unless_secret: SMTP_RELAY_PASSWORD }
    IF_SECRET     = "if_secret"
    UNLESS_SECRET = "unless_secret"

    # Raison du saut, ou nil si l'étape doit être jouée.
    def self.skip_by_secret(params : Hash(String, YAML::Any), context : Context) : String?
      if (name = params[IF_SECRET]?.try(&.as_s?)) && Apply.secret(name, context).nil?
        return "variable #{name} absente du coffre (if_secret)"
      end
      if (name = params[UNLESS_SECRET]?.try(&.as_s?)) && Apply.secret(name, context)
        return "variable #{name} présente dans le coffre (unless_secret)"
      end
      nil
    end

    # Arguments imposés par les `requires:` en forme map (ex. monappli-base →
    # `nginx-lite: { http_extra: "include monappli/*.conf;" }`) : servent de BASE à chaque jeu
    # d'arguments de la dépendance ; ceux de l'hôte restent prioritaires.
    # Deux recettes qui imposent des valeurs différentes au même argument →
    # `ConflictingRequiredArgs` (aucune ne peut gagner silencieusement).
    def self.merge_required_args(recipes : Array(Recipe), recipe_args : Hash(String, Array(Hash(String, String)))) : Hash(String, Array(Hash(String, String)))
      imposed = {} of String => Hash(String, String)
      origin = {} of String => String
      recipes.each do |requirer|
        requirer.requires_args.each do |dep, args|
          base = imposed[dep] ||= {} of String => String
          args.each do |k, v|
            if (prev = base[k]?) && prev != v
              raise ConflictingRequiredArgs.new(
                "`#{dep}` : l'argument `#{k}` est imposé à « #{prev} » par `#{origin["#{dep}.#{k}"]}` " \
                "et à « #{v} » par `#{requirer.name}` — recettes incompatibles sur ce serveur."
              )
            end
            base[k] = v
            origin["#{dep}.#{k}"] = requirer.name
          end
        end
      end
      merged = recipe_args.dup
      imposed.each do |dep, base|
        combos = recipe_args[dep]? || [{} of String => String]
        merged[dep] = combos.map { |c| base.merge(c) }
      end
      merged
    end

    # Primitives qui POSSÈDENT le fichier qu'elles écrivent (contenu complet).
    # `line-in-file` n'en fait pas partie : plusieurs recettes peuvent
    # légitimement ajouter chacune leur ligne au même fichier.
    OWNING_PRIMITIVES = %w[file-write secret-file]

    # Garde « une recette par fichier » : avant toute exécution, interpole le
    # `path` de chaque écriture complète et refuse que deux recettes (ou deux
    # jeux d'arguments d'une même recette) visent le même fichier — sinon la
    # dernière écraserait l'autre à chaque apply, sans erreur. Un chemin
    # non interpolable ici (variable inconnue) est laissé au déroulé normal,
    # qui signalera l'erreur à son étape.
    private def check_paths!(recipes : Array(Recipe), recipe_args : Hash(String, Array(Hash(String, String)))) : Nil
      owners = {} of String => String
      recipes.each do |recipe|
        combos = recipe_args[recipe.name]? || [{} of String => String]
        combos.each_with_index do |combo, i|
          label = combos.size > 1 ? "#{recipe.name} (jeu d'arguments #{i + 1})" : recipe.name
          vars = build_vars(recipe, combo) rescue next
          recipe.steps.each do |step|
            next unless OWNING_PRIMITIVES.includes?(step.name)
            raw = step.params["path"]?.try(&.as_s?) || next
            path = (Template.has_placeholder?(raw) ? Template.render(raw, vars) : raw) rescue next
            if (other = owners[path]?) && other != label
              raise DuplicatePath.new(
                "#{path} serait écrit par `#{other}` ET par `#{label}` : la seconde écraserait " \
                "la première à chaque apply. Une seule recette par fichier (nginx : un fichier " \
                "par site dans conf.d/, cf. nginx-lite)."
              )
            end
            owners[path] = label
          end
        end
      end
    end

    # Construit la table des variables scalaires interpolables : valeurs du
    # coffre (`from_env`), écrasées par les `arguments` concrets, eux-mêmes
    # écrasés par une variable du terminal (`override_env`). AUCUN défaut
    # (refusé au chargement de la recette, cf. `Recipe.refuse_defaults`) : un
    # paramètre sans valeur arrête la recette sur la variable manquante.
    # Seuls les scalaires string sont retenus (Phase 1).
    # Variable manquante d'une recette : paramètre déclaré non écrit (avec sa
    # valeur proposée, `suggested:`), ou variable inconnue.
    def self.missing_variable(recipe : Recipe, ex : Template::UnknownVariable) : MissingVariable
      decl = recipe.parameters[ex.name]?
      suggested = decl.try(&.as_h?).try(&.[YAML::Any.new("suggested")]?).try do |v|
        v.raw.nil? ? nil : (v.as_s? || v.raw.to_s)
      end
      MissingVariable.new(recipe.name, ex.name, ex.known, parameter: !decl.nil?, suggested: suggested)
    end

    private def build_vars(recipe : Recipe, extra : Hash(String, String) = {} of String => String) : Hash(String, String)
      vars = {} of String => String
      # Variables built-in de beryl (société, fqdn…) d'abord : disponibles
      # partout, surchargeables par les parameters/arguments de la recette.
      @context.vars.each { |k, v| vars[k] = v }
      recipe.parameters.each do |key, decl|
        next unless dh = decl.as_h?
        # `from_env: VAR` → valeur depuis le COFFRE (ENV injecté par
        # `apply_all_credentials_to_env!`) si présente et non vide, surchargée
        # par un argument explicite (forme map ou positionnelle). Permet
        # `- smtp-relay` nu avec l'adresse dans le coffre, et
        # `- smtp-relay: autre@x.fr` pour la surcharger.
        if (env_name = dh[YAML::Any.new("from_env")]?.try(&.as_s?)) && (v = Apply.secret(env_name, @context))
          vars[key] = v
        end
      end
      recipe.arguments.each do |key, value|
        if s = value.as_s?
          vars[key] = resolve_builtins(s)
        end
      end
      # Arguments fournis par l'hôte (apply_recipes forme map) : priorité max.
      extra.each { |k, v| vars[k] = resolve_builtins(v) }
      # Forme positionnelle (`- pkg-add: htop`) : la valeur réservée est
      # re-mappée sur le paramètre `positional:` déclaré par la recette.
      if (pos = recipe.positional) && (pv = extra[Recipe::POSITIONAL_ARG]?)
        vars[pos] = pv
      end
      apply_overrides(recipe, vars)
      vars
    end

    # `override_env: VAR` → variable posée dans le terminal pour UN passage
    # (`BERYL_FORCE_BUILD=1 beryl sync pkg …`), prioritaire sur la fiche,
    # dont la valeur reste celle des passages ordinaires. Absente ou vide :
    # la fiche s'applique. Contraire de `from_env` (coffre = base, que la
    # fiche surcharge).
    private def apply_overrides(recipe : Recipe, vars : Hash(String, String)) : Nil
      recipe.parameters.each do |key, decl|
        next unless env_name = decl.as_h?.try(&.[YAML::Any.new("override_env")]?).try(&.as_s?)
        if (v = ENV[env_name]?) && !v.empty?
          vars[key] = v
        end
      end
    end

    # Résout les variables BUILT-IN de beryl (`company`, `fqdn`, `hostname`,
    # `domain`, `vrack_ip`, `vrack_subnet`, `public_ip` — cf. `Apply::Context.vars`) dans une
    # valeur d'argument `apply_recipes`. Permet à une fiche de pointer un fait
    # du host sans le dupliquer :
    #
    #     - vrack-interface: { ip: "{{ vrack_ip }}" }   # → lit `vrack.ip` du host
    #
    # Seuls les built-in (fournis par le CLI) sont visibles ici — pas les
    # autres paramètres de la recette, pour éviter toute dépendance d'ordre.
    # Une valeur sans `{{ … }}` passe inchangée ; un placeholder inconnu lève
    # `Template::UnknownVariable` (le host ne fournit pas ce fait).
    private def resolve_builtins(value : String) : String
      return value unless Template.has_placeholder?(value)
      Template.render(value, @context.vars)
    end

    # Interpole les `{{ … }}` de chaque valeur string des params, EN DESCENDANT
    # récursivement dans les listes et les maps imbriquées (ex. `domains: [
    # "{{ hostname }}.example.net", … ]`). Les scalaires non-string et les
    # strings sans placeholder passent inchangés.
    private def interpolate(params : Hash(String, YAML::Any), vars : Hash(String, String)) : Hash(String, YAML::Any)
      out = {} of String => YAML::Any
      params.each { |key, value| out[key] = interpolate_value(value, vars) }
      out
    end

    private def interpolate_value(value : YAML::Any, vars : Hash(String, String)) : YAML::Any
      if s = value.as_s?
        Template.has_placeholder?(s) ? YAML::Any.new(Template.render(s, vars)) : value
      elsif arr = value.as_a?
        YAML::Any.new(arr.map { |e| interpolate_value(e, vars) })
      elsif h = value.as_h?
        interpolated = {} of YAML::Any => YAML::Any
        h.each { |k, v| interpolated[k] = interpolate_value(v, vars) }
        YAML::Any.new(interpolated)
      else
        value
      end
    end

    private def describe(result : StepResult) : String
      tag = case result.outcome
            in Outcome::Skipped then "skip"
            in Outcome::Applied then @dry_run ? "would apply" : "applied"
            in Outcome::Failed  then "FAILED"
            end
      "#{tag} — #{result.message}"
    end

    private def log(message : String) : Nil
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl sync")} #{message}"
    end
  end
end
