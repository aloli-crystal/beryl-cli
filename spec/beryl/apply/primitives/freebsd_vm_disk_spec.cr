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
  mfsbsd_repo: initech/mfsbsd-se
  mfsbsd_version: "15"
  owner: freebsdvm:kvm
  memory: 4G
  cpus: "2"
  YAML

private IMAGE_URL = "https://example.org/mfsbsd-se-15.1-RELEASE-amd64.iso"
private RELEASES  = %([{"assets": [{"name": "mfsbsd-se-15.1-RELEASE-amd64.iso", "browser_download_url": "#{IMAGE_URL}", "digest": "sha256:#{"ab" * 32}"}]}])

# Primitive sans réseau : `body` tient lieu de réponse de GitHub.
private def vm_disk(body : String = RELEASES) : Beryl::Apply::FreebsdVmDisk
  Beryl::Apply::FreebsdVmDisk.new(->(_url : String) { body })
end

# Primitive qui ne doit pas interroger GitHub.
private def vm_disk_offline : Beryl::Apply::FreebsdVmDisk
  Beryl::Apply::FreebsdVmDisk.new(->(url : String) : String { raise "requête inattendue : #{url}" })
end

describe Beryl::Apply::FreebsdVmDisk do
  it "vaut pour Linux (QEMU) et FreeBSD (bhyve)" do
    prim("freebsd-vm-disk").systems.should eq([Beryl::Apply::FREEBSD, Beryl::Apply::LINUX])
  end

  it "hôte FreeBSD : pilote bhyve lancé par sh, réseau fixe requis" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    params = apply_params(PARAMS.sub("/var/lib/freebsd-vm/disk.qcow2", "/vm/bsd1/disk.img").sub("freebsdvm:kvm", "root:wheel") +
                          %(\nbridge: bridge0\naddress: 10.100.0.2/24\ngateway: 10.100.0.1\nnameservers: "213.186.33.99"\n))
    r = vm_disk.apply(shell, params, dry_run: false, context: ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    shell.writes.last.content.should contain("bhyveload")
    shell.ran?(%r{\Ash /vm/bsd1/disk.img.install-driver.sh; rc=\$\?}).should be_true
  end

  it "hôte FreeBSD sans address : failed" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    expect_raises(Exception, /address/) do
      vm_disk.apply(shell, apply_params(PARAMS + "\nbridge: bridge0\n"), dry_run: false, context: ctx)
    end
  end

  it "skip si le disque existe déjà, sans rien écrire" do
    shell = FakeShell.new
    shell.stub(%r{test -e /var/lib/freebsd-vm/disk.qcow2}, exit_code: 0)
    r = vm_disk_offline.apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Skipped)
    shell.writes.should be_empty
    shell.ran?(/bash/).should be_false
  end

  it "dry-run : annonce l'installation sans rien écrire ni lancer" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    r = vm_disk.apply(shell, apply_params(PARAMS), dry_run: true, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    r.message.should contain("dry-run")
    shell.writes.should be_empty
    shell.ran?(/bash/).should be_false
  end

  it "écrit le script d'installation et le pilote, lance le pilote puis les efface" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    r = vm_disk.apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Applied)
    shell.writes.map(&.path).should eq([
      "/var/lib/freebsd-vm/disk.qcow2.install-pkgbase.sh",
      "/var/lib/freebsd-vm/disk.qcow2.install-driver.sh",
    ])
    shell.writes.map(&.mode).should eq(["0600", "0700"])
    shell.writes.last.content.should contain(IMAGE_URL)
    shell.writes.last.content.should contain("ab" * 32)
    shell.ran?(%r{bash /var/lib/freebsd-vm/disk.qcow2.install-driver.sh; rc=\$\?; rm -f }).should be_true
  end

  it "échec du pilote : failed avec la fin de sa sortie" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    shell.stub(/bash /, exit_code: 1, stderr: "mfsBSD ne répond pas en SSH après 300 s")
    r = vm_disk.apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    r.message.should contain("mfsBSD ne répond pas")
  end

  it "image introuvable : failed, rien d'écrit ni de lancé" do
    shell = FakeShell.new
    shell.stub(/test -e/, exit_code: 1)
    r = vm_disk("[]").apply(shell, apply_params(PARAMS), dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    r.message.should contain("initech/mfsbsd-se")
    shell.writes.should be_empty
    shell.ran?(/bash/).should be_false
  end

  it "paramètres invalides : failed avant toute action" do
    shell = FakeShell.new
    params = apply_params(PARAMS.sub("size: 100G", "size: beaucoup"))
    r = vm_disk_offline.apply(shell, params, dry_run: false, context: linux_ctx)
    r.outcome.should eq(Beryl::Apply::Outcome::Failed)
    r.message.should contain("size")
    shell.commands.should be_empty
  end
end
