require "../../spec_helper"
require "../../support/fake_shell"
require "../../../src/beryl/cli/portlint"

private BENCH_TREE = "/usr/local/poudriere/ports/bench_globex"

# Builder factice : arbre `bench_globex` connu, portlint installé.
private def builder : FakeShell
  shell = FakeShell.new
  shell.stub(/poudriere ports -lq/, stdout: "#{BENCH_TREE}\n")
  shell.stub(/command -v portlint/, stdout: "/usr/local/bin/portlint\n")
  shell
end

describe Beryl::CLI::Portlint do
  describe ".validate" do
    it "une origine valide, l'arbre par défaut" do
      Beryl::CLI::Portlint.validate("fondor", ["editors/libreoffice"], "default").should eq(["editors/libreoffice"])
    end

    it "plusieurs origines (liste à virgules), doublons retirés, ordre gardé" do
      origins = ["www/nginx-lite", "editors/libreoffice", "www/nginx-lite", "devel/p5-Test+More", "x11/py3.11_x"]
      Beryl::CLI::Portlint.validate("fondor", origins, "bench_globex")
        .should eq(["www/nginx-lite", "editors/libreoffice", "devel/p5-Test+More", "x11/py3.11_x"])
    end

    it "refus strict : une seule origine invalide fait tout refuser" do
      Beryl::CLI::Portlint.validate("fondor", ["editors/libreoffice", "libreoffice"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["Editors/libreoffice"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["editors/libre office"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["editors/../etc"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["editors/x;rm"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["a/b/c"], "default").should be_nil
    end

    it "arbre invalide refusé" do
      Beryl::CLI::Portlint.validate("fondor", ["editors/libreoffice"], "bench globex").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["editors/libreoffice"], "a/b").should be_nil
      Beryl::CLI::Portlint.validate("fondor", ["editors/libreoffice"], "x$(id)").should be_nil
    end

    it "hôte absent, liste d'hôtes, origine absente : refusés" do
      Beryl::CLI::Portlint.validate(nil, ["editors/libreoffice"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor,pkg", ["editors/libreoffice"], "default").should be_nil
      Beryl::CLI::Portlint.validate("fondor", [] of String, "default").should be_nil
    end
  end

  describe ".tree_command / .lint_command" do
    it "chemin de l'arbre lu dans poudriere ports -lq" do
      Beryl::CLI::Portlint.tree_command("bench_globex")
        .should eq("poudriere ports -lq 2>/dev/null | awk -v p=bench_globex '$1==p{print $NF}'")
    end

    it "portlint -C dans le dossier du port, PORTSDIR pointé sur l'arbre" do
      cmd = Beryl::CLI::Portlint.lint_command(BENCH_TREE, "editors/libreoffice", false)
      cmd.should contain("cd #{BENCH_TREE}/editors/libreoffice && PORTSDIR=#{BENCH_TREE} portlint -C 2>&1")
      cmd.should contain("test -d #{BENCH_TREE}/editors/libreoffice")
    end

    it "--new → portlint -A" do
      Beryl::CLI::Portlint.lint_command(BENCH_TREE, "editors/libreoffice", true).should contain("portlint -A 2>&1")
    end
  end

  describe ".show" do
    it "port propre : titre, sortie brute, OK, code 0, rien d'écrit" do
      shell = builder
      shell.stub(/portlint -C/, stdout: "looks fine.\n")
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor.example.net", "bench_globex", ["editors/libreoffice"], false, io)
      code.should eq(0)
      io.to_s.should eq("==> editors/libreoffice (arbre bench_globex)\nlooks fine.\nOK editors/libreoffice — portlint -C\n")
      shell.ran?(/PORTSDIR=#{BENCH_TREE} portlint -C/).should be_true
      shell.writes.should be_empty
    end

    it "erreur FATAL (code non nul) → ÉCHEC, code 1" do
      shell = builder
      shell.stub(/portlint -C/, exit_code: 1, stdout: "FATAL: Makefile: [12]: use a tab.\n1 fatal error and 0 warnings found.\n")
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor", "bench_globex", ["editors/libreoffice"], false, io)
      code.should eq(1)
      io.to_s.should contain("FATAL: Makefile: [12]: use a tab.\n1 fatal error and 0 warnings found.\n")
      io.to_s.should end_with("ÉCHEC editors/libreoffice — portlint -C (code 1)\n")
    end

    it "plusieurs origines : un bloc par origine, bilan, code 1 si l'une échoue" do
      shell = builder
      shell.stub(/editors\/libreoffice && .*portlint -A/, stdout: "0 fatal errors and 2 warnings found.\n")
      shell.stub(/www\/nginx-lite && .*portlint -A/, exit_code: 1, stdout: "1 fatal error and 0 warnings found.\n")
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor", "bench_globex", ["editors/libreoffice", "www/nginx-lite"], true, io)
      code.should eq(1)
      out = io.to_s
      out.should contain("==> editors/libreoffice (arbre bench_globex)\n0 fatal errors and 2 warnings found.\nOK editors/libreoffice — portlint -A\n")
      out.should contain("==> www/nginx-lite (arbre bench_globex)\n1 fatal error and 0 warnings found.\nÉCHEC www/nginx-lite — portlint -A (code 1)\n")
      out.should end_with("2 origines : 1 OK, 1 ÉCHEC\n")
      # Lecture de l'arbre, contrôle de portlint, puis un portlint par origine.
      shell.commands.size.should eq(4)
    end

    it "dossier du port absent → ÉCHEC clair, les autres origines passent quand même" do
      shell = builder
      shell.stub(/editors\/absent/, exit_code: 66, stdout: "@@NOPORT\n")
      shell.stub(/www\/nginx-lite && /, stdout: "looks fine.\n")
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor", "bench_globex", ["editors/absent", "www/nginx-lite"], false, io)
      code.should eq(1)
      io.to_s.should contain("dossier du port absent : #{BENCH_TREE}/editors/absent\nÉCHEC editors/absent — portlint -C (code 66)\n")
      io.to_s.should contain("OK www/nginx-lite — portlint -C\n")
      io.to_s.should_not contain("@@NOPORT")
    end

    it "arbre inconnu → code 2, portlint jamais lancé" do
      shell = FakeShell.new
      shell.stub(/poudriere ports -lq/, stdout: "")
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor", "bench_initech", ["editors/libreoffice"], false, io)
      code.should eq(2)
      shell.commands.size.should eq(1)
      io.to_s.should be_empty
    end

    it "portlint absent → code 2, aucun port examiné" do
      shell = FakeShell.new
      shell.stub(/poudriere ports -lq/, stdout: "#{BENCH_TREE}\n")
      shell.stub(/command -v portlint/, exit_code: 1)
      io = IO::Memory.new
      code = Beryl::CLI::Portlint.show(shell, "fondor", "bench_globex", ["editors/libreoffice"], false, io)
      code.should eq(2)
      shell.ran?(/portlint -C/).should be_false
      io.to_s.should be_empty
    end
  end

  describe ".run" do
    it "usage : hôte ou origine absents, origine ou arbre invalides, argument de trop → 2, avant toute connexion" do
      Beryl::CLI::Portlint.run("/nonexistent", [] of String).should eq(2)
      Beryl::CLI::Portlint.run("/nonexistent", ["fondor"]).should eq(2)
      Beryl::CLI::Portlint.run("/nonexistent", ["fondor", "libreoffice"]).should eq(2)
      Beryl::CLI::Portlint.run("/nonexistent", ["fondor", "editors/libreoffice", "--tree=a/b"]).should eq(2)
      Beryl::CLI::Portlint.run("/nonexistent", ["fondor", "editors/libreoffice", "www/nginx-lite"]).should eq(2)
      Beryl::CLI::Portlint.run("/nonexistent", ["fondor,pkg", "editors/libreoffice"]).should eq(2)
    end
  end
end
