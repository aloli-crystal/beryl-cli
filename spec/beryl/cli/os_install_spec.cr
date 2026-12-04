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

  describe ".storage_from (linux.zfs → storage d'OVH)" do
    two = ["/dev/nvme0n1", "/dev/nvme1n1"]

    it "zroot en miroir : /boot ext4 RAID 1, swap, / en ZFS sur le reste" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      storage, problem = Beryl::CLI::OsInstall.storage_from([pool], 4)
      problem.should be_nil
      storage.should eq JSON.parse(%([{"partitioning":{"disks":2,"layout":[) +
                                   %({"fileSystem":"ext4","mountPoint":"/boot","raidLevel":1,"size":1024},) +
                                   %({"fileSystem":"swap","mountPoint":"swap","size":4096},) +
                                   %({"extras":{"zp":{"name":"zroot"}},"fileSystem":"zfs","mountPoint":"/","raidLevel":1,"size":0}]}}]))
      Beryl::CLI::OsInstall.storage_lines(storage.not_nil!).last.should eq "/ : zfs zroot, le reste du disque, RAID 1 sur 2 disque(s)"
    end

    it "/boot suit le RAID de la fiche (RAID 0 demandé → RAID 0)" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 0, disks: two)
      storage, _ = Beryl::CLI::OsInstall.storage_from([pool], 4)
      layout = storage.not_nil![0]["partitioning"]["layout"].as_a
      layout.first["raidLevel"].as_i.should eq 0
      layout.last["raidLevel"].as_i.should eq 0
      Beryl::CLI::OsInstall.boot_raid(7, 4).should eq 6
    end

    it "un seul disque : /boot sans RAID ; swap_gb 0 : pas de swap" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 0, disks: ["/dev/sda"])
      storage, _ = Beryl::CLI::OsInstall.storage_from([pool], 0)
      layout = storage.not_nil![0]["partitioning"]["layout"].as_a
      layout.map(&.["mountPoint"].as_s).should eq ["/boot", "/"]
      layout[0]["raidLevel"].as_i.should eq 0
    end

    it "refus : pas de démarrage, plusieurs pools, sans disques, raid 10" do
      boot = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      data = Beryl::Config::Pool.new(name: "zdata", boot: false, raid: 1, disks: two)
      Beryl::CLI::OsInstall.storage_from([data], 4)[1].not_nil!.should contain("boot: true")
      Beryl::CLI::OsInstall.storage_from([boot, data], 4)[1].not_nil!.should contain("un seul pool")
      empty = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: [] of String)
      Beryl::CLI::OsInstall.storage_from([empty], 4)[1].not_nil!.should contain("sans disques")
      r10 = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 10, disks: two + two)
      Beryl::CLI::OsInstall.storage_from([r10], 4)[1].not_nil!.should contain("raid 10")
    end

    it "requête : storage ajouté au corps" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      storage, _ = Beryl::CLI::OsInstall.storage_from([pool], 4)
      body = Beryl::CLI::OsInstall.request_body("debian13_64", "ren.example.net", "ssh-ed25519 AAAA admin", storage)
      body["storage"].should eq storage
    end
  end

  it "disques : une ligne par partition" do
    storage = JSON.parse(%([{"partitioning":{"disks":2,"layout":[) +
                         %({"fileSystem":"ext4","mountPoint":"/boot","raidLevel":1,"size":1024},) +
                         %({"fileSystem":"swap","mountPoint":"swap","size":4096},) +
                         %({"fileSystem":"ext4","mountPoint":"/","raidLevel":"1","size":0}]}}]))
    Beryl::CLI::OsInstall.storage_lines(storage).should eq([
      "/boot : ext4, 1024 Mio, RAID 1 sur 2 disque(s)",
      "swap : 4096 Mio sur chaque disque (sans RAID)",
      "/ : ext4, le reste du disque, RAID 1 sur 2 disque(s)",
    ])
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
