require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/os_install"

private SN = "ns1.ip-1-2-3.eu"

describe Beryl::CLI::OsInstall do
  it "modèles compatibles : catalogue OVH (clé ovh), triés" do
    t = FakeOvhTransport.new
    t.stub("GET", /install\/compatibleTemplates$/, status: 200,
      body: %({"ovh":["ubuntu2404-server_64","debian13_64","debian12_64"],"personal":[]}))
    Beryl::CLI::OsInstall.compatible(build_fake_ovh_client(t), SN).should eq(
      ["debian12_64", "debian13_64", "ubuntu2404-server_64"])
  end

  it "réponse vide ou illisible : aucun modèle" do
    Beryl::CLI::OsInstall.templates(nil).should eq([] of String)
    Beryl::CLI::OsInstall.templates(JSON.parse(%({"personal":[]}))).should eq([] of String)
  end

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

  it "requête : modèle, nom d'hôte et clé SSH" do
    body = Beryl::CLI::OsInstall.request_body("debian13_64", "ren.example.net", "ssh-ed25519 AAAA admin")
    JSON.parse(body.to_json).should eq JSON.parse(
      %({"customizations":{"hostname":"ren.example.net","sshKey":"ssh-ed25519 AAAA admin"},"operatingSystem":"debian13_64"}))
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

  it "étapes de install/status : libellé et état" do
    json = JSON.parse(%({"elapsedTime":120,"progress":[) +
                      %({"comment":"Preparing installation","status":"done","error":""},) +
                      %({"comment":"Deploying image","status":"doing","error":""}]}))
    Beryl::CLI::OsInstall.steps(json).should eq([{"Preparing installation", "done"}, {"Deploying image", "doing"}])
    Beryl::CLI::OsInstall.steps(nil).should eq([] of {String, String})
  end
end
