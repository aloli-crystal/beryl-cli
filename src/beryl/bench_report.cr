require "json"
require "./build_report"
require "./apply"
require "./i18n"

# État des bancs d'essai poudriere (primitive `poudriere-testport`) d'un
# serveur, pour `beryl build-status <hôte> --bench`, avec le MÊME rendu que
# les builds de production (`BuildReport.render_body`) pour l'essai en
# cours : build, jail, phase, compteurs, échecs avec leur journal, paquets
# en construction, construits (les plus longs d'abord), sautés et ignorés.
# Puis le dernier `summary` du banc (OK / ÉCHEC / IGNORÉE par branche, jail
# et origine).
#
# L'essai en cours se lit dans le `run.log` de la branche en essai (branche
# sans `done`) : `poudriere testport` y écrit les mêmes lignes d'événements
# que `poudriere bulk` pour les dépendances ; seule la partie qui suit le
# dernier repère `testport <origine> sur <jail>` du script du banc compte
# (un testport par origine et par jail, chacun dans son propre build).
#
# Une seule lecture SSH (`remote_script`) ; analyse et rendu purs.
module Beryl::BenchReport
  extend self

  # Lignes de la fin du journal du passage affichées hors testport (clone,
  # création des jails…).
  TAIL_LINES = 5

  # Longueur affichée d'une ligne du journal : les barres de progression
  # (`freebsd-update` : « Fetching 2063 patches.....10....20… ») tiennent
  # sur une seule ligne de plusieurs milliers de caractères.
  LINE_MAX = 160

  # Ligne coupée à LINE_MAX caractères, « … » ajouté si coupée. Pur.
  def clip(line : String) : String
    line.size > LINE_MAX ? "#{line[0, LINE_MAX - 1]}…" : line
  end

  # Repère écrit par le script du banc avant chaque testport.
  MARK = /\Atestport (?<origin>\S+) sur (?<jail>\S+) \((?<at>[^)]*)\)\z/

  # Phase de `poudriere status` pendant la construction de la cible même du
  # testport (`build:editors/libreoffice@nox11`…) : aucune ligne « Building »
  # dans le journal pour elle.
  TARGET_PHASE = /\A(?<phase>[a-z][a-z_-]*):(?<origin>[^\s:]+\/[^\s:]+)\z/

  # Un banc lu sur le serveur.
  class Bench
    include JSON::Serializable

    getter name : String
    property running_since : Int64? = nil
    property log_tail = [] of String
    property log_mtime : Int64? = nil
    property summary_mtime : Int64? = nil
    property summary = [] of String
    # Branche en essai, son commit, et le testport en cours (« origine sur jail »).
    property branch : String? = nil
    property commit : String? = nil
    property origin : String? = nil
    property jail : String? = nil
    property testport_started : String? = nil
    # Résultats déjà écrits pour la branche en essai (son `summary`).
    property branch_summary = [] of String
    # Rapport poudriere du testport en cours (rendu comme un build de production).
    @[JSON::Field(ignore: true)]
    property current : Beryl::BuildReport::Report? = nil
    @[JSON::Field(ignore: true)]
    property events = [] of String

    def initialize(@name : String)
    end

    def running? : Bool
      !running_since.nil?
    end

    # Dernier passage arrêté avant sa fin (banc au repos dont le journal ne
    # se termine pas par « banc <nom> : fin ») : remis pendant un build de
    # production, clone ou `git fetch` en échec… Le résumé affiché est alors
    # celui d'un passage plus ancien.
    def last_pass_unfinished? : Bool
      return false if running?
      return false unless last = log_tail.last?
      !last.starts_with?("banc #{name} : fin ")
    end

    # Lignes en échec du dernier résumé (portlint, testport, checkout…).
    def failures : Array(String)
      summary.select(&.starts_with?("ÉCHEC"))
    end
  end

  record Remote, now : Int64, benches : Array(Bench)

  # Script de lecture : un bloc par banc (dossier d'état avec run.sh) ;
  # pendant un passage, la branche en essai et les lignes utiles de son
  # run.log depuis le dernier repère testport ; puis `poudriere status`.
  # Lecture seule.
  def remote_script : String
    root = Process.quote(Beryl::Apply::PoudriereTestport::STATE_ROOT)
    # Banc pas encore migré (ancien emplacement, avant 0.7.34).
    legacy = Process.quote(Beryl::Apply::PoudriereTestport::LEGACY_STATE_ROOT)
    pattern = Process.quote("^testport |#{Beryl::BuildReport::LOG_PATTERN}")
    <<-SH
      mtime() { stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1"; }
      echo "@@NOW $(date +%s)"
      for d in #{root}/*/ #{legacy}/*/; do
        [ -f "$d/run.sh" ] || continue
        echo "@@BENCH $(basename "$d")"
        [ -f "$d/log" ] && { echo "@@LOG $(mtime "$d/log")"; tail -n #{TAIL_LINES} "$d/log"; echo; }
        if [ -f "$d/lock" ]; then
          echo "@@RUNNING $(mtime "$d/lock")"
          for b in "$d"/branches/*/; do
            [ -f "$b/run.log" ] && [ ! -f "$b/done" ] || continue
            echo "@@BRANCH $(cat "$b/branch" 2>/dev/null) $(cat "$b/commit" 2>/dev/null)"
            start=$(grep -an '^testport ' "$b/run.log" | tail -n 1 | cut -d: -f1)
            [ -n "$start" ] && tail -n +"$start" "$b/run.log" | grep -aE #{pattern}
            [ -s "$b/summary" ] && { echo "@@BRANCHSUM"; cat "$b/summary"; echo; }
          done
        fi
        [ -f "$d/summary" ] && { echo "@@SUMMARY $(mtime "$d/summary")"; cat "$d/summary"; echo; }
      done
      echo '@@STATUS'
      poudriere status -H -f -l 2>/dev/null
      echo '@@END'
      SH
  end

  # Sortie du script → bancs, avec le rapport poudriere du testport en cours
  # (`poudriere status` de l'arbre `bench_<nom>` + événements du run.log). Pur.
  def parse(text : String) : Remote
    now = 0_i64
    benches = [] of Bench
    section = ""
    status = [] of String
    text.each_line do |raw|
      line = raw.rstrip
      if line.starts_with?("@@")
        word, _, arg = line.partition(' ')
        b = benches.last?
        case word
        when "@@NOW"     then now = arg.to_i64? || 0_i64
        when "@@BENCH"   then benches << Bench.new(arg.strip)
        when "@@RUNNING" then b.running_since = arg.to_i64? if b
        when "@@SUMMARY" then b.summary_mtime = arg.to_i64? if b
        when "@@LOG"     then b.log_mtime = arg.to_i64? if b
        when "@@BRANCH"
          if b
            name, _, commit = arg.strip.partition(' ')
            b.branch = name.presence
            b.commit = commit.strip.presence
          end
        end
        section = word
        next
      end
      b = benches.last?
      case section
      when "@@LOG"       then b.log_tail << line if b && !line.strip.empty?
      when "@@SUMMARY"   then b.summary << line if b && !line.strip.empty?
      when "@@BRANCH"    then b.events << line if b
      when "@@BRANCHSUM" then b.branch_summary << line if b && !line.strip.empty?
      when "@@STATUS"    then status << line
      end
    end
    rows = Beryl::BuildReport.parse_status(status.join('\n'))
    benches.each { |b| b.current = current_report(b, rows, now) if b.running? }
    Remote.new(now, benches)
  end

  # Rapport du testport en cours d'un banc : événements de son run.log et
  # ligne de `poudriere status` de son build. nil sans testport en cours. Pur.
  def current_report(b : Bench, rows : Array(Beryl::BuildReport::StatusRow), now : Int64) : Beryl::BuildReport::Report?
    return unless (first = b.events.first?) && (m = MARK.match(first.strip))
    b.origin = m["origin"]
    b.jail = m["jail"]
    b.testport_started = m["at"]
    h = Beryl::BuildReport
    log = h.parse_log(b.events.join('\n'))
    tree = Beryl::Apply::PoudriereTestport.tree_name(b.name)
    mine = rows.select { |r| r.ports == tree && r.jail == m["jail"] }
    row = log.logs_dir.try { |dir| mine.find { |r| r.build == File.basename(dir) } } ||
          mine.reject(&.status.starts_with?("done")).max_by?(&.build)
    r = Beryl::BuildReport::Report.new(m["jail"])
    r.now = now
    r.state = Beryl::BuildReport::State::Running
    r.packages = log.packages
    r.errors = log.errors
    r.logs_dir = log.logs_dir || row.try(&.logs)
    r.build = row.try(&.build) || log.logs_dir.try { |d| File.basename(d) }
    r.jail = m["jail"]
    r.phase = row.try(&.status) || (log.packages.empty? ? I18n.t("build-status.bench.phase_preparing") : nil)
    r.elapsed = h.seconds(row.try(&.time)) || log.last_elapsed
    if (ph = r.phase) && (t = TARGET_PHASE.match(ph)) &&
       r.packages.none? { |p| p.result == "building" && p.origin == t["origin"] }
      # La cible elle-même, lancée après la dernière dépendance du journal.
      target = Beryl::BuildReport::Package.new(t["origin"], "(#{t["phase"]})") # i18n: format
      target.started = log.last_elapsed || 0
      r.packages << target
    end
    if row
      r.counters = h.counters_from_row(row)
      r.counters_source = "poudriere status" # i18n: interne
    elsif !log.packages.empty?
      r.counters = h.counters_from_packages(log.packages, log.to_build)
      r.counters_source = "journal" # i18n: interne
    end
    if dir = r.logs_dir
      r.packages.each { |p| p.error_log = "#{dir}/logs/errors/#{p.pkgname}.log" if p.result == "failed" }
    end
    r
  end

  # 1 si un banc au repos a des échecs dans son dernier résumé, 0 sinon.
  def exit_code(benches : Array(Bench)) : Int32
    benches.any? { |b| !b.running? && !b.failures.empty? } ? 1 : 0
  end

  def render(label : String, now : Int64, benches : Array(Bench), all : Bool = false,
             sort : String = "duration", location : Time::Location = Time::Location.local) : String
    h = Beryl::BuildReport
    String.build do |io|
      io << I18n.t("build-status.bench.title", host: label, path: Beryl::Apply::PoudriereTestport::STATE_ROOT) << '\n'
      if benches.empty?
        io << "\n  " << I18n.t("build-status.bench.none") << '\n'
      end
      benches.each do |b|
        io << '\n'
        if s = b.running_since
          io << I18n.t("build-status.bench.running", name: b.name, since: h.human(now - s)) << '\n'
        elsif b.failures.empty?
          io << (b.summary.empty? ? I18n.t("build-status.bench.idle_no_result", name: b.name) : I18n.t("build-status.bench.idle_ok", name: b.name)) << '\n'
        else
          io << I18n.t("build-status.bench.idle_failed", name: b.name, count: b.failures.size) << '\n'
        end
        if br = b.branch
          io << "  " << I18n.t("build-status.bench.branch", branch: br)
          io << " @ " << b.commit.try(&.[0, 9]) if b.commit
          io << " — " << I18n.t("build-status.bench.testport", origin: b.origin, jail: b.jail) if b.origin
          io << '\n'
        end
        if cur = b.current
          h.render_body(io, cur, all, sort)
        elsif b.running? && !b.log_tail.empty?
          io << "\n  " << I18n.t("build-status.bench.last_lines", path: "#{Beryl::Apply::PoudriereTestport.state_dir(b.name)}/log") << '\n'
          b.log_tail.each { |l| io << "    " << clip(l) << '\n' }
        elsif b.last_pass_unfinished?
          io << "\n  " << I18n.t("build-status.bench.last_pass_unfinished", date: h.date(b.log_mtime, location),
            path: "#{Beryl::Apply::PoudriereTestport.state_dir(b.name)}/log") << '\n'
          b.log_tail.each { |l| io << "    " << clip(l) << '\n' }
        end
        if b.running? && !b.branch_summary.empty?
          io << "\n  " << I18n.t("build-status.bench.branch_results") << '\n'
          b.branch_summary.each { |l| io << "      " << l << '\n' }
        end
        unless b.summary.empty?
          io << "\n  " << I18n.t("build-status.bench.results", date: h.date(b.summary_mtime, location)) << '\n'
          b.summary.each do |l|
            next if l.starts_with?("banc ")
            io << (l.starts_with?("==") ? "    " : "      ") << l << '\n'
          end
          io << "    " << I18n.t("build-status.bench.detail", dir: Beryl::Apply::PoudriereTestport.state_dir(b.name)) << '\n'
        end
      end
    end
  end

  def to_json(label : String, now : Int64, benches : Array(Bench)) : String
    JSON.build do |j|
      j.object do
        j.field "host", label
        j.field "now", now
        j.field "benches" do
          j.array do
            benches.each do |b|
              j.object do
                j.field "name", b.name
                j.field "running_since", b.running_since
                j.field "branch", b.branch
                j.field "commit", b.commit
                j.field "origin", b.origin
                j.field "jail", b.jail
                j.field "testport_started", b.testport_started
                j.field "branch_summary", b.branch_summary
                j.field "last_pass_unfinished", b.last_pass_unfinished?
                j.field "log_mtime", b.log_mtime
                j.field "log_tail", b.log_tail
                j.field "summary_mtime", b.summary_mtime
                j.field "summary", b.summary
                j.field "failures", b.failures
                if cur = b.current
                  j.field "testport" do
                    j.object do
                      j.field "build", cur.build
                      j.field "phase", cur.phase
                      j.field "elapsed", cur.elapsed
                      j.field "counters", cur.counters
                      j.field "logs_dir", cur.logs_dir
                      j.field "packages", cur.packages
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
