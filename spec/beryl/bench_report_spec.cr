require "../spec_helper"
require "../../src/beryl/bench_report"

# Banc `papilip` en plein testport (dépendances en construction, un échec),
# banc `autre` au repos ; `poudriere status` liste aussi la production.
private def remote_text : String
  <<-OUT
    @@NOW 10000
    @@BENCH papilip
    @@RUNNING 6400
    @@LOG
    [00:02:03] Jail bench_papilip_fbsd151amd64 15.1-RELEASE-p7 amd64 is ready to be used
    branche libreoffice-nox11 @ 3c3490ad4 : essai (2026-12-01T18:39:40Z)
    @@BRANCH libreoffice-nox11 3c3490ad491baddebdcd9624b6842c5274c2a99d
    testport editors/libreoffice@default sur bench_papilip_fbsd144amd64 (2026-12-01T18:40:00Z)
    [00:00:05] Logs: /usr/local/poudriere/data/logs/bulk/bench_papilip_fbsd144amd64-bench_papilip/2026-12-01_19h40m23s
    [00:01:00] [01] [00:00:00] Building   devel/boost-libs | boost-libs-1.92.0
    [00:02:00] [02] [00:00:00] Building   lang/gcc14 | gcc14-14.2.0_8
    [00:06:00] [01] [00:05:00] Finished   devel/boost-libs | boost-libs-1.92.0: Success
    [00:07:00] [03] [00:00:30] Finished   www/foo | foo-1.0: Failed: build
    @@BRANCHSUM
    OK portlint -C editors/libreoffice : looks fine.
    ÉCHEC 14.4 editors/libreoffice@nox11
    @@SUMMARY 5000
    banc papilip : 2026-12-01T18:00:00Z
    == vieille @ 1111111aa
    OK portlint -C misc/x : looks fine.
    ÉCHEC 15.1 misc/x
    @@BENCH autre
    @@SUMMARY 4000
    banc autre : 2026-12-01T17:00:00Z
    == b @ 2222222bb
    OK 15.1 www/y
    @@STATUS
    SET\tPORTS\tJAIL\tBUILD\tSTATUS\tQUEUE\tINSPECTED\tIGNORE\tBUILT\tFAIL\tSKIP\tFETCHED\tREMAIN\tTIME\tLOGS
    -\tbench_papilip\tbench_papilip_fbsd144amd64\t2026-12-01_19h40m23s\tparallel_build\t520\t0\t0\t283\t1\t0\t30\t149\t00:15:31\t/usr/local/poudriere/data/logs/bulk/bench_papilip_fbsd144amd64-bench_papilip/2026-12-01_19h40m23s
    -\tdefault\tfbsd151amd64\t2026-12-01_03h00m00s\tparallel_build\t10\t0\t0\t1\t0\t0\t0\t9\t00:10:00\t/logs/bulk/y
    @@END
    OUT
end

describe Beryl::BenchReport do
  it "remote_script : lecture seule ; run.log de la branche en essai depuis le dernier repère testport" do
    s = Beryl::BenchReport.remote_script
    s.should contain("for d in /var/db/beryl/poudriere-bench/*/ /var/db/beryl/poudriere-testport/*/; do")
    s.should contain("grep -an '^testport '")
    s.should contain("[ ! -f \"$b/done\" ]")
    s.should contain("poudriere status -H -f -l")
    s.should_not contain("rm ")
  end

  it "parse : branche en essai, testport en cours, rapport poudriere de SON build" do
    r = Beryl::BenchReport.parse(remote_text)
    r.now.should eq(10000)
    r.benches.map(&.name).should eq(["papilip", "autre"])
    p = r.benches.first
    p.running?.should be_true
    p.branch.should eq("libreoffice-nox11")
    p.origin.should eq("editors/libreoffice@default")
    p.jail.should eq("bench_papilip_fbsd144amd64")
    p.failures.should eq(["ÉCHEC 15.1 misc/x"])
    cur = p.current.not_nil!
    cur.build.should eq("2026-12-01_19h40m23s")
    cur.phase.should eq("parallel_build")
    cur.elapsed.should eq(931)
    cur.counters.not_nil!.built.should eq(283)
    cur.by_result("success").map(&.origin).should eq(["devel/boost-libs"])
    cur.by_result("building").map(&.origin).should eq(["lang/gcc14"])
    cur.by_result("failed").first.error_log.should eq(
      "/usr/local/poudriere/data/logs/bulk/bench_papilip_fbsd144amd64-bench_papilip/2026-12-01_19h40m23s/logs/errors/foo-1.0.log")
    r.benches.last.running?.should be_false
    r.benches.last.current.should be_nil
  end

  it "exit_code : 1 seulement pour un banc AU REPOS avec des échecs" do
    r = Beryl::BenchReport.parse(remote_text)
    Beryl::BenchReport.exit_code(r.benches).should eq(0)
    r.benches.first.running_since = nil
    Beryl::BenchReport.exit_code(r.benches).should eq(1)
  end

  it "render : même corps que le rapport standard pour le testport en cours" do
    r = Beryl::BenchReport.parse(remote_text)
    out = Beryl::BenchReport.render("pkg.example.net", r.now, r.benches, location: Time::Location::UTC)
    out.should contain("Banc papilip — PASSAGE EN COURS depuis 1 h")
    out.should contain("branche libreoffice-nox11 @ 3c3490ad4 — testport editors/libreoffice@default sur bench_papilip_fbsd144amd64")
    out.should contain("build 2026-12-01_19h40m23s · jail bench_papilip_fbsd144amd64 · phase parallel_build")
    out.should contain("file 520 · construits 283 · échecs 1")
    out.should contain("ÉCHECS (1)")
    out.should contain("journal : /usr/local/poudriere/data/logs/bulk/")
    out.should contain("En construction (1)")
    out.should contain("Construits (1, les plus longs d'abord)")
    out.should contain("5 min 00 s  devel/boost-libs")
    out.should_not contain("is ready to be used")
    out.should contain("== vieille @ 1111111aa")
    out.should_not contain("banc papilip : 2026")
    out.should contain("Banc autre — au repos, aucun échec")
    out.should_not contain("jail fbsd151amd64")
    out.should contain("Résultats de la branche jusqu'ici :\n      OK portlint -C editors/libreoffice : looks fine.\n      ÉCHEC 14.4 editors/libreoffice@nox11\n")
    # Le résumé partiel d'une branche n'est pas un échec de banc au repos.
    p = r.benches.first
    p.branch_summary.size.should eq(2)
    p.failures.should eq(["ÉCHEC 15.1 misc/x"])
  end

  it "render : la cible du testport (phase build:<origine>) apparaît en construction" do
    text = <<-OUT
      @@NOW 10000
      @@BENCH papilip
      @@RUNNING 6400
      @@BRANCH libreoffice-nox11 3c3490ad491baddebdcd9624b6842c5274c2a99d
      testport editors/libreoffice@nox11 sur bench_papilip_fbsd151amd64 (2026-12-01T22:05:16Z)
      [00:00:05] Logs: /usr/local/poudriere/data/logs/bulk/bench_papilip_fbsd151amd64-bench_papilip/2026-12-01_23h05m16s
      @@STATUS
      SET\tPORTS\tJAIL\tBUILD\tSTATUS\tQUEUE\tINSPECTED\tIGNORE\tBUILT\tFAIL\tSKIP\tFETCHED\tREMAIN\tTIME\tLOGS
      -\tbench_papilip\tbench_papilip_fbsd151amd64\t2026-12-01_23h05m16s\tbuild:editors/libreoffice@nox11\t1\t0\t0\t0\t0\t0\t0\t1\t00:04:50\t/usr/local/poudriere/data/logs/bulk/bench_papilip_fbsd151amd64-bench_papilip/2026-12-01_23h05m16s
      @@END
      OUT
    r = Beryl::BenchReport.parse(text)
    cur = r.benches.first.current.not_nil!
    cur.by_result("building").map(&.origin).should eq(["editors/libreoffice@nox11"])
    out = Beryl::BenchReport.render("h", r.now, r.benches)
    out.should contain("En construction (1)")
    out.should contain("editors/libreoffice@nox11  (build)  depuis 4 min 45 s")
  end

  it "parse : phase parallel_build → aucune cible ajoutée" do
    r = Beryl::BenchReport.parse(remote_text)
    r.benches.first.current.not_nil!.by_result("building").map(&.origin).should eq(["lang/gcc14"])
  end

  it "render : passage sans testport en cours → dernières lignes du journal" do
    text = "@@NOW 100\n@@BENCH p\n@@RUNNING 50\n@@LOG\njail x : création (15.1-RELEASE)\n@@STATUS\n@@END\n"
    r = Beryl::BenchReport.parse(text)
    r.benches.first.current.should be_nil
    out = Beryl::BenchReport.render("h", r.now, r.benches)
    out.should contain("Dernières lignes du journal")
    out.should contain("jail x : création")
  end

  it "render : banc au repos dont le dernier passage a été remis → fin du journal" do
    text = <<-OUT
      @@NOW 10000
      @@BENCH papilip
      @@LOG 9000
      banc papilip : passage (2026-12-02T09:00:00Z)
      build de production en cours : essai remis au passage suivant
      @@SUMMARY 7200
      banc papilip : 2026-12-02T08:30:00Z
      == libreoffice-nox11 @ 533b363f5
      OK 15.1 editors/libreoffice@nox11
      @@STATUS
      @@END
      OUT
    r = Beryl::BenchReport.parse(text)
    b = r.benches.first
    b.log_mtime.should eq(9000)
    b.last_pass_unfinished?.should be_true
    out = Beryl::BenchReport.render("h", r.now, r.benches, location: Time::Location::UTC)
    out.should contain("Banc papilip — au repos, aucun échec")
    out.should contain("Dernier passage (1970-01-01 02:30) arrêté avant sa fin — journal /var/db/beryl/poudriere-bench/papilip/log :\n" \
                       "    banc papilip : passage (2026-12-02T09:00:00Z)\n" \
                       "    build de production en cours : essai remis au passage suivant\n")
    out.should contain("Résultats du dernier passage (1970-01-01 02:00)")
    JSON.parse(Beryl::BenchReport.to_json("h", r.now, r.benches))["benches"][0]["last_pass_unfinished"].as_bool.should be_true
  end

  it "render : banc au repos dont le dernier passage est allé au bout → rien de plus" do
    text = "@@NOW 100\n@@BENCH p\n@@LOG 90\nbranche b @ 1234567ab : essai (x)\nbanc p : fin (2026-12-02T09:40:00Z)\n" \
           "@@SUMMARY 90\nbanc p : x\n== b @ 1234567ab\nOK 15.1 www/y\n@@STATUS\n@@END\n"
    r = Beryl::BenchReport.parse(text)
    r.benches.first.last_pass_unfinished?.should be_false
    Beryl::BenchReport.render("h", r.now, r.benches).should_not contain("arrêté avant sa fin")
  end

  it "remote_script : un retour à la ligne après chaque fichier (dernière ligne sans \\n)" do
    s = Beryl::BenchReport.remote_script
    s.should contain("tail -n 5 \"$d/log\"; echo; }")
    s.should contain("cat \"$b/summary\"; echo; }")
    s.should contain("cat \"$d/summary\"; echo; }")
  end

  it "parse : journal sans \\n final (freebsd-update en cours) → passage en cours reconnu, ligne coupée" do
    # Sortie réelle (fondor, 14 déc. 2026) une fois le `echo` ajouté.
    progress = "Fetching 2063 patches." + (10..2060).step(10).map { |n| "...#{n}" }.join + ". done."
    text = "@@NOW 1797249500\n@@BENCH papilip\n@@LOG 1797249480\nInspecting system... done.\n#{progress}\n" \
           "Applying patches... \n@@RUNNING 1797249426\n@@SUMMARY 1797245000\nbanc papilip : x\n== b @ 1234567ab\nOK 15.1 www/y\n\n@@STATUS\n@@END\n"
    r = Beryl::BenchReport.parse(text)
    b = r.benches.first
    b.running?.should be_true
    b.last_pass_unfinished?.should be_false
    out = Beryl::BenchReport.render("h", r.now, r.benches)
    out.should contain("PASSAGE EN COURS")
    out.should_not contain("arrêté avant sa fin")
    out.should contain("    Applying patches...")
    out.lines.max_of(&.size).should be <= Beryl::BenchReport::LINE_MAX + 4
    out.should contain("…\n")
  end

  it "render : aucun banc" do
    Beryl::BenchReport.render("h", 0, [] of Beryl::BenchReport::Bench).should contain("Aucun banc trouvé")
  end

  it "to_json : bancs et testport en cours" do
    r = Beryl::BenchReport.parse(remote_text)
    j = JSON.parse(Beryl::BenchReport.to_json("h", r.now, r.benches))
    j["benches"][0]["name"].as_s.should eq("papilip")
    j["benches"][0]["testport"]["counters"]["built"].as_i.should eq(283)
    j["benches"][1]["testport"]?.should be_nil
  end
end
