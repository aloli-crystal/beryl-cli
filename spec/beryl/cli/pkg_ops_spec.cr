require "file_utils"
require "../../spec_helper"
require "../../../src/beryl/cli/pkg_ops"

# Joue `script` avec sh et un faux `pkg` en tête du PATH : `pkg rquery -a`
# rend `remote`, `pkg query '%n %R'` rend `installed` (« nom dépôt »), et
# `pkg upgrade` affiche ses arguments. `remote` : « nom dépôt ». Renvoie la sortie.
private def run_with_fake_pkg(script : String, remote : Array(String), installed : Array(String)) : String
  dir = File.tempname("beryl-fake-pkg")
  Dir.mkdir_p(dir)
  File.write(File.join(dir, "remote"), remote.join("\n") + "\n")
  File.write(File.join(dir, "installed"), installed.join("\n") + "\n")
  pkg = File.join(dir, "pkg")
  File.write(pkg, <<-SH)
    #!/bin/sh
    case "$1" in
      update) exit 0 ;;
      rquery) cat "#{dir}/remote" ;;
      query) cat "#{dir}/installed" ;;
      upgrade) shift; echo "UPGRADE $*" ;;
    esac
    SH
  File.chmod(pkg, 0o755)
  buf = IO::Memory.new
  Process.run("sh", ["-c", script], env: {"PATH" => "#{dir}:#{ENV["PATH"]}"}, output: buf, error: buf)
  buf.to_s
ensure
  FileUtils.rm_rf(dir) if dir
end

describe Beryl::CLI::Upgrade do
  describe ".software_cmd" do
    it "un pkg upgrade -r par dépôt d'origine, hors dépôt de base, paquets disponibles seulement" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(false),
        remote: ["FreeBSD-kernel-generic FreeBSD-base", "FreeBSD-runtime FreeBSD-base", "expat FreeBSD-ports",
                 "gmp FreeBSD-ports", "gmp aloli", "nginx-lite quimeo", "partiduo-app aloli"],
        installed: ["FreeBSD-kernel-generic FreeBSD-base", "FreeBSD-runtime FreeBSD-base",
                    "expat FreeBSD-ports", "gmp aloli", "nginx-lite quimeo", "partiduo-app aloli",
                    "outil-local unknown-repository"])
      res.should eq("UPGRADE -r FreeBSD-ports -n expat\nUPGRADE -r aloli -n gmp partiduo-app\nUPGRADE -r quimeo -n nginx-lite\n")
    end

    it "absent de son dépôt d'origine mais présent ailleurs : sans -r" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(false),
        remote: ["curl aloli", "expat FreeBSD-ports"], installed: ["curl FreeBSD-ports", "expat FreeBSD-ports"])
      res.should eq("UPGRADE -n curl\nUPGRADE -r FreeBSD-ports -n expat\n")
    end

    it "en --apply, mêmes listes avec -y" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(true),
        remote: ["FreeBSD-runtime FreeBSD-base", "expat FreeBSD-ports"],
        installed: ["FreeBSD-runtime FreeBSD-base", "expat FreeBSD-ports"])
      res.should eq("UPGRADE -r FreeBSD-ports -y expat\n")
    end

    it "jamais de `pkg upgrade` nu (qui toucherait le noyau) quand aucun paquet logiciel" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(false),
        remote: ["FreeBSD-runtime FreeBSD-base"], installed: ["FreeBSD-runtime FreeBSD-base"])
      res.should_not contain("UPGRADE")
      res.should contain("aucun paquet logiciel")
    end

    it "liste fermée (--recipes) : ces paquets seulement, installés, par dépôt" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(false, ["nginx-lite", "monit", "absent"]),
        remote: ["expat FreeBSD-ports", "monit FreeBSD-ports", "nginx-lite quimeo", "absent FreeBSD-ports"],
        installed: ["expat FreeBSD-ports", "monit FreeBSD-ports", "nginx-lite quimeo"])
      res.should eq("UPGRADE -r FreeBSD-ports -n monit\nUPGRADE -r quimeo -n nginx-lite\n")
    end

    it "paquets nommés : eux seuls" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(false, ["git-lite"], require_all: true),
        remote: ["curl FreeBSD-ports", "git-lite FreeBSD-ports"],
        installed: ["curl FreeBSD-ports", "git-lite FreeBSD-ports"])
      res.should eq("UPGRADE -r FreeBSD-ports -n git-lite\n")
    end

    it "paquet nommé introuvable (absent, système de base) : RIEN n'est mis à jour" do
      res = run_with_fake_pkg(Beryl::CLI::Upgrade.software_cmd(true, ["git-lite", "absent", "FreeBSD-runtime"], require_all: true),
        remote: ["FreeBSD-runtime FreeBSD-base", "git-lite FreeBSD-ports"],
        installed: ["FreeBSD-runtime FreeBSD-base", "git-lite FreeBSD-ports"])
      res.should contain("paquet(s) introuvable(s) : absent FreeBSD-runtime")
      res.should_not contain("UPGRADE")
    end

    it "trace : même plan, avec la trace du solveur (dry-run seulement)" do
      Beryl::CLI::Upgrade.software_cmd(false, trace: true).should contain(%(pkg -dddd upgrade -r "$repo" -n "$@"))
      Beryl::CLI::Upgrade.software_cmd(true, trace: true).should_not contain("-dddd")
    end
  end

  describe ".select_packages" do
    it "rien de nommé : tous (nil), ou ceux des recettes avec --recipes" do
      Beryl::CLI::Upgrade.select_packages([] of String, nil).should eq({nil, [] of String})
      Beryl::CLI::Upgrade.select_packages([] of String, ["monit"]).should eq({["monit"], [] of String})
    end

    it "paquets nommés : eux seuls ; hors des recettes avec --recipes → refusés, jamais écartés" do
      Beryl::CLI::Upgrade.select_packages(["git-lite"], nil).should eq({["git-lite"], [] of String})
      Beryl::CLI::Upgrade.select_packages(["git-lite", "curl"], ["curl", "monit"]).should eq({["git-lite", "curl"], ["git-lite"]})
    end
  end

  describe ".refused_note?" do
    it "paquets introuvables ou hors des recettes" do
      Beryl::CLI::Upgrade.refused_note?("paquet(s) introuvable(s) : x (…)").should be_true
      Beryl::CLI::Upgrade.refused_note?(Beryl::CLI::Upgrade.outside_recipes(["x"])).should be_true
      Beryl::CLI::Upgrade.refused_note?("SSH KO : timeout").should be_false
    end
  end

  describe ".new_packages" do
    it "seulement la section des nouveaux paquets" do
      output = <<-OUT
        New packages to be INSTALLED:
        \tmpfr: 4.2.2,1 [aloli]

        Installed packages to be UPGRADED:
        \tpartiduo-app-devel: 0.1.28_4 -> 0.1.28_5 [aloli]

        Number of packages to be installed: 1
        OUT
      Beryl::CLI::Upgrade.new_packages(output).should eq(["mpfr"])
      Beryl::CLI::Upgrade.new_packages("Your packages are up to date.\n").should be_empty
    end
  end

  describe ".solver_trace" do
    it "les lignes DBG qui nomment un nouveau paquet : solveur d'abord, sans SQL ni doublon" do
      output = <<-OUT
        DBG(1)[45816]> (config) pkg initialized
        DBG(4)[45816]> (universe) add new provide mpfr-4.2.2,1(r) for require libmpfr.so.6
        DBG(4)[45816]> (db) running: 'SELECT origin FROM packages WHERE p.name = 'mpfr''
        DBG(4)[45816]> (solver) Add require rule: partiduo-app-devel-0.1.28_5(r) wants mpfr
        DBG(4)[45816]> (solver) Add require rule: partiduo-app-devel-0.1.28_5(r) wants mpfr
        DBG(4)[45816]> (universe) Processing deps for py312-gmpy2-mpfr
        DBG(4)[45816]> (universe) process_shlibs: looking for providers of libmpfr.so.6 for x
        Checking integrity... done (0 conflicting)
        OUT
      Beryl::CLI::Upgrade.solver_trace(output, ["mpfr"]).should eq([
        "(solver) Add require rule: partiduo-app-devel-0.1.28_5(r) wants mpfr",
        "(universe) add new provide mpfr-4.2.2,1(r) for require libmpfr.so.6",
      ])
      Beryl::CLI::Upgrade.solver_trace(output, [] of String).should be_empty
    end

    it "au plus TRACE_MAX lignes, puis le décompte du reste" do
      output = (1..45).map { |i| "DBG(4)[1]> rule #{i}: x wants mpfr" }.join("\n")
      lines = Beryl::CLI::Upgrade.solver_trace(output, ["mpfr"])
      lines.size.should eq(Beryl::CLI::Upgrade::TRACE_MAX + 1)
      lines.last.should eq("… 5 ligne(s) de plus")
    end
  end

  describe ".fleet_block (trace)" do
    it "trace du solveur sous les mises à jour" do
      st = Beryl::CLI::Upgrade::HostState.new("a.example.net", true, "à jour", ["mpfr: 4.2.2,1 [aloli]"],
        trace: ["(solver) Add require rule: x(r) wants mpfr"])
      Beryl::CLI::Upgrade.fleet_block(st).should eq(
        "a.example.net\n\tmpfr: 4.2.2,1 [aloli]\n\ttrace du solveur (nouveaux paquets) :\n\t\t(solver) Add require rule: x(r) wants mpfr")
    end
  end

  describe ".pending_count" do
    it "compte les paquets annoncés par pkg" do
      sample = "Installed packages to be UPGRADED:\n\tFreeBSD-runtime: 15.1p4 -> 15.1p5 [FreeBSD-base]\n\n" \
               "Number of packages to be upgraded: 7\n\n65 MiB to be downloaded.\n"
      Beryl::CLI::Upgrade.pending_count(sample).should eq(7)
    end

    it "0 quand tout est à jour" do
      Beryl::CLI::Upgrade.pending_count("Your packages are up to date.\n").should eq(0)
    end
  end
end

# Joue `services_cmd` avec de faux `pkg` (dépendances inverses, fichiers) et
# `service` (activés, état). `rdeps` : paquet → paquets qui en dépendent ;
# `files` : paquet → fichiers installés ; `enabled` : services activés ;
# `status` : service → {code, réponse} de `service <s> status` (absent : un
# démon qui tourne).
private def services_with_fakes(pkgs : Array(String), rdeps : Hash(String, Array(String)),
                                files : Hash(String, Array(String)), enabled : Array(String),
                                status : Hash(String, {Int32, String}) = {} of String => {Int32, String}) : Array(String)
  dir = File.tempname("beryl-fake-svc")
  Dir.mkdir_p(dir)
  rdeps.each { |p, l| File.write(File.join(dir, "rdeps-#{p}"), l.join("\n") + "\n") }
  files.each { |p, l| File.write(File.join(dir, "files-#{p}"), l.join("\n") + "\n") }
  status.each { |svc, (code, text)| File.write(File.join(dir, "status-#{svc}"), "#{code}\n#{text}\n") }
  File.write(File.join(dir, "pkg"), <<-SH)
    #!/bin/sh
    # pkg query %rn <p> | pkg query %Fp <p>
    case "$2" in
      %rn) cat "#{dir}/rdeps-$3" 2>/dev/null ;;
      %Fp) cat "#{dir}/files-$3" 2>/dev/null ;;
    esac
    SH
  File.write(File.join(dir, "service"), <<-SH)
    #!/bin/sh
    if [ "$2" = status ]; then
      f="#{dir}/status-$1"
      [ -f "$f" ] || { echo "$1 is running as pid 42."; exit 0; }
      tail -n +2 "$f"; exit "$(head -1 "$f")"
    fi
    case " #{enabled.join(" ")} " in *" $1 "*) exit 0 ;; esac
    exit 1
    SH
  File.chmod(File.join(dir, "pkg"), 0o755)
  File.chmod(File.join(dir, "service"), 0o755)
  buf = IO::Memory.new
  Process.run("sh", ["-c", Beryl::CLI::Upgrade.services_cmd(pkgs)], env: {"PATH" => "#{dir}:#{ENV["PATH"]}"}, output: buf, error: buf)
  buf.to_s.lines.map(&.strip).reject(&.empty?)
ensure
  FileUtils.rm_rf(dir) if dir
end

describe "Beryl::CLI::Upgrade, services touchés" do
  it "relève les paquets mis à jour et réinstallés, pas les nouveaux" do
    out_loulou = <<-OUT
      The following 15 package(s) will be affected (of 0 checked):

      New packages to be INSTALLED:
      \tage: 1.3.2_2 [aloli]

      Installed packages to be UPGRADED:
      \tacme.sh: 3.1.3_1 -> 3.1.6 [FreeBSD-ports]
      \texpat: 2.8.2 -> 2.8.4 [FreeBSD-ports] (vulnerable!)
      \tnginx: 1.30.4,3 -> 1.30.5_2,3 [FreeBSD-ports]

      Installed packages to be REINSTALLED:
      \tnginx-lite-1.30.5_2,3 [quimeo] (options changed)

      Number of packages to be upgraded: 3
      OUT
    Beryl::CLI::Upgrade.changed_packages(out_loulou).should eq(%w[acme.sh expat nginx nginx-lite])
  end

  it "aucun paquet modifié quand tout est à jour" do
    Beryl::CLI::Upgrade.changed_packages("Your packages are up to date.\n").should be_empty
  end

  it "suit les dépendances inverses jusqu'aux services ACTIVÉS (expat → nginx-lite → nginx)" do
    services_with_fakes(
      %w[expat],
      rdeps: {"expat" => %w[nginx-lite git], "nginx-lite" => [] of String, "git" => [] of String},
      files: {"nginx-lite" => %w[/usr/local/sbin/nginx /usr/local/etc/rc.d/nginx],
              "git"        => %w[/usr/local/bin/git]},
      enabled: %w[nginx],
    ).should eq(%w[nginx])
  end

  it "écarte un service présent mais NON activé, et ne boucle pas sur un cycle" do
    services_with_fakes(
      %w[a],
      rdeps: {"a" => %w[b], "b" => %w[a]},
      files: {"a" => %w[/usr/local/etc/rc.d/monit], "b" => %w[/usr/local/etc/rc.d/postgresql]},
      enabled: %w[postgresql],
    ).should eq(%w[postgresql])
  end

  it "marque « ! » les services sans démon en cours (clevis_zfs, démon arrêté), garde pg_ctl" do
    services_with_fakes(
      %w[lib],
      rdeps: {"lib" => %w[clevis-zfs postgresql18-server nginx]},
      files: {"clevis-zfs"          => %w[/usr/local/etc/rc.d/clevis_zfs],
              "postgresql18-server" => %w[/usr/local/etc/rc.d/postgresql],
              "nginx"               => %w[/usr/local/etc/rc.d/nginx]},
      enabled: %w[clevis_zfs nginx postgresql],
      status: {"clevis_zfs" => {0, "clevis_zfs: zdata keystatus=available"},
               "nginx"      => {1, "nginx is not running."},
               "postgresql" => {0, "pg_ctl: server is running (PID: 7)"}},
    ).should eq(["! clevis_zfs", "! nginx", "postgresql"])
  end

  it "split_services : démons à relancer, puis services signalés" do
    daemons, idle = Beryl::CLI::Upgrade.split_services("monit\n! clevis_zfs\nnginx\n\n")
    daemons.should eq(["monit", "nginx"])
    idle.should eq(["clevis_zfs"])
  end
end

describe "Beryl::CLI::Upgrade (audit et tableau de flotte)" do
  it "audit : base rafraîchie (-F) sauf sur un host protégé" do
    Beryl::CLI::Upgrade.audit_cmd(true).should eq("pkg audit -F -q")
    Beryl::CLI::Upgrade.audit_cmd(false).should eq("pkg audit -q")
  end

  it "vulnerable_packages : « nom-version » seulement, diagnostics ignorés" do
    output = "vulnxml file up-to-date\ncurl-8.5.0\nexpat-2.6.0_1\ncurl-8.5.0\n\n"
    Beryl::CLI::Upgrade.vulnerable_packages(output).should eq(%w[curl-8.5.0 expat-2.6.0_1])
    Beryl::CLI::Upgrade.vulnerable_packages("").should be_empty
  end

  it "audit_alert : nil sans vulnérabilité, sinon serveur + paquets" do
    Beryl::CLI::Upgrade.audit_alert({"a.example.net" => [] of String}).should be_nil
    alert = Beryl::CLI::Upgrade.audit_alert({"a.example.net" => %w[curl-8.5.0 expat-2.6.0], "b.example.net" => [] of String}).not_nil!
    alert.should contain("ALERTE SÉCURITÉ")
    alert.should contain("  a.example.net : curl-8.5.0, expat-2.6.0")
    alert.should_not contain("b.example.net")
  end

  it "pending_lines : lignes de mise à jour au format de pkg, toutes sections" do
    output = <<-OUT
      Checking integrity... done (0 conflicting)
      The following 3 package(s) will be affected (of 0 checked):

      New packages to be INSTALLED:
      \tlibffi: 3.4.6 [FreeBSD-ports]

      Installed packages to be UPGRADED:
      \tpartiduo-connect-devel: 0.1.46 -> 0.1.47 [aloli]
      \tpython312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports]

      Number of packages to be upgraded: 2
      OUT
    Beryl::CLI::Upgrade.pending_lines(output).should eq([
      "libffi: 3.4.6 [FreeBSD-ports]",
      "partiduo-connect-devel: 0.1.46 -> 0.1.47 [aloli]",
      "python312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports]",
    ])
    Beryl::CLI::Upgrade.pending_lines("Your packages are up to date.\n").should be_empty
  end

  it "fleet_output : FQDN puis lignes pkg indentées, (vulnerable!) en fin de ligne" do
    states = [
      Beryl::CLI::Upgrade::HostState.new("shingouz.example.net", true, "pas encore installé"),
      Beryl::CLI::Upgrade::HostState.new("loulou.example.net", true, "à jour",
        ["partiduo-connect-devel: 0.1.46 -> 0.1.47 [aloli]", "python312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports]"],
        %w[python312-3.12.14_1]),
      Beryl::CLI::Upgrade::HostState.new("tika.example.net", true, "à jour"),
      Beryl::CLI::Upgrade::HostState.new("qwerty.example.net", false, "SSH KO : timeout", vulns: nil),
    ]
    Beryl::CLI::Upgrade.fleet_output(states).should eq(<<-OUT.chomp)
      shingouz.example.net : pas encore installé

      loulou.example.net
      \tpartiduo-connect-devel: 0.1.46 -> 0.1.47 [aloli]
      \tpython312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports] (vulnerable!)

      tika.example.net : à jour

      qwerty.example.net : SSH KO : timeout
      OUT
  end

  it "fleet_block : vulnérable sans mise à jour disponible, audit impossible signalés" do
    st = Beryl::CLI::Upgrade::HostState.new("a.example.net", true, "à jour", vulns: %w[curl-8.5.0])
    Beryl::CLI::Upgrade.fleet_block(st).should eq("a.example.net\n\tcurl-8.5.0 (vulnerable!) — pas de mise à jour disponible")
    st = Beryl::CLI::Upgrade::HostState.new("b.example.net", true, "à jour", vulns: nil)
    Beryl::CLI::Upgrade.fleet_block(st).should eq("b.example.net\n\tpkg audit impossible")
  end

  it "fleet_block : faille acceptée affichée à part, sans (vulnerable!)" do
    note = "openssl111-1.1.1w_5 : faille acceptée jusqu'au 2027-05-31 — fin de vie"
    st = Beryl::CLI::Upgrade::HostState.new("a.example.net", true, "à jour", vulns: [] of String, accepted: [note])
    Beryl::CLI::Upgrade.fleet_block(st).should eq("a.example.net\n\tℹ #{note}")
    Beryl::CLI::Upgrade.fleet_hint([st]).should be_nil
  end

  it "accepted_block : rien sans acceptation, sinon un bloc par host" do
    Beryl::CLI::Upgrade.accepted_block("a.example.net", [] of String).should be_nil
    Beryl::CLI::Upgrade.accepted_block("a.example.net", ["x"]).should eq("\n  ℹ Failles acceptées (`vuln_accepted`) — a.example.net :\n    x")
  end
end

describe "Beryl::CLI::Upgrade.fleet_hint" do
  it "nil quand tout est à jour (ou pas encore installé)" do
    states = [
      Beryl::CLI::Upgrade::HostState.new("a", true, "à jour"),
      Beryl::CLI::Upgrade::HostState.new("b", true, "pas encore installé"),
    ]
    Beryl::CLI::Upgrade.fleet_hint(states).should be_nil
  end

  it "décompte des seules actions à faire + commandes" do
    states = [
      Beryl::CLI::Upgrade::HostState.new("a", true, "à jour", ["python312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports]"], %w[python312-3.12.14_1]),
      Beryl::CLI::Upgrade::HostState.new("b", false, "SSH KO : timeout", vulns: nil),
      Beryl::CLI::Upgrade::HostState.new("c", true, "à jour"),
    ]
    hint = Beryl::CLI::Upgrade.fleet_hint(states).not_nil!
    hint.should start_with("→ 1 avec mises à jour · 1 avec paquets vulnérables · 1 injoignable(s) : ")
    hint.should contain("beryl upgrade <portée> --apply")
  end
end

describe "Beryl::CLI::Upgrade.progress_note" do
  it "résume chaque serveur examiné : à jour, en attente, injoignable" do
    hs = Beryl::CLI::Upgrade::HostState
    Beryl::CLI::Upgrade.progress_note(hs.new("a", true, "à jour", vulns: [] of String)).should eq("a : à jour")
    Beryl::CLI::Upgrade.progress_note(
      hs.new("b", true, "à jour", ["python312: 3.12.14_1 -> 3.12.15 [FreeBSD-ports]"], %w[python312-3.12.14_1])
    ).should eq("b : 1 mise(s) à jour, 1 vulnérable(s)")
    Beryl::CLI::Upgrade.progress_note(hs.new("c", false, "SSH KO : timeout", vulns: nil)).should eq("c : SSH KO : timeout")
  end
end
