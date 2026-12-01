require "json"
require "./build_report"
require "./apply"

# État des bancs d'essai poudriere (primitive `poudriere-testport`) d'un
# serveur, pour `beryl build-status <hôte> --bench` : passage en cours ou
# non, fin du journal du passage, builds poudriere du banc en cours, et
# `summary` (OK / ÉCHEC / IGNORÉE par branche, jail et origine).
#
# Une seule lecture SSH (`remote_script`) ; analyse et rendu purs.
module Beryl::BenchReport
  extend self

  # Lignes de la fin du journal du passage affichées.
  TAIL_LINES = 8

  # Un build poudriere du banc en cours (ligne de `poudriere status`).
  record Build, jail : String, build : String, status : String, queued : Int32?,
    built : Int32?, failed : Int32?, remaining : Int32?, time : String, logs : String? do
    include JSON::Serializable
  end

  # Un banc lu sur le serveur.
  class Bench
    include JSON::Serializable

    getter name : String
    property running_since : Int64? = nil
    property log_mtime : Int64? = nil
    property log_tail = [] of String
    property summary_mtime : Int64? = nil
    property summary = [] of String
    property builds = [] of Build

    def initialize(@name : String)
    end

    def running? : Bool
      !running_since.nil?
    end

    # Lignes en échec du dernier résumé (portlint, testport, checkout…).
    def failures : Array(String)
      summary.select(&.starts_with?("ÉCHEC"))
    end
  end

  record Remote, now : Int64, benches : Array(Bench)

  # Script de lecture : un bloc par banc (dossier d'état avec run.sh), puis
  # `poudriere status`. Lecture seule.
  def remote_script : String
    root = Process.quote(Beryl::Apply::PoudriereTestport::STATE_ROOT)
    <<-SH
      mtime() { stat -c '%Y' "$1" 2>/dev/null || stat -f '%m' "$1"; }
      echo "@@NOW $(date +%s)"
      for d in #{root}/*/; do
        [ -f "$d/run.sh" ] || continue
        echo "@@BENCH $(basename "$d")"
        [ -f "$d/lock" ] && echo "@@RUNNING $(mtime "$d/lock")"
        [ -f "$d/log" ] && { echo "@@LOG $(mtime "$d/log")"; tail -n #{TAIL_LINES} "$d/log"; }
        [ -f "$d/summary" ] && { echo "@@SUMMARY $(mtime "$d/summary")"; cat "$d/summary"; }
      done
      echo '@@STATUS'
      poudriere status -H -f -l 2>/dev/null
      echo '@@END'
      SH
  end

  # Sortie du script → bancs, avec les builds poudriere de chacun (arbre
  # `bench_<nom>`). Pur.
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
        when "@@LOG"     then b.log_mtime = arg.to_i64? if b
        when "@@SUMMARY" then b.summary_mtime = arg.to_i64? if b
        end
        section = word
        next
      end
      b = benches.last?
      case section
      when "@@LOG"     then b.log_tail << line if b && !line.strip.empty?
      when "@@SUMMARY" then b.summary << line if b && !line.strip.empty?
      when "@@STATUS"  then status << line
      end
    end
    rows = Beryl::BuildReport.parse_status(status.join('\n'))
    benches.each do |b|
      tree = Beryl::Apply::PoudriereTestport.tree_name(b.name)
      b.builds = rows.select { |r| r.ports == tree }.map do |r|
        Build.new(r.jail, r.build, r.status, r.queued, r.built, r.failed, r.remaining, r.time, r.logs)
      end
    end
    Remote.new(now, benches)
  end

  # Bancs retenus : tous, ou celui nommé.
  def select(benches : Array(Bench), name : String?) : Array(Bench)
    name ? benches.select { |b| b.name == name } : benches
  end

  # 1 si un banc au repos a des échecs dans son dernier résumé, 0 sinon.
  def exit_code(benches : Array(Bench)) : Int32
    benches.any? { |b| !b.running? && !b.failures.empty? } ? 1 : 0
  end

  def render(label : String, now : Int64, benches : Array(Bench),
             location : Time::Location = Time::Location.local) : String
    h = Beryl::BuildReport
    String.build do |io|
      io << label << " — bancs d'essai poudriere (" << Beryl::Apply::PoudriereTestport::STATE_ROOT << ")\n"
      if benches.empty?
        io << "\n  Aucun banc trouvé (recette poudriere-bench).\n"
      end
      benches.each do |b|
        io << "\nBanc " << b.name << " — "
        if s = b.running_since
          io << "PASSAGE EN COURS depuis " << h.human(now - s) << '\n'
        elsif b.failures.empty?
          io << "au repos" << (b.summary.empty? ? ", aucun résultat encore" : ", aucun échec") << '\n'
        else
          io << "au repos, " << b.failures.size << " échec(s)\n"
        end
        b.builds.each do |r|
          parts = ["#{r.jail} #{r.status}"]
          parts << "file #{r.queued}" if r.queued
          parts << "construits #{r.built}" if r.built
          parts << "échecs #{r.failed}" if r.failed
          parts << "restants #{r.remaining}" if r.remaining
          parts << r.time
          io << "  poudriere : " << parts.join(" · ") << '\n'
          io << "    journaux : " << r.logs << '\n' if r.logs
        end
        if b.running? && !b.log_tail.empty?
          io << "  journal du passage (" << Beryl::Apply::PoudriereTestport.state_dir(b.name) << "/log) :\n"
          b.log_tail.each { |l| io << "    " << l << '\n' }
        end
        unless b.summary.empty?
          io << "  résultats (" << h.date(b.summary_mtime, location) << ") :\n"
          b.summary.each do |l|
            next if l.starts_with?("banc ")
            io << (l.starts_with?("==") ? "    " : "      ") << l << '\n'
          end
          io << "  détail : " << Beryl::Apply::PoudriereTestport.state_dir(b.name) << "/branches/<branche>/\n"
        end
      end
    end
  end

  def to_json(label : String, now : Int64, benches : Array(Bench)) : String
    JSON.build do |j|
      j.object do
        j.field "host", label
        j.field "now", now
        j.field "benches", benches
      end
    end
  end
end
