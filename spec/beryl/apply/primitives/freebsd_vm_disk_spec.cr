require "../../../spec_helper"
require "../../../support/fake_shell"
require "../../../support/apply_helpers"

private PARAMS = <<-YAML
  path: /var/lib/freebsd-vm/disk.qcow2
  size: 100G
  release: "15.1"
  hostname: freebsd-vm
  user: admin
  key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest admin@laptop"
  mfsbsd_url: https://example.org/mfsbsd-se-15.1-RELEASE-amd64.iso
  mfsbsd_sha256: "#{"ab" * 32}"
  owner: freebsdvm:kvm
  memory: 4G
  cpus: "2"
  YAML

describe Beryl::Apply::FreebsdVmDisk do
  it "ne vaut que pour Linux" do
    prim("freebsd-vm-disk").systems.should eq([Beryl::Apply::LINUX])
  end

  it "skip si le disque existe déjà, sans rien écrire" do
    shell = FakeShell.new
    shell.stub(%r{test -e /var/lib/freebsd-vm/disk.qcow2}, exit_code: 0)
    r = prim("freebsd-vm-disk").apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Skipped)
    shell.writes.should be_empty
    shell.ran?(/bash/).should be_false
  end

  it "dry-run : annonce l'installation sans rien écrire ni lancer" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    r = prim("freebsd-vm-disk").apply(shell, apply_params(PARAMS), dry_run: true, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    r.message.should contain("dry-run")
    shell.writes.should be_empty
    shell.ran?(/bash/).should be_false
  end

  it "écrit le script d'installation et le pilote, lance le pilote puis les efface" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    r = prim("freebsd-vm-disk").apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    shell.writes.map(&.path).should eq([
      "/var/lib/freebsd-vm/disk.qcow2.install-pkgbase.sh",
      "/var/lib/freebsd-vm/disk.qcow2.install-driver.sh",
    ])
    shell.writes.map(&.mode).should eq(["0600", "0700"])
    shell.ran?(%r{bash /var/lib/freebsd-vm/disk.qcow2.install-driver.sh; rc=\$\?; rm -f }).should be_true
  end

  it "échec du pilote : failed avec la fin de sa sortie" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    shell.stub(/bash /, exit_code: 1, stderr: "mfsBSD ne répond pas en SSH après 300 s")
    r = prim("freebsd-vm-disk").apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    r.message.should contain("mfsBSD ne répond pas")
  end

  it "paramètres invalides : failed avant toute action" do
    shell = FakeShell.new
    params = apply_params(PARAMS.sub(%("#{"ab" * 32}"), "court"))
    r = prim("freebsd-vm-disk").apply(shell, params, dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    r.message.should contain("mfsbsd_sha256")
    shell.commands.should be_empty
  end
end
