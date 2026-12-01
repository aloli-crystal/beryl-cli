require "../../spec_helper"
require "../../support/fake_shell"
require "../../support/apply_helpers"

private ADMIN  = "ssh-ed25519 AAAAadmin admin@poste"
private CI     = "ssh-ed25519 AAAAci ci@pkg"
private BACKUP = "ssh-ed25519 AAAAbackup deploy@hoth"
private PULL   = %(from="192.168.42.0/24",restrict )

private def step(name : String, yaml : String) : Beryl::Apply::Step
  Beryl::Apply::Step.new(name: name, params: apply_params(yaml))
end

private def recipe(name : String, steps : Array(Beryl::Apply::Step)) : Beryl::Apply::Recipe
  Beryl::Apply::Recipe.new(name: name, description: "", requires: [] of String,
    parameters: {} of String => YAML::Any, arguments: {} of String => YAML::Any,
    steps: steps, source_path: "<spec>")
end

private def deploy_shell(authorized : String) : FakeShell
  shell = FakeShell.new
  shell.stub(/getent passwd/, stdout: "/home/deploy")
  shell.stub(/cat .*authorized_keys/, stdout: authorized)
  shell.stub(%r{^test -d /etc/ssh/authorized_keys$}, exit_code: 1)
  shell
end

private USERS = recipe("users", [step("user-update-keys", %({user: deploy, keys: ["#{ADMIN}"]}))])
private DUMP  = recipe("mariadb-daily-dump", [step("authorized-keys-lines", %({user: deploy, prefix: '#{PULL}', keys: "#{BACKUP}"}))])

describe Beryl::Apply::AuthorizedKeys do
  describe ".assemble" do
    it "ensemble exact, puis les lignes à préfixe des recettes" do
      Beryl::Apply::AuthorizedKeys.assemble("vieille-ligne\n", [ADMIN, ADMIN], [{PULL, [BACKUP]}])
        .should eq("#{ADMIN}\n#{PULL}#{BACKUP}\n")
    end

    it "sans ensemble exact : lignes réelles gardées, celles du préfixe remplacées" do
      current = "#{ADMIN}\n#{PULL}ssh-ed25519 AAAAold old\n"
      Beryl::Apply::AuthorizedKeys.assemble(current, nil, [{PULL, [BACKUP]}])
        .should eq("#{ADMIN}\n#{PULL}#{BACKUP}\n")
    end

    it "aucune clé pour un préfixe : ses lignes sont retirées" do
      Beryl::Apply::AuthorizedKeys.assemble("#{ADMIN}\n#{PULL}#{BACKUP}\n", nil, [{PULL, [] of String}])
        .should eq("#{ADMIN}\n")
    end
  end

  describe "dans un passage (Executor)" do
    it "un seul fichier installé en fin de passage, avec la part de chaque auteur" do
      shell = deploy_shell("#{ADMIN}\n")
      report = Beryl::Apply::Executor.new(shell, false, ctx).run([USERS, DUMP])
      report.failed.should eq(0)
      writes = shell.writes.select(&.path.ends_with?("authorized_keys"))
      writes.size.should eq(1)
      writes.first.content.should eq("#{ADMIN}\n#{PULL}#{BACKUP}\n")
      report.entries.last.recipe.should eq(Beryl::Apply::Executor::FINALIZE)
    end

    it "fichier déjà à jour : rien n'est écrit, aucune ligne retirée puis remise" do
      shell = deploy_shell("#{ADMIN}\n#{PULL}#{BACKUP}\n")
      report = Beryl::Apply::Executor.new(shell, false, ctx).run([USERS, DUMP])
      report.applied.should eq(0)
      shell.writes.should be_empty
    end

    it "passage interrompu : authorized_keys laissé tel quel" do
      shell = deploy_shell("#{ADMIN}\n#{PULL}#{BACKUP}\n")
      shell.stub(/echec-voulu/, exit_code: 1)
      broken = recipe("cassee", [step("command", %({run: echec-voulu}))])
      report = Beryl::Apply::Executor.new(shell, false, ctx).run([USERS, broken, DUMP])
      report.failed.should eq(1)
      shell.writes.should be_empty
    end

    it "dry-run : la différence réelle, calculée sur le fichier assemblé" do
      shell = deploy_shell("#{ADMIN}\n#{CI}\n")
      report = Beryl::Apply::Executor.new(shell, true, ctx).run([USERS, DUMP])
      last = report.entries.last.result
      last.outcome.should eq(Beryl::Apply::Outcome::Applied)
      last.message.should contain("+1 / -1")
      last.message.should contain("retirées : ci@pkg")
      shell.writes.should be_empty
    end

    it "garde-fou : la clé de connexion de beryl n'est jamais retirée" do
      shell = deploy_shell("#{ADMIN}\n#{CI}\n")
      report = Beryl::Apply::Executor.new(shell, false, ctx([CI])).run([USERS])
      report.failed.should eq(1)
      shell.writes.should be_empty
    end
  end

  describe "authorized-keys-lines hors passage" do
    it "écrit tout de suite, sans toucher aux autres lignes" do
      shell = deploy_shell("#{ADMIN}\n")
      result = prim("authorized-keys-lines").apply(shell,
        apply_params(%({user: deploy, prefix: '#{PULL}', keys: ["#{BACKUP}"]})), dry_run: false, context: ctx)
      result.outcome.should eq(Beryl::Apply::Outcome::Applied)
      shell.writes.first.content.should eq("#{ADMIN}\n#{PULL}#{BACKUP}\n")
    end

    it "refuse un préfixe vide" do
      shell = deploy_shell("")
      prim("authorized-keys-lines").apply(shell, apply_params(%({user: deploy, prefix: " ", keys: x})),
        dry_run: false, context: ctx).outcome.should eq(Beryl::Apply::Outcome::Failed)
    end
  end
end
