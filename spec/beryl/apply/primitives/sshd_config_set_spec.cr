require "../../../spec_helper"
require "../../../support/fake_shell"
require "../../../support/apply_helpers"

describe Beryl::Apply::SshdConfigSet do
  it "pose la directive, valide et recharge sshd" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Applied)
    shell.writes.any? { |w| w.content.includes?("PermitRootLogin no") }.should be_true
    shell.ran?(/sshd -t/).should be_true
    shell.ran?(/service sshd reload/).should be_true
  end

  it "skip si la directive est déjà à la bonne valeur" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PermitRootLogin no\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Skipped)
    shell.writes.should be_empty
    shell.ran?(/service sshd reload/).should be_false
  end

  it "met à jour une directive existante en conservant les autres" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PasswordAuthentication no\nPermitRootLogin yes\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Applied)
    written = shell.writes.first.content
    written.should contain("PasswordAuthentication no")
    written.should contain("PermitRootLogin no")
    written.should_not contain("PermitRootLogin yes")
  end

  it "ajoute l'Include en tête du sshd_config s'il manque (sinon drop-in inerte)" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PermitRootLogin no\n") # directive déjà bonne
    shell.stub(/grep.*Include/, exit_code: 1)                       # Include ABSENT
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    # même directive déjà à la bonne valeur : l'ajout de l'Include force quand même l'application + reload.
    result.outcome.should eq(Beryl::Apply::Outcome::Applied)
    shell.ran?(%r{Include /etc/ssh/sshd_config\.d/\*\.conf}).should be_true
    shell.ran?(/service sshd reload/).should be_true
  end

  it "n'ajoute pas l'Include s'il est déjà présent (idempotent)" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "")
    shell.stub(/grep.*Include/, exit_code: 0) # Include présent
    prim("sshd-config-set").apply(
      shell, apply_params(%({key: X11Forwarding, value: "no"})), dry_run: false, context: ctx)
    # pas de réécriture du sshd_config principal (le prepend echo l'Include).
    shell.ran?(%r{Include /etc/ssh/sshd_config\.d/\*\.conf}).should be_false
  end

  it "retire la directive d'un drop-in beryl qui masque beryl.conf (10-beryl-bootstrap.conf)" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PermitRootLogin no\n")
    shell.stub(/for f in/, stdout: "/etc/ssh/sshd_config.d/10-beryl-bootstrap.conf\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Applied)
    result.message.should contain("retirée de /etc/ssh/sshd_config.d/10-beryl-bootstrap.conf")
    shell.ran?(/grep -viE .*PermitRootLogin.*10-beryl-bootstrap\.conf/).should be_true
    shell.ran?(/service sshd reload/).should be_true
  end

  it "échoue en nommant un drop-in étranger qui masque beryl.conf" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "")
    shell.stub(/for f in/, stdout: "/etc/ssh/sshd_config.d/00-local.conf\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: false, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Failed)
    result.message.should contain("00-local.conf")
    shell.writes.should be_empty
  end

  it "échoue si la valeur effective (sshd -T) diffère alors que beryl.conf est à jour" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PermitRootLogin no\n")
    shell.stub(/sshd -T/, stdout: "permitrootlogin prohibit-password\npasswordauthentication no\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: PermitRootLogin, value: "no"})), dry_run: true, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Failed)
    result.message.should contain("prohibit-password")
  end

  it "accepte une valeur effective complétée par sshd (ListenAddress → :22)" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "ListenAddress 100.64.0.5\n")
    shell.stub(/sshd -T/, stdout: "listenaddress 100.64.0.5:22\n")
    result = prim("sshd-config-set").apply(
      shell, apply_params(%({key: ListenAddress, value: "100.64.0.5"})), dry_run: true, context: ctx)
    result.outcome.should eq(Beryl::Apply::Outcome::Skipped)
  end

  it "ne lit sshd -T qu'une fois pour plusieurs clés du même sync" do
    shell = FakeShell.new
    shell.stub(/cat .*beryl\.conf/, stdout: "PermitRootLogin no\nX11Forwarding no\n")
    shell.stub(/sshd -T/, stdout: "permitrootlogin no\nx11forwarding no\n")
    context = ctx
    %w[PermitRootLogin X11Forwarding].each do |key|
      prim("sshd-config-set").apply(
        shell, apply_params(%({key: #{key}, value: "no"})), dry_run: false, context: context
      ).outcome.should eq(Beryl::Apply::Outcome::Skipped)
    end
    shell.commands.count(&.includes?("sshd -T")).should eq(1)
  end

  describe "directive répétable" do
    keys = "/etc/ssh/ssh_host_mldsa44_ed25519_key\n/etc/ssh/ssh_host_ed25519_key\n"
    params = %({key: HostKey, value_from_command: "liste-des-cles"})

    it "pose une occurrence par ligne rendue, à la place de l'ancienne valeur" do
      shell = FakeShell.new
      shell.stub(/liste-des-cles/, stdout: keys)
      shell.stub(/cat .*beryl\.conf/, stdout: "HostKey /etc/ssh/ssh_host_ed25519_key\nPermitRootLogin no\n")
      result = prim("sshd-config-set").apply(shell, apply_params(params), dry_run: false, context: ctx)
      result.outcome.should eq(Beryl::Apply::Outcome::Applied)
      shell.writes.first.content.should end_with(
        "HostKey /etc/ssh/ssh_host_mldsa44_ed25519_key\nHostKey /etc/ssh/ssh_host_ed25519_key\nPermitRootLogin no\n")
    end

    it "saute si toutes les occurrences sont en place, échoue s'il en manque une à sshd" do
      {keys.gsub("/etc", "hostkey /etc")         => Beryl::Apply::Outcome::Skipped,
       "hostkey /etc/ssh/ssh_host_ed25519_key\n" => Beryl::Apply::Outcome::Failed}.each do |effective, outcome|
        shell = FakeShell.new
        shell.stub(/liste-des-cles/, stdout: keys)
        shell.stub(/cat .*beryl\.conf/, stdout: keys.gsub("/etc", "HostKey /etc"))
        shell.stub(/sshd -T/, stdout: effective)
        prim("sshd-config-set").apply(shell, apply_params(params), dry_run: false, context: ctx).outcome.should eq(outcome)
      end
    end

    it "refuse plusieurs valeurs pour une directive qui n'en prend qu'une" do
      shell = FakeShell.new
      shell.stub(/liste-des-cles/, stdout: keys)
      result = prim("sshd-config-set").apply(
        shell, apply_params(%({key: Ciphers, value_from_command: "liste-des-cles"})), dry_run: false, context: ctx)
      result.outcome.should eq(Beryl::Apply::Outcome::Failed)
      shell.writes.should be_empty
    end
  end
end
