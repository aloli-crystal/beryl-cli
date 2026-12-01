require "../spec_helper"
require "../../src/beryl/bench_report"

private def remote_text : String
  <<-OUT
    @@NOW 10000
    @@BENCH papilip
    @@RUNNING 6400
    @@LOG 9990
    branche libreoffice-nox11 @ 3c3490ad4 : essai (2026-12-01T19:40:00Z)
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
    -\tbench_papilip\tbench_papilip_fbsd144amd64\t2026-12-01_19h40m00s\tparallel_build\t450\t0\t0\t120\t0\t0\t30\t300\t01:00:00\t/logs/testport/x
    -\tdefault\tfbsd151amd64\t2026-12-01_03h00m00s\tparallel_build\t10\t0\t0\t1\t0\t0\t0\t9\t00:10:00\t/logs/bulk/y
    @@END
    OUT
end

describe Beryl::BenchReport do
  it "remote_script : lecture seule des dossiers d'état, puis poudriere status" do
    s = Beryl::BenchReport.remote_script
    s.should contain("/var/db/beryl/poudriere-testport/*/")
    s.should contain("poudriere status -H -f -l")
    s.should_not contain("rm ")
  end

  it "parse : un banc par dossier, journal, résumé, builds de SON arbre seulement" do
    r = Beryl::BenchReport.parse(remote_text)
    r.now.should eq(10000)
    r.benches.map(&.name).should eq(["papilip", "autre"])
    p = r.benches.first
    p.running?.should be_true
    p.running_since.should eq(6400)
    p.log_tail.size.should eq(1)
    p.summary.size.should eq(4)
    p.failures.should eq(["ÉCHEC 15.1 misc/x"])
    p.builds.size.should eq(1)
    p.builds.first.jail.should eq("bench_papilip_fbsd144amd64")
    p.builds.first.built.should eq(120)
    r.benches.last.running?.should be_false
    r.benches.last.builds.should be_empty
  end

  it "exit_code : 1 seulement pour un banc AU REPOS avec des échecs" do
    r = Beryl::BenchReport.parse(remote_text)
    Beryl::BenchReport.exit_code(r.benches).should eq(0)
    r.benches.first.running_since = nil
    Beryl::BenchReport.exit_code(r.benches).should eq(1)
  end

  it "render : passage en cours, build poudriere, journal et résultats" do
    r = Beryl::BenchReport.parse(remote_text)
    out = Beryl::BenchReport.render("pkg.example.net", r.now, r.benches, Time::Location::UTC)
    out.should contain("Banc papilip — PASSAGE EN COURS depuis 1 h")
    out.should contain("poudriere : bench_papilip_fbsd144amd64 parallel_build · file 450 · construits 120")
    out.should contain("branche libreoffice-nox11 @ 3c3490ad4 : essai")
    out.should contain("== vieille @ 1111111aa")
    out.should contain("ÉCHEC 15.1 misc/x")
    out.should_not contain("banc papilip : 2026")
    out.should contain("Banc autre — au repos, aucun échec")
    out.should_not contain("fbsd151amd64 parallel_build")
  end

  it "render : aucun banc" do
    Beryl::BenchReport.render("h", 0, [] of Beryl::BenchReport::Bench).should contain("Aucun banc trouvé")
  end

  it "to_json : bancs sérialisés" do
    r = Beryl::BenchReport.parse(remote_text)
    j = JSON.parse(Beryl::BenchReport.to_json("h", r.now, r.benches))
    j["benches"][0]["name"].as_s.should eq("papilip")
    j["benches"][0]["builds"][0]["built"].as_i.should eq(120)
  end
end
