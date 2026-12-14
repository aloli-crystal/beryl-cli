require "../../../spec_helper"
require "../../../support/fake_shell"

private alias PT = Beryl::Apply::PoudriereTestport

private GIT  = "https://github.com/example/freebsd-ports.git"
private DIR  = "/var/db/beryl/poudriere-bench/contrib"
private CRON = "/usr/local/etc/cron.d/beryl-poudriere-bench-contrib"

private def params(extra = {} of String => String) : Hash(String, YAML::Any)
  base = {
    "base_branch" => "main",
    "jails"       => "14.4, 15.1",
    "name"        => "contrib",
    "ports_git"   => GIT,
    "schedule"    => "*/30 * * * *",
    "state"       => "present",
  }.merge(extra)
  base.transform_values { |v| YAML::Any.new(v) }
end

private def bench(jobs : Int32? = nil) : PT::Bench
  PT::Bench.new("contrib", GIT, "main", ["14.4", "15.1"], "amd64", jobs, "*/30 * * * *")
end

private def run(sh : FakeShell, p : Hash(String, YAML::Any), dry_run : Bool = false)
  PT.new.apply(sh, p, dry_run, Beryl::Apply::Context.new)
end

# Serveur sans passage en cours, branche de base présente sur le fork.
# `installed` : script et cron déjà posés, identiques à la fiche.
private def bench_shell(installed : Bool = false, jails : String = "") : FakeShell
  sh = FakeShell.new
  sh.stub(/test -f .*poudriere-bench\/contrib\/lock/, exit_code: 1)
  # Pas d'état à l'ancien emplacement (banc déjà migré ou neuf).
  sh.stub(/test -[df] .*poudriere-testport\/contrib/, exit_code: 1)
  sh.stub(/git ls-remote/, stdout: "4444444dddd\trefs/heads/main\n")
  sh.stub(/poudriere jail -l -q/, stdout: jails)
  if installed
    sh.stub(/cat .*contrib\/run\.sh/, stdout: PT.run_script(bench))
    sh.stub(/cat .*beryl-poudriere-bench-contrib/, stdout: PT.cron_entry(bench))
  end
  sh
end

describe PT do
  it "est enregistrée sous `poudriere-testport`" do
    Beryl::Apply::Primitive["poudriere-testport"]?.should_not be_nil
  end

  it "noms : tout porte le préfixe bench_<name>" do
    PT.tree_name("x").should eq("bench_x")
    PT.tree_dir("x").should eq("/usr/local/poudriere/ports/bench_x")
    PT.jail_name("x", "14.4", "amd64").should eq("bench_x_fbsd144amd64")
    PT.cron_path("x").should eq("/usr/local/etc/cron.d/beryl-poudriere-bench-x")
    PT.data_dirs("x", "bench_x_fbsd144amd64").should eq([
      "/usr/local/poudriere/data/packages/bench_x_fbsd144amd64-bench_x",
      "/usr/local/poudriere/data/logs/bulk/bench_x_fbsd144amd64-bench_x",
      "/usr/local/poudriere/data/logs/testport/bench_x_fbsd144amd64-bench_x",
    ])
  end

  it "own_jail? : ni la production, ni un banc au nom plus long" do
    PT.own_jail?("a", "bench_a_fbsd151amd64").should be_true
    PT.own_jail?("a", "bench_a_b_fbsd151amd64").should be_false
    PT.own_jail?("a", "fbsd151amd64").should be_false
  end

  it "split_list : chaîne à virgules ou liste YAML" do
    PT.split_list(YAML::Any.new(" 14.4, 15.1 ,,14.4")).should eq(["14.4", "15.1"])
    PT.split_list(YAML.parse("[a, b]")).should eq(["a", "b"])
    PT.split_list(nil).should eq([] of String)
  end

  describe "run_script" do
    it "ne nomme aucun port : il les déduit des branches du fork" do
      s = PT.run_script(bench(6))
      s.should contain("git clone -q --filter=blob:none --no-checkout \"$GIT\" \"$TREE\"")
      s.should contain("poudriere ports -c -p \"$PTNAME\" -m null -M \"$TREE\"")
      s.should contain("JAILS='14.4:bench_contrib_fbsd144amd64 15.1:bench_contrib_fbsd151amd64'")
      s.should contain("grep -vxF -e HEAD -e \"$BASE\"")
      s.should contain("merge-base \"origin/$BASE\" \"origin/$br\"")
      s.should contain("-V FLAVORS")
      s.should contain("cat-file -e \"$base:$p/Makefile\"")
      s.should contain("PORTSDIR=\"$TREE\" portlint $lflags")
      (s.index!("portlint $lflags") < s.index!("poudriere testport")).should be_true
      s.should contain("poudriere testport -j \"$j\" -p \"$PTNAME\" $JOBS -o \"$o\"")
      s.should contain("JOBS='-J 6'")
      s.should contain("MAX_PORTS=#{PT::MAX_PORTS}")
      s.should_not contain("libreoffice")
      s.should_not contain("-p default")
    end

    it "attend la fin d'un build de production, et n'écrit `done` qu'après l'essai" do
      s = PT.run_script(bench)
      (s.index!(".beryl-build-*.lock") < s.index!("git clone")).should be_true
      (s.index!("try_branch \"$br\"") < s.index!("echo \"$fp\" > \"$BD/done\"")).should be_true
      s.should contain("JOBS=''")
    end

    it "le banc cède : arrêt avant chaque testport si un build de production attend ; verrou d'avant le démarrage ignoré" do
      s = PT.run_script(bench)
      s.should contain("[ \"$(stat -f %m \"$l\")\" -lt \"$BOOT\" ] && continue")
      s.should contain("sed -E 's/^[^0-9]*([0-9]+).*/\\1/'")
      i = s.index!("banc arrêté avant testport $o sur $j")
      (i < s.index!("echo \"testport $o sur $j")).should be_true
      (s.index!("if production; then", i - 200) < i).should be_true
      # Démarrage : même test (plus de `ls` d'un verrou périmé qui bloquerait tout).
      s.should_not contain("if ls \"$DATA\"/packages/.beryl-build-*.lock")
    end

    it "archive les journaux de testport depuis logs/bulk/ (là où poudriere les écrit)" do
      s = PT.run_script(bench)
      s.should contain("cp \"$DATA/logs/bulk/$j-$PTNAME/latest/logs/\"*.log \"$BD/logs/$j/\"")
      s.should_not contain("logs/testport/$j")
      s.should contain("journaux poudriere de $o introuvables")
    end
  end

  it "cron_entry : passage planifié, un seul à la fois (lockf)" do
    c = PT.cron_entry(bench)
    c.should contain("*/30 * * * * root lockf -s -t 0 #{DIR}/lock /bin/sh -c '/bin/sh #{DIR}/run.sh > #{DIR}/log 2>&1'")
  end

  describe "state: present" do
    it "pose script et cron, puis lance un passage" do
      sh = bench_shell
      r = run(sh, params)
      r.outcome.should eq(Beryl::Apply::Outcome::Applied)
      sh.writes.map(&.path).should eq(["#{DIR}/run.sh", CRON])
      sh.ran?(/daemon -f lockf -s -t 0 #{DIR}\/lock/).should be_true
    end

    it "skip quand tout est déjà en place : le cron fait le reste" do
      sh = bench_shell(installed: true)
      run(sh, params).outcome.should eq(Beryl::Apply::Outcome::Skipped)
      sh.writes.should be_empty
      sh.ran?(/daemon -f/).should be_false
    end

    it "force : toutes les branches réessayées" do
      sh = bench_shell(installed: true)
      run(sh, params({"force" => "true"})).outcome.should eq(Beryl::Apply::Outcome::Applied)
      sh.ran?(/rm -f .*contrib'?\/branches\/\*\/done/).should be_true
      sh.ran?(/daemon -f/).should be_true
    end

    it "dry-run : rien n'est écrit ni lancé" do
      sh = bench_shell
      r = run(sh, params, dry_run: true)
      r.message.should contain("passage à lancer")
      sh.writes.should be_empty
      sh.ran?(/daemon -f/).should be_false
    end

    it "skip pendant un passage" do
      sh = bench_shell
      sh.stub(/test -f .*poudriere-bench\/contrib\/lock/)
      run(sh, params).outcome.should eq(Beryl::Apply::Outcome::Skipped)
      sh.writes.should be_empty
    end

    describe "migration depuis /var/db/beryl/poudriere-testport (0.7.34)" do
      it "hors passage : état déplacé AVANT l'écriture, script et cron réécrits, passage lancé" do
        sh = bench_shell(installed: true)
        sh.stub(/test -d .*poudriere-testport\/contrib/)
        sh.stub(/test -d .*poudriere-bench\/contrib/, exit_code: 1)
        res = run(sh, params)
        res.outcome.should eq(Beryl::Apply::Outcome::Applied)
        res.message.should contain("déplacé vers #{DIR}")
        sh.ran?(%r{mkdir -p /var/db/beryl/poudriere-bench && mv /var/db/beryl/poudriere-testport/contrib /var/db/beryl/poudriere-bench/contrib}).should be_true
        sh.ran?(%r{rmdir /var/db/beryl/poudriere-testport }).should be_true
        sh.writes.map(&.path).should contain("#{DIR}/run.sh")
        sh.writes.map(&.path).should contain(CRON)
        sh.ran?(/daemon -f/).should be_true
      end

      it "dry-run : déplacement annoncé, rien de déplacé ni d'écrit" do
        sh = bench_shell(installed: true)
        sh.stub(/test -d .*poudriere-testport\/contrib/)
        sh.stub(/test -d .*poudriere-bench\/contrib/, exit_code: 1)
        res = run(sh, params, dry_run: true)
        res.message.should contain("à déplacer vers #{DIR}")
        sh.ran?(/\bmv /).should be_false
        sh.writes.should be_empty
      end

      it "passage de l'ancien script en cours : rien n'est touché" do
        sh = bench_shell(installed: true)
        sh.stub(/test -d .*poudriere-testport\/contrib/)
        sh.stub(/test -f .*poudriere-testport\/contrib\/lock/)
        res = run(sh, params)
        res.outcome.should eq(Beryl::Apply::Outcome::Skipped)
        res.message.should contain("déplacé au sync suivant")
        sh.ran?(/\bmv /).should be_false
        sh.writes.should be_empty
      end

      it "ancien et nouveau dossiers présents : échec, rien d'écrasé" do
        sh = bench_shell(installed: true)
        sh.stub(/test -d .*poudriere-testport\/contrib/)
        res = run(sh, params)
        res.outcome.should eq(Beryl::Apply::Outcome::Failed)
        sh.ran?(/\bmv /).should be_false
        sh.writes.should be_empty
      end
    end

    it "échoue si la branche de base n'existe pas sur le fork" do
      sh = bench_shell
      sh.stub(/git ls-remote/, stdout: "")
      run(sh, params).outcome.should eq(Beryl::Apply::Outcome::Failed)
      sh.writes.should be_empty
    end

    it "retire les jails sorties de la liste, sans toucher la production" do
      jails = "fbsd151amd64 15.1 amd64\nbench_contrib_fbsd143amd64 14.3 amd64\nbench_contrib_fbsd151amd64 15.1 amd64\n"
      sh = bench_shell(installed: true, jails: jails)
      run(sh, params).outcome.should eq(Beryl::Apply::Outcome::Applied)
      sh.ran?(/poudriere jail -d -j bench_contrib_fbsd143amd64/).should be_true
      sh.ran?(/jail -d -j fbsd151amd64/).should be_false
      sh.ran?(/jail -d -j bench_contrib_fbsd151amd64/).should be_false
    end

    it "jails: maintained → mineures maintenues ; celles sorties de la liste retirées" do
      saved = PT.maintained_lookup
      PT.maintained_lookup = -> { ["14.4", "15.1"].as(Array(String)?) }
      begin
        jails = "bench_contrib_fbsd143amd64 14.3 amd64\nbench_contrib_fbsd151amd64 15.1 amd64\n"
        sh = bench_shell(installed: true, jails: jails)
        run(sh, params({"jails" => "maintained"})).outcome.should eq(Beryl::Apply::Outcome::Applied)
        sh.ran?(/poudriere jail -d -j bench_contrib_fbsd143amd64/).should be_true
        sh.ran?(/jail -d -j bench_contrib_fbsd151amd64/).should be_false
      ensure
        PT.maintained_lookup = saved
      end
    end

    it "jails: maintained, détection impossible → banc laissé tel quel" do
      saved = PT.maintained_lookup
      PT.maintained_lookup = -> { nil.as(Array(String)?) }
      begin
        sh = bench_shell(installed: true, jails: "bench_contrib_fbsd143amd64 14.3 amd64\n")
        r = run(sh, params({"jails" => "maintained"}))
        r.outcome.should eq(Beryl::Apply::Outcome::Skipped)
        r.message.should contain("indéterminables")
        sh.ran?(/jail -d/).should be_false
        sh.writes.should be_empty
      ensure
        PT.maintained_lookup = saved
      end
    end

    it "refuse un nom, une URL, une planification ou un état invalides" do
      expect_raises(Beryl::Apply::Primitive::PrimitiveError) { run(bench_shell, params({"name" => "../x"})) }
      expect_raises(Beryl::Apply::Primitive::PrimitiveError) { run(bench_shell, params({"ports_git" => "git@github.com:x/y"})) }
      expect_raises(Beryl::Apply::Primitive::PrimitiveError) { run(bench_shell, params({"schedule" => "* * * *"})) }
      expect_raises(Beryl::Apply::Primitive::PrimitiveError) { run(bench_shell, params({"schedule" => "* * * * *; rm"})) }
      expect_raises(Beryl::Apply::Primitive::PrimitiveError) { run(bench_shell, params({"state" => "gone"})) }
    end
  end

  describe "state: absent" do
    it "retire cron, arbre, clone, jails, dossiers et état du banc seulement" do
      sh = bench_shell(jails: "fbsd151amd64 15.1 amd64\nbench_contrib_fbsd144amd64 14.4 amd64\nbench_contrib_b_fbsd144amd64 14.4 amd64\n")
      sh.stub(/test -f .*beryl-poudriere-bench-contrib/)
      sh.stub(/poudriere ports -lq/, stdout: "default git+https x /usr/local/poudriere/ports/default\nbench_contrib null x /usr/local/poudriere/ports/bench_contrib\n")
      sh.stub(/ls -d/, stdout: "/usr/local/poudriere/data/packages/bench_contrib_fbsd151amd64-bench_contrib\n")
      sh.stub(/test -d /)
      r = run(sh, params({"state" => "absent"}))
      r.outcome.should eq(Beryl::Apply::Outcome::Applied)
      sh.ran?(/rm -f .*beryl-poudriere-bench-contrib/).should be_true
      sh.ran?(/poudriere ports -d -p bench_contrib$/).should be_true
      sh.ran?(/rm -rf .*poudriere\/ports\/bench_contrib/).should be_true
      sh.ran?(/poudriere jail -d -j bench_contrib_fbsd144amd64/).should be_true
      sh.ran?(/jail -d -j bench_contrib_b_/).should be_false
      sh.ran?(/jail -d -j fbsd151amd64/).should be_false
      sh.ran?(/ports -d -p default/).should be_false
      sh.ran?(/rm -rf .*bench_contrib_fbsd151amd64-bench_contrib/).should be_true
      sh.ran?(/rm -rf .*poudriere-bench\/contrib/).should be_true
    end

    it "skip quand il n'y a rien à retirer" do
      sh = bench_shell
      sh.stub(/test -[fd] /, exit_code: 1)
      run(sh, params({"state" => "absent"})).outcome.should eq(Beryl::Apply::Outcome::Skipped)
    end

    it "pendant un passage : cron retiré, le reste refusé" do
      sh = bench_shell
      sh.stub(/test -f .*beryl-poudriere-bench-contrib/)
      sh.stub(/test -f .*poudriere-bench\/contrib\/lock/)
      run(sh, params({"state" => "absent"})).outcome.should eq(Beryl::Apply::Outcome::Failed)
      sh.ran?(/rm -f .*beryl-poudriere-bench-contrib/).should be_true
      sh.ran?(/poudriere ports -d/).should be_false
    end
  end
end
