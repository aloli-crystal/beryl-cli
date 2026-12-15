require "../../spec_helper"
require "../../../src/beryl/cli/precheck"
require "../../support/command_host"
require "../../support/rescue_connection"

private VPS     = "kind: vps\nprovider: ovh\novh:\n  service_name: vps-1.vps.ovh.net\n"
private ZROOT   = "freebsd:\n  zfs:\n    zroot:\n      boot: true\n      raid: 0\n"
private LSBLK   = "sda 80530636800 QEMU_HARDDISK 1 sata\nsdb 3145728000 QEMU_HARDDISK 1 sata\n"
private ON_SDA  = "sda1 part\nsda disk\n"
private ON_SDB  = "sdb1 part\nsdb disk\n"
private THREE   = LSBLK + "sdc 80530636800 QEMU_HARDDISK 1 sata\n"
private TO_DATA = "    zdata:\n      mountpoint: /data\n      raid: 0\n"

private def with_host(fiche : String, &)
  with_command_config(fiche) do |root|
    yield Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
  end
end

describe Beryl::CLI::Precheck do
  it "VPS sans disque déclaré : prend celui qui ne porte pas le rescue, quel que soit son nom" do
    {ON_SDB => "/dev/sda", ON_SDA => "/dev/sdb"}.each do |system, expected|
      with_host(VPS + ZROOT) do |host|
        result = Beryl::CLI::Precheck.run(host, RescueConnection.new(system, LSBLK))
        result.errors.should be_empty
        result.ok.should be_true
        host.boot_zpool.disks.should eq([expected])
      end
    end
  end

  it "VPS : plusieurs disques possibles, ou aucun → refus, rien n'est choisi" do
    with_host(VPS + ZROOT) do |host|
      result = Beryl::CLI::Precheck.run(host, RescueConnection.new(ON_SDB, THREE))
      result.ok.should be_false
      result.errors.first.should contain("/dev/sda")
      result.errors.first.should contain("/dev/sdc")
      host.auto_disk?.should be_true
      Beryl::CLI::Precheck.run(host, RescueConnection.new(ON_SDA + ON_SDB, LSBLK)).ok.should be_false
      host.all_declared_disks.should be_empty
    end
  end

  it "disque déclaré : respecté, refusé s'il porte le rescue" do
    with_host(VPS + ZROOT + "      disks: [/dev/sda]\n") do |host|
      host.auto_disk?.should be_false
      Beryl::CLI::Precheck.run(host, RescueConnection.new(ON_SDB, LSBLK)).ok.should be_true
      Beryl::CLI::Precheck.run(host, RescueConnection.new(ON_SDA, LSBLK)).ok.should be_false
    end
  end

  it "serveur dédié, ou plusieurs pools : jamais de choix automatique" do
    with_host("provider: ovh\n" + ZROOT) do |host|
      host.auto_disk?.should be_false
      Beryl::CLI::Precheck.run(host, RescueConnection.new(ON_SDB, LSBLK)).ok.should be_false
    end
    with_host(VPS + ZROOT + TO_DATA, &.auto_disk?.should(be_false))
  end
end
