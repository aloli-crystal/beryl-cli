require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/os_install"

private SN = "ns1.ip-1-2-3.eu"

# Configuration jetable : `ren` (Linux chez OVH, zroot en miroir), sa clé
# publique, et `bsd` (FreeBSD, jamais effacé). Sans `inventory.ipv4` :
# aucune vérification DNS.
private def with_os_config(&)
  root = File.join(Dir.tempdir, "beryl-os-install-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "id_admin.pub"), "ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(root, "initech", "initech.example.domain.yml"),
    "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "ren.host.yml"), <<-YAML)
    provider: ovh
    os: linux
    identity_file: #{File.join(root, "id_admin")}
    ovh:
      service_name: #{SN}
    linux:
      zfs:
        zroot:
          boot: true
          raid: 1
          disks: [/dev/nvme0n1, /dev/nvme1n1]
    YAML
  File.write(File.join(dom, "bsd.host.yml"), "provider: ovh\novh:\n  service_name: ns2.eu\n")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# OVH factice : catalogue, réinstallation (tâche 42), étapes, tâche finie
# dans l'état `task_status`.
private def os_transport(task_status : String) : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /install\/compatibleTemplates$/, status: 200, body: %({"ovh":["debian13_64","debian12_64"]}))
  t.stub("POST", /\/reinstall$/, status: 200, body: %({"taskId":42,"function":"reinstallServer","status":"init"}))
  t.stub("GET", /install\/status$/, status: 200, body: %({"progress":[{"comment":"Deploying image","status":"doing"}]}))
  t.stub("GET", /\/task\/42$/, status: 200, body: %({"taskId":42,"function":"reinstallServer","status":"#{task_status}"}))
  t
end

private def os_fresh(t : FakeOvhTransport) : Beryl::CLI::AdapterScope::Fresh
  ->(_registered : Beryl::Adapter::Abstract) do
    a = Beryl::Adapter::Ovh.new
    a.client = build_fake_ovh_client(t)
    a.as(Beryl::Adapter::Abstract)
  end
end

private def os_run(root : String, t : FakeOvhTransport, args : Array(String), answer : String = "") : Int32
  Beryl::CLI::OsInstall.run(root, args, IO::Memory.new(answer), fresh: os_fresh(t), poll: 0.seconds)
end

describe Beryl::CLI::OsInstall do
  describe ".refusal" do
    ok = ["debian13_64"]

    it "permise : os: linux, non protégé, modèle compatible" do
      Beryl::CLI::OsInstall.refusal("linux", false, "debian13_64", ok).should be_nil
    end

    it "jamais un serveur FreeBSD" do
      Beryl::CLI::OsInstall.refusal("freebsd", false, "debian13_64", ok).not_nil!.should contain("os: freebsd")
    end

    it "jamais un serveur protégé" do
      Beryl::CLI::OsInstall.refusal("linux", true, "debian13_64", ok).not_nil!.should contain("protégé")
    end

    it "modèle hors catalogue du serveur" do
      Beryl::CLI::OsInstall.refusal("linux", false, "debian99_64", ok).not_nil!.should contain("debian99_64")
    end
  end

  it "clé publique : <identity_file>.pub, sinon nom.key → nom.pub, nil si absente" do
    dir = File.tempname("os-install")
    Dir.mkdir(dir)
    File.write(File.join(dir, "id.pub"), "ssh-ed25519 AAAA admin\n")
    Beryl::CLI::OsInstall.public_key(File.join(dir, "id")).should eq("ssh-ed25519 AAAA admin")
    Beryl::CLI::OsInstall.public_key(File.join(dir, "absente")).should be_nil
    Beryl::CLI::OsInstall.public_key(nil).should be_nil
    File.write(File.join(dir, "pne.pub"), "ssh-ed25519 BBBB pne\n")
    Beryl::CLI::OsInstall.public_key(File.join(dir, "pne.key")).should eq("ssh-ed25519 BBBB pne")
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  describe "par l'adaptateur de l'hébergeur" do
    it "--list : modèles compatibles du serveur" do
      t = os_transport("done")
      with_os_config { |root| os_run(root, t, ["ren", "--list"]).should eq Beryl::CLI::OsInstall::EXIT_OK }
      t.requests.map(&.url).reject(&.ends_with?("/auth/time")).should eq ["https://eu.api.ovh.com/1.0/dedicated/server/#{SN}/install/compatibleTemplates"]
    end

    it "essai à blanc : plan, aucune écriture" do
      t = os_transport("done")
      with_os_config { |root| os_run(root, t, ["ren", "--os=debian13_64"]).should eq Beryl::CLI::OsInstall::EXIT_OK }
      t.requests.none?(&.method.==("POST")).should be_true
    end

    it "jamais un serveur FreeBSD, même nommé" do
      t = os_transport("done")
      with_os_config { |root| os_run(root, t, ["bsd", "--os=debian13_64", "--apply"], "OUI\n").should eq Beryl::CLI::OsInstall::EXIT_USAGE }
      t.requests.none?(&.method.==("POST")).should be_true
    end

    it "--apply sans OUI : annulé, rien n'est envoyé" do
      t = os_transport("done")
      with_os_config { |root| os_run(root, t, ["ren", "--os=debian13_64", "--apply"], "non\n").should eq Beryl::CLI::OsInstall::EXIT_CANCELLED }
      t.requests.none?(&.method.==("POST")).should be_true
    end

    it "--apply + OUI : requête avec les disques de la fiche, puis suivi de la tâche (échec)" do
      t = os_transport("customerError")
      with_os_config { |root| os_run(root, t, ["ren", "--os=debian13_64", "--apply"], "OUI\n").should eq Beryl::CLI::OsInstall::EXIT_FAILED }
      post = t.requests.find!(&.method.==("POST"))
      post.url.should end_with("/dedicated/server/#{SN}/reinstall")
      body = JSON.parse(post.body.not_nil!)
      body["operatingSystem"].should eq "debian13_64"
      body["customizations"]["sshKey"].should eq "ssh-ed25519 AAAA admin@initech.example"
      body["storage"][0]["partitioning"]["disks"].should eq 2
      t.requests.any?(&.url.ends_with?("/install/status")).should be_true
    end
  end
end
