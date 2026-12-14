require "../primitive"
require "./poudriere_build"

module Beryl::Apply
  # Primitive `poudriere-testport` : banc d'essai poudriere qui suit la
  # branche de base (`main`) d'un fork de freebsd-ports et essaie SEUL
  # chaque contribution. Elle ne nomme aucun port : chaque branche du fork
  # autre que la base est une contribution, et ses ports sont ceux que la
  # branche modifie depuis son ancêtre commun avec la base.
  #
  #     - poudriere-testport:
  #         name: papilip
  #         ports_git: https://github.com/example/freebsd-ports.git
  #         base_branch: main
  #         jails: "14.4,15.1"      # ou `maintained` : mineures maintenues
  #         schedule: "*/30 * * * *"
  #         state: present          # ou absent
  #         jobs: "6"               # optionnel : `testport -J`
  #         arch: amd64             # optionnel (défaut amd64)
  #         force: false            # optionnel : réessayer toutes les branches
  #
  # PASSAGE (script posé sur le serveur, lancé par cron selon `schedule`, et
  # tout de suite par `beryl sync` quand la configuration change ; `lockf` :
  # un passage à la fois) :
  # 1. rien si un build de production (`poudriere-build`) est en cours ;
  # 2. clone du fork mis à jour (clone sans contenu des fichiers, récupéré à
  #    la demande : l'historique sert à trouver l'ancêtre commun) ; arbre
  #    enregistré dans poudriere (méthode `null`) ; jails créées au besoin ;
  # 3. pour chaque branche dont la tête a changé depuis son dernier essai :
  #    ports modifiés (`cat/port`) depuis l'ancêtre commun avec la base ;
  #    pour chacun, `portlint` (`-A` pour un port nouveau, `-C` pour un
  #    port existant, comme le demande FreeBSD dans un rapport de bogue),
  #    puis `poudriere testport` de TOUTES ses variantes (`FLAVORS`), sur
  #    chaque jail — tout est essayé, même après un échec.
  #    Branche ignorée si elle touche plus de MAX_PORTS ports (base du fork
  #    pas synchronisée, branche trimestrielle…) ;
  # 4. résultats d'une branche disparue retirés ; clone remis sur la base.
  # Résultats : `summary` (toutes les branches) et, par branche,
  # `branches/<branche>/{summary,run.log,logs.tar.gz}`, dans le dossier
  # d'état ; journal du dernier passage : `log`.
  #
  # ISOLEMENT. Tout porte le nom `bench_<name>` : l'arbre (clone sous
  # /usr/local/poudriere/ports/), les jails `bench_<name>_fbsd<ver><arch>`,
  # les paquets et journaux `<jail>-bench_<name>` ; état sous
  # `/var/db/beryl/poudriere-bench/<name>/`, entrée cron
  # `beryl-poudriere-bench-<name>`. L'arbre `default`, ses jails et le dépôt
  # servi d'un builder de production restent intacts.
  #
  # MIGRATION (0.7.34). L'état était sous `/var/db/beryl/poudriere-testport/` :
  # hors passage, le premier sync le déplace (résultats et branches déjà
  # essayées gardés) ; pendant un passage, rien n'est touché.
  #
  # MODIFIABLE : fiche changée → script et cron réécrits, jails sorties de la
  # liste supprimées, passage lancé ; liste des jails changée → toutes les
  # branches réessayées. SUPPRIMABLE (`state: absent`) : cron, arbre, jails,
  # paquets, journaux et état retirés ; poudriere reste installé.
  class PoudriereTestport < Primitive
    DATA              = "/usr/local/poudriere/data"
    PORTS_ROOT        = "/usr/local/poudriere/ports"
    STATE_ROOT        = PoudriereBuild::BENCH_ROOT
    LEGACY_STATE_ROOT = PoudriereBuild::LEGACY_BENCH_ROOT
    CRON_DIR          = PoudriereBuild::CRON_DIR
    # Au-delà, la branche n'est pas une contribution (ou la base du fork est
    # en retard) : elle est ignorée plutôt que de lancer des centaines de builds.
    MAX_PORTS = 30

    NAME_RE    = /\A[a-z0-9][a-z0-9_]*\z/
    VERSION_RE = /\A\d+\.\d+\z/
    BRANCH_RE  = /\A[A-Za-z0-9._\/-]+\z/
    GIT_RE     = /\Ahttps:\/\/[A-Za-z0-9.-]+(:\d+)?\/[A-Za-z0-9._\/~-]+\z/
    CRON_RE    = /\A[0-9*\/,-]+\z/

    # `jails: maintained` : les mineures maintenues par FreeBSD, tous
    # majeurs, lues à chaque sync (comme le builder de production) ; le
    # script est réécrit quand la liste change. Remplaçable par les specs.
    MAINTAINED = "maintained"
    class_property maintained_lookup : Proc(Array(String)?) = -> { Beryl::FreebsdRelease.all_maintained_minors }

    # Paramètres validés d'un banc.
    record Bench, name : String, git : String, base : String, versions : Array(String),
      arch : String, jobs : Int32?, schedule : String

    def name : String
      "poudriere-testport"
    end

    # Arbre de ports du banc. Pur.
    def self.tree_name(bench : String) : String
      "bench_#{bench}"
    end

    # Clone git du fork (enregistré dans poudriere en méthode `null`). Pur.
    def self.tree_dir(bench : String) : String
      "#{PORTS_ROOT}/#{tree_name(bench)}"
    end

    # Jail du banc pour une version : "bench_x_fbsd144amd64". Pur.
    def self.jail_name(bench : String, version : String, arch : String) : String
      "bench_#{bench}_#{PoudriereBuild.jail_name(version, arch)}"
    end

    # Vrai si `jail` appartient au banc `bench` (et pas à un banc dont le
    # nom le prolonge : `bench_a_fbsd…` n'est pas à `bench_a_b`). Pur.
    def self.own_jail?(bench : String, jail : String) : Bool
      jail.matches?(/\Abench_#{bench}_fbsd\d+[a-z0-9]+\z/)
    end

    # Dossier d'état du banc. Pur.
    def self.state_dir(bench : String) : String
      "#{STATE_ROOT}/#{bench}"
    end

    # Ancien dossier d'état du banc (avant 0.7.34). Pur.
    def self.legacy_state_dir(bench : String) : String
      "#{LEGACY_STATE_ROOT}/#{bench}"
    end

    # Entrée cron.d du banc. Pur.
    def self.cron_path(bench : String) : String
      "#{CRON_DIR}/beryl-poudriere-bench-#{bench}"
    end

    # Dossiers poudriere (paquets, journaux) d'une jail du banc. Pur.
    def self.data_dirs(bench : String, jail : String) : Array(String)
      set = "#{jail}-#{tree_name(bench)}"
      ["#{DATA}/packages/#{set}", "#{DATA}/logs/bulk/#{set}", "#{DATA}/logs/testport/#{set}"]
    end

    # Liste « a,b » ou YAML → éléments nettoyés, sans doublon. Pur.
    def self.split_list(raw : YAML::Any?) : Array(String)
      return [] of String unless raw
      items = raw.as_a?.try(&.compact_map(&.as_s?)) || (raw.as_s? || "").split(',')
      items.map(&.strip).reject(&.empty?).uniq
    end

    # Commande d'un passage : un seul à la fois (`lockf`, verrou retiré à la
    # fin), journal du passage réécrit. Pur.
    def self.run_command(bench : String) : String
      dir = state_dir(bench)
      "lockf -s -t 0 #{dir}/lock /bin/sh -c '/bin/sh #{dir}/run.sh > #{dir}/log 2>&1'"
    end

    # Entrée cron.d du banc. Pur, exposé pour test.
    def self.cron_entry(b : Bench) : String
      "# Géré par beryl (poudriere-testport) — banc #{b.name} : branches de #{b.git} essayées contre #{b.base}.\n" \
      "SHELL=/bin/sh\n" \
      "PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin\n" \
      "#{b.schedule} root #{run_command(b.name)}\n"
    end

    # Script d'un passage. Pur, exposé pour test.
    def self.run_script(b : Bench) : String
      jails = b.versions.map { |v| "#{v}:#{jail_name(b.name, v, b.arch)}" }.join(" ")
      jobs = b.jobs ? "-J #{b.jobs}" : ""
      <<-SH
        #!/bin/sh
        # Géré par beryl (primitive poudriere-testport) — banc #{b.name}.
        # Un passage : clone du fork à jour, jails au besoin, puis essai de
        # chaque branche (hors #{b.base}) dont la tête a changé.
        set -u
        PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin
        export PATH
        NAME=#{b.name}
        DIR=#{state_dir(b.name)}
        TREE=#{tree_dir(b.name)}
        PTNAME=#{tree_name(b.name)}
        GIT=#{Process.quote(b.git)}
        BASE=#{Process.quote(b.base)}
        ARCH=#{b.arch}
        JAILS='#{jails}'
        JOBS='#{jobs}'
        MAX_PORTS=#{MAX_PORTS}
        DATA=#{DATA}

        stamp() { date -u +%FT%TZ; }
        has_jail() { poudriere jail -l -q 2>/dev/null | awk '{print $1}' | grep -qx "$1"; }
        # Build de production en cours ou en attente (verrou `poudriere-build`
        # posé depuis le démarrage du serveur ; plus ancien = build tué par un
        # redémarrage, ignoré). Le banc cède : il ne démarre pas, et s'arrête
        # avant chaque testport tant que ce verrou existe.
        BOOT=$(sysctl -n kern.boottime | sed -E 's/^[^0-9]*([0-9]+).*/\\1/')
        production() {
          for l in "$DATA"/packages/.beryl-build-*.lock; do
            [ -f "$l" ] || continue
            [ "$(stat -f %m "$l")" -lt "$BOOT" ] && continue
            return 0
          done
          return 1
        }

        echo "banc $NAME : passage ($(stamp))"
        if production; then
          echo "build de production en cours : essai remis au passage suivant"
          exit 0
        fi
        mkdir -p "$DIR/branches"

        if [ -d "$TREE/.git" ] && [ "$(git -C "$TREE" remote get-url origin 2>/dev/null)" != "$GIT" ]; then
          echo "dépôt changé : clone et résultats recréés"
          poudriere ports -d -p "$PTNAME" >/dev/null 2>&1
          rm -rf "$TREE" "$DIR/branches"
          mkdir -p "$DIR/branches"
        fi
        if [ ! -d "$TREE/.git" ]; then
          rm -rf "$TREE"
          git clone -q --filter=blob:none --no-checkout "$GIT" "$TREE" || exit 1
        fi
        if ! poudriere ports -lq 2>/dev/null | awk '{print $1}' | grep -qx "$PTNAME"; then
          poudriere ports -c -p "$PTNAME" -m null -M "$TREE" || exit 1
        fi
        git -C "$TREE" fetch -q --prune origin || exit 1
        if ! git -C "$TREE" rev-parse -q --verify "refs/remotes/origin/$BASE" >/dev/null; then
          echo "branche $BASE absente de $GIT"
          exit 1
        fi

        for pair in $JAILS; do
          v=${pair%%:*}; j=${pair#*:}
          has_jail "$j" && continue
          echo "jail $j : création ($v-RELEASE)"
          poudriere jail -c -j "$j" -v "$v-RELEASE" -a "$ARCH" || echo "jail $j : création en échec"
        done

        # Essai d'une branche : ports modifiés depuis l'ancêtre commun avec
        # la base, chacun avec toutes ses variantes, sur chaque jail.
        try_branch() {
          br=$1; BD=$2
          base=$(git -C "$TREE" merge-base "origin/$BASE" "origin/$br" 2>/dev/null)
          if [ -z "$base" ]; then
            echo "IGNORÉE : aucun ancêtre commun avec $BASE" >> "$BD/summary"
            return
          fi
          ports=$(git -C "$TREE" diff --name-only "$base" "origin/$br" |
            awk -F/ 'NF >= 3 && $1 ~ /^[a-z][a-z0-9-]*$/ { print $1 "/" $2 }' | sort -u)
          n=$(printf '%s\\n' "$ports" | grep -c .)
          if [ "$n" -eq 0 ]; then
            echo "IGNORÉE : aucun port modifié" >> "$BD/summary"
            return
          fi
          if [ "$n" -gt "$MAX_PORTS" ]; then
            echo "IGNORÉE : $n ports modifiés (plus de $MAX_PORTS) ; $BASE du fork à synchroniser ?" >> "$BD/summary"
            return
          fi
          if ! git -C "$TREE" checkout -q -f --detach "origin/$br"; then
            echo "ÉCHEC : checkout de $br" >> "$BD/summary"
            return
          fi
          git -C "$TREE" clean -qfdx
          for p in $ports; do
            if [ ! -f "$TREE/$p/Makefile" ]; then
              echo "RETIRÉ $p" >> "$BD/summary"
              continue
            fi
            # portlint : -A (nouveau port, contrôles des nouveaux ports
            # compris) ou -C (port existant) ; sa dernière ligne compte les
            # erreurs et les avertissements.
            lint="$BD/logs/portlint-$(printf '%s' "$p" | tr '/' '-').log"
            if git -C "$TREE" cat-file -e "$base:$p/Makefile" 2>/dev/null; then lflags=-C; else lflags=-A; fi
            if command -v portlint >/dev/null 2>&1; then
              if (cd "$TREE/$p" && PORTSDIR="$TREE" portlint $lflags) > "$lint" 2>&1; then R=OK; else R=ÉCHEC; fi
              echo "$R portlint $lflags $p : $(tail -n 1 "$lint")" >> "$BD/summary"
            else
              echo "ÉCHEC portlint $p : portlint absent (paquet portlint)" >> "$BD/summary"
            fi
            flavors=$(make -C "$TREE/$p" -V FLAVORS PORTSDIR="$TREE" __MAKE_CONF=/dev/null 2>/dev/null)
            origins=$p
            if [ -n "$flavors" ]; then
              origins=$(for f in $flavors; do printf '%s@%s ' "$p" "$f"; done)
            fi
            for pair in $JAILS; do
              v=${pair%%:*}; j=${pair#*:}
              mkdir -p "$BD/logs/$j"
              for o in $origins; do
                if ! has_jail "$j"; then
                  echo "ÉCHEC $v $o (jail $j absente)" >> "$BD/summary"
                  continue
                fi
                if production; then
                  # Sortie du passage : la branche, sans `done`, est
                  # réessayée en entier au passage suivant.
                  echo "build de production en attente : banc arrêté avant testport $o sur $j, reprise au passage suivant ($(stamp))" |
                    tee -a "$DIR/log"
                  exit 0
                fi
                echo "testport $o sur $j ($(stamp))"
                if poudriere testport -j "$j" -p "$PTNAME" $JOBS -o "$o"; then R=OK; else R=ÉCHEC; fi
                echo "$R $v $o" >> "$BD/summary"
                # `poudriere testport` écrit ses journaux sous logs/bulk/
                # (même arbre que `bulk`), pas sous logs/testport/.
                cp "$DATA/logs/bulk/$j-$PTNAME/latest/logs/"*.log "$BD/logs/$j/" 2>/dev/null ||
                  echo "journaux poudriere de $o introuvables ($DATA/logs/bulk/$j-$PTNAME/latest/logs/)"
              done
            done
          done
          tar -czf "$BD/logs.tar.gz" -C "$BD" summary logs
        }

        BRANCHES=$(git -C "$TREE" for-each-ref --format='%(refname:lstrip=3)' refs/remotes/origin |
          grep -vxF -e HEAD -e "$BASE")

        for d in "$DIR"/branches/*/; do
          [ -f "$d/branch" ] || continue
          b=$(cat "$d/branch")
          if ! printf '%s\\n' "$BRANCHES" | grep -qxF "$b"; then
            echo "branche $b disparue : résultats retirés"
            rm -rf "$d"
          fi
        done

        for br in $BRANCHES; do
          BD="$DIR/branches/$(printf '%s' "$br" | tr '/' '+')"
          tip=$(git -C "$TREE" rev-parse "refs/remotes/origin/$br")
          fp="$tip $JAILS"
          [ "$(cat "$BD/done" 2>/dev/null)" = "$fp" ] && continue
          echo "branche $br @ $(echo "$tip" | cut -c1-9) : essai ($(stamp))"
          rm -rf "$BD"
          mkdir -p "$BD/logs"
          echo "$br" > "$BD/branch"
          echo "$tip" > "$BD/commit"
          : > "$BD/summary"
          try_branch "$br" "$BD" > "$BD/run.log" 2>&1
          echo "$fp" > "$BD/done"
          sed 's/^/  /' "$BD/summary"
        done

        git -C "$TREE" checkout -q -f --detach "origin/$BASE" && git -C "$TREE" clean -qfdx

        {
          echo "banc $NAME : $(stamp)"
          for d in "$DIR"/branches/*/; do
            [ -f "$d/done" ] || continue
            echo "== $(cat "$d/branch") @ $(cut -c1-9 "$d/commit")"
            cat "$d/summary"
          done
        } > "$DIR/summary.tmp" && mv -f "$DIR/summary.tmp" "$DIR/summary"
        echo "banc $NAME : fin ($(stamp))"

        SH
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      bench = required_string(params, "name").strip
      raise PrimitiveError.new("`name` invalide : #{bench.inspect} (a-z, 0-9, _)") unless bench.matches?(NAME_RE)
      state = required_string(params, "state").strip
      if state == "present" && params["jails"]?.try(&.as_s?).try(&.strip) == MAINTAINED
        minors = begin
          self.class.maintained_lookup.call
        rescue
          nil
        end
        # Détection impossible (freebsd.org injoignable…) : banc laissé tel
        # quel, rien de créé ni de supprimé sur une liste fausse.
        return StepResult.skipped("banc #{bench} : mineures maintenues indéterminables (freebsd.org), laissé tel quel") if minors.nil? || minors.empty?
        params = params.merge({"jails" => YAML::Any.new(minors.join(","))})
      end
      case state
      when "absent"  then remove(shell, bench, dry_run)
      when "present" then present(shell, parse_bench(bench, params), params, dry_run)
      else                raise PrimitiveError.new("`state` attend present ou absent, reçu #{state.inspect}")
      end
    end

    private def running?(shell : Shell, bench : String) : Bool
      Primitive.probe?(shell, "test -f #{Process.quote("#{self.class.state_dir(bench)}/lock")}")
    end

    private def parse_bench(bench : String, params : Hash(String, YAML::Any)) : Bench
      git = required_string(params, "ports_git").strip
      raise PrimitiveError.new("`ports_git` : URL https attendue, reçu #{git.inspect}") unless git.matches?(GIT_RE)
      base = required_string(params, "base_branch").strip
      raise PrimitiveError.new("`base_branch` invalide : #{base.inspect}") unless base.matches?(BRANCH_RE)
      versions = self.class.split_list(params["jails"]?)
      raise MissingParam.new("`jails` vide (ex. \"14.4,15.1\")") if versions.empty?
      bad = versions.reject(&.matches?(VERSION_RE))
      raise PrimitiveError.new("`jails` : version(s) invalide(s) : #{bad.join(", ")} (ex. 15.1)") unless bad.empty?
      schedule = required_string(params, "schedule").strip
      fields = schedule.split
      unless fields.size == 5 && fields.all?(&.matches?(CRON_RE))
        raise PrimitiveError.new("`schedule` attend 5 champs cron (ex. \"*/30 * * * *\"), reçu #{schedule.inspect}")
      end
      arch = (string(params, "arch") || "amd64").strip
      raise PrimitiveError.new("`arch` invalide : #{arch.inspect}") unless arch.matches?(/\A[a-z0-9]+\z/)
      jobs = string(params, "jobs").try(&.strip).presence.try do |j|
        j.to_i? || raise PrimitiveError.new("`jobs` : entier attendu, reçu #{j.inspect}")
      end
      raise PrimitiveError.new("`jobs` doit être ≥ 1") if jobs && jobs < 1
      Bench.new(bench, git, base, versions, arch, jobs, fields.join(" "))
    end

    private def present(shell : Shell, b : Bench, params : Hash(String, YAML::Any), dry_run : Bool) : StepResult
      dir = self.class.state_dir(b.name)
      legacy = self.class.legacy_state_dir(b.name)
      migrate = Primitive.probe?(shell, "test -d #{Process.quote(legacy)}")
      if migrate
        # Passage lancé par l'ancien script : verrou et journal sous l'ancien
        # dossier, rien n'est déplacé avant sa fin.
        if Primitive.probe?(shell, "test -f #{Process.quote("#{legacy}/lock")}")
          return StepResult.skipped("banc #{b.name} : passage en cours (ancien dossier #{legacy}, déplacé au sync suivant) — suivi : tail -f #{legacy}/log")
        end
        if Primitive.probe?(shell, "test -d #{Process.quote(dir)}")
          return StepResult.failed("banc #{b.name} : #{legacy} et #{dir} existent tous les deux — garder l'un des deux à la main")
        end
      end
      if running?(shell, b.name)
        return StepResult.skipped("banc #{b.name} : passage en cours — suivi : tail -f #{dir}/log")
      end
      head = shell.exec("git ls-remote --heads #{Process.quote(b.git)} #{Process.quote("refs/heads/#{b.base}")}", raise_on_error: false)
      unless head.success? && !head.stdout.strip.empty?
        return StepResult.failed("banc #{b.name} : branche #{b.base} introuvable sur #{b.git}")
      end
      # Déplacement avant la comparaison des fichiers : run.sh et cron,
      # qui nomment le dossier, sont alors réécrits.
      if migrate && !dry_run
        shell.exec("mkdir -p #{Process.quote(STATE_ROOT)} && mv #{Process.quote(legacy)} #{Process.quote(dir)}")
        shell.exec("rmdir #{Process.quote(LEGACY_STATE_ROOT)} 2>/dev/null || true")
      end

      files = {
        "#{dir}/run.sh"              => {self.class.run_script(b), "0755"},
        self.class.cron_path(b.name) => {self.class.cron_entry(b), "0644"},
      }
      # Migration : script et cron nomment l'ancien dossier, tous réécrits.
      changed = files.keys.select do |path|
        migrate || shell.exec("cat #{Process.quote(path)} 2>/dev/null", raise_on_error: false).stdout != files[path][0]
      end
      force = params["force"]?.try { |v| v.as_bool? || %w[true 1 yes oui].includes?(v.as_s?.try(&.strip.downcase) || "") } || false
      stale = stale_jails(shell, b)
      if changed.empty? && stale.empty? && !force && !migrate
        return StepResult.skipped("banc #{b.name} en place (passage « #{b.schedule} ») — résultats : #{dir}/summary")
      end

      parts = [] of String
      parts << "état #{legacy} #{dry_run ? "à déplacer" : "déplacé"} vers #{dir}" if migrate
      parts << "#{changed.join(", ")} #{dry_run ? "à écrire" : "écrit(s)"}" unless changed.empty?
      parts << "jail(s) sortie(s) de la liste #{dry_run ? "à retirer" : "retirée(s)"} : #{stale.join(", ")}" unless stale.empty?
      parts << "toutes les branches #{dry_run ? "à réessayer" : "réessayées"} (force)" if force
      parts << "passage #{dry_run ? "à lancer" : "lancé en détaché — suivi : tail -f #{dir}/log"}"
      return StepResult.applied("banc #{b.name} : #{parts.join(" ; ")} (dry-run)") if dry_run

      shell.exec("mkdir -p #{Process.quote("#{dir}/branches")}")
      changed.each { |path| shell.write_file(path, files[path][0], files[path][1]) }
      stale.each { |j| drop_jail(shell, b.name, j) }
      shell.exec("rm -f #{Process.quote(dir)}/branches/*/done") if force
      shell.exec("daemon -f #{self.class.run_command(b.name)}; echo lancé")
      StepResult.applied("banc #{b.name} : #{parts.join(" ; ")}")
    end

    # Jails du banc présentes sur le serveur mais plus dans la liste.
    private def stale_jails(shell : Shell, b : Bench) : Array(String)
      wanted = b.versions.map { |v| self.class.jail_name(b.name, v, b.arch) }
      bench_jails(shell, b.name) - wanted
    end

    private def bench_jails(shell : Shell, bench : String) : Array(String)
      out = shell.exec("poudriere jail -l -q 2>/dev/null", raise_on_error: false).stdout
      out.lines.compact_map(&.split.first?).select { |j| self.class.own_jail?(bench, j) }
    end

    private def drop_jail(shell : Shell, bench : String, jail : String) : Nil
      shell.exec("poudriere jail -d -j #{Process.quote(jail)}")
      shell.exec("rm -rf #{self.class.data_dirs(bench, jail).map { |d| Process.quote(d) }.join(" ")}")
    end

    private def remove(shell : Shell, bench : String, dry_run : Bool) : StepResult
      tree = self.class.tree_name(bench)
      tree_dir = self.class.tree_dir(bench)
      dir = self.class.state_dir(bench)
      cron = self.class.cron_path(bench)
      has_cron = Primitive.probe?(shell, "test -f #{Process.quote(cron)}")
      # Cron retiré d'abord : aucun passage ne repart pendant la suppression.
      shell.exec("rm -f #{Process.quote(cron)}") if has_cron && !dry_run
      if running?(shell, bench)
        note = has_cron ? (dry_run ? " ; cron à retirer" : " ; cron retiré, relancer sync à la fin du passage") : ""
        return StepResult.failed("banc #{bench} : passage en cours, rien d'autre n'est retiré#{note} — suivi : tail -f #{dir}/log")
      end
      trees = PoudriereBuild.parse_trees(shell.exec("poudriere ports -lq 2>/dev/null", raise_on_error: false).stdout)
      jails = bench_jails(shell, bench)
      # Dossiers de données restés sans jail (jail supprimée à la main).
      leftovers = shell.exec(
        "ls -d #{Process.quote(DATA)}/packages/*-#{tree} #{Process.quote(DATA)}/logs/bulk/*-#{tree} #{Process.quote(DATA)}/logs/testport/*-#{tree} 2>/dev/null",
        raise_on_error: false).stdout.lines.map(&.strip).reject(&.empty?)
      has_tree_dir = Primitive.probe?(shell, "test -d #{Process.quote(tree_dir)}")
      has_dir = Primitive.probe?(shell, "test -d #{Process.quote(dir)}")
      legacy = self.class.legacy_state_dir(bench)
      has_legacy = Primitive.probe?(shell, "test -d #{Process.quote(legacy)}")
      parts = [] of String
      parts << "cron #{cron}" if has_cron
      parts << "arbre #{tree}" if trees.has_key?(tree)
      parts << "clone #{tree_dir}" if has_tree_dir
      parts << "jail(s) #{jails.join(", ")}" unless jails.empty?
      parts << "#{leftovers.size} dossier(s) de paquets/journaux" unless leftovers.empty?
      parts << dir if has_dir
      parts << legacy if has_legacy
      return StepResult.skipped("banc #{bench} : rien à retirer") if parts.empty?
      return StepResult.applied("banc #{bench} : serait retiré — #{parts.join(", ")} (dry-run)") if dry_run

      shell.exec("poudriere ports -d -p #{Process.quote(tree)}") if trees.has_key?(tree)
      shell.exec("rm -rf #{Process.quote(tree_dir)}") if has_tree_dir
      jails.each { |j| drop_jail(shell, bench, j) }
      shell.exec("rm -rf #{leftovers.map { |d| Process.quote(d) }.join(" ")}") unless leftovers.empty?
      shell.exec("rm -rf #{Process.quote(dir)}") if has_dir
      shell.exec("rm -rf #{Process.quote(legacy)}") if has_legacy
      StepResult.applied("banc #{bench} retiré — #{parts.join(", ")}")
    end
  end

  Primitive.register(PoudriereTestport.new)
end
