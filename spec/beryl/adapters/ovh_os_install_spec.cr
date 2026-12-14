require "../../spec_helper"
require "../../../src/beryl/adapters"

private alias O = Beryl::Adapter::OvhOsInstall

describe Beryl::Adapter::OvhOsInstall do
  it "modèles compatibles : catalogue OVH (clé ovh), triés ; vide si illisible" do
    O.templates(JSON.parse(%({"ovh":["ubuntu2404-server_64","debian13_64","debian12_64"],"personal":[]})))
      .should eq(["debian12_64", "debian13_64", "ubuntu2404-server_64"])
    O.templates(nil).should eq([] of String)
    O.templates(JSON.parse(%({"personal":[]}))).should eq([] of String)
  end

  it "requête : modèle, nom d'hôte et clé SSH ; plan : partitionnement du modèle" do
    request = Beryl::Adapter::OsInstall.new("debian13_64", "ren.example.net", "ssh-ed25519 AAAA admin")
    JSON.parse(O.body(request).to_json).should eq JSON.parse(
      %({"customizations":{"hostname":"ren.example.net","sshKey":"ssh-ed25519 AAAA admin"},"operatingSystem":"debian13_64"}))
    O.plan(request).first.should contain("partitionnement par défaut")
  end

  describe ".storage (linux.zfs → storage d'OVH)" do
    two = ["/dev/nvme0n1", "/dev/nvme1n1"]

    it "zroot en miroir : /boot ext4 RAID 1, swap, / en ZFS sur le reste" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      storage = O.storage([pool], 4)
      storage.should eq JSON.parse(%([{"partitioning":{"disks":2,"layout":[) +
                                   %({"fileSystem":"ext4","mountPoint":"/boot","raidLevel":1,"size":1024},) +
                                   %({"fileSystem":"swap","mountPoint":"swap","size":4096},) +
                                   %({"extras":{"zp":{"name":"zroot"}},"fileSystem":"zfs","mountPoint":"/","raidLevel":1,"size":0}]}}]))
      O.storage_lines(storage).last.should eq "/ : zfs zroot, le reste du disque, RAID 1 sur 2 disque(s)"
    end

    it "/boot suit le RAID de la fiche (RAID 0 demandé → RAID 0)" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 0, disks: two)
      storage = O.storage([pool], 4)
      layout = storage[0]["partitioning"]["layout"].as_a
      layout.first["raidLevel"].as_i.should eq 0
      layout.last["raidLevel"].as_i.should eq 0
      O.boot_raid(7, 4).should eq 6
    end

    it "un seul disque : /boot sans RAID ; swap_gb 0 : pas de swap" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 0, disks: ["/dev/sda"])
      storage = O.storage([pool], 0)
      layout = storage[0]["partitioning"]["layout"].as_a
      layout.map(&.["mountPoint"].as_s).should eq ["/boot", "/"]
      layout[0]["raidLevel"].as_i.should eq 0
    end

    it "refus : pas de démarrage, plusieurs pools, sans disques, raid 10" do
      boot = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      data = Beryl::Config::Pool.new(name: "zdata", boot: false, raid: 1, disks: two)
      expect_raises(Beryl::Adapter::Refused, "boot: true") { O.storage([data], 4) }
      expect_raises(Beryl::Adapter::Refused, "un seul pool") { O.storage([boot, data], 4) }
      empty = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: [] of String)
      expect_raises(Beryl::Adapter::Refused, "sans disques") { O.storage([empty], 4) }
      r10 = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 10, disks: two + two)
      expect_raises(Beryl::Adapter::Refused, "raid 10") { O.storage([r10], 4) }
    end

    it "requête : storage ajouté au corps" do
      pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: two)
      storage = O.storage([pool], 4)
      body = O.body(Beryl::Adapter::OsInstall.new("debian13_64", "ren.example.net", "ssh-ed25519 AAAA admin", [pool], 4))
      body["storage"].should eq storage
    end
  end

  it "disques : une ligne par partition" do
    storage = JSON.parse(%([{"partitioning":{"disks":2,"layout":[) +
                         %({"fileSystem":"ext4","mountPoint":"/boot","raidLevel":1,"size":1024},) +
                         %({"fileSystem":"swap","mountPoint":"swap","size":4096},) +
                         %({"fileSystem":"ext4","mountPoint":"/","raidLevel":"1","size":0}]}}]))
    O.storage_lines(storage).should eq([
      "/boot : ext4, 1024 Mio, RAID 1 sur 2 disque(s)",
      "swap : 4096 Mio sur chaque disque (sans RAID)",
      "/ : ext4, le reste du disque, RAID 1 sur 2 disque(s)",
    ])
  end

  it "étapes de install/status : libellé et état" do
    json = JSON.parse(%({"elapsedTime":120,"progress":[) +
                      %({"comment":"Preparing installation","status":"done","error":""},) +
                      %({"comment":"Deploying image","status":"doing","error":""}]}))
    O.steps(json).should eq([{"Preparing installation", "done"}, {"Deploying image", "doing"}])
    O.steps(nil).should eq([] of {String, String})
  end
end
