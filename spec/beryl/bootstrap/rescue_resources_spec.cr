require "../../spec_helper"
require "../../../src/beryl/bootstrap/rescue_resources"

private alias Resources = Beryl::Bootstrap::RescueResources

private def resources(mem : Int64? = nil, disk : Int64? = nil, kvm = true, ram_disk = false) : Resources
  Resources.new(mem_available_mb: mem, disk_free_mb: disk, kvm: kvm, ram_disk: ram_disk)
end

describe Beryl::Bootstrap::RescueResources do
  it ".parse : mesures complètes, puis valeurs absentes" do
    Resources.parse("mem_available_kb=7340032\ndisk_free_kb=307200\nkvm=1\nram_disk=1\n")
      .should eq(resources(7168_i64, 300_i64, kvm: true, ram_disk: true))
    Resources.parse("").should eq(resources(kvm: false))
  end

  it "#placement : en mémoire dès qu'il y en a assez, même si le disque a de la place" do
    resources(5120_i64, 500_000_i64).placement.ram?.should be_true
    resources(7168_i64, 300_i64).placement.ram?.should be_true
  end

  it "#placement : sur le disque si la mémoire ne suffit pas, nulle part sinon" do
    resources(5119_i64, 1024_i64).placement.disk?.should be_true
    resources(5119_i64, 1023_i64).placement.none?.should be_true
    resources(nil, nil).placement.disk?.should be_true
  end

  it "#placement : déjà en mémoire (essai précédent), on y reste" do
    resources(2048_i64, 300_i64, ram_disk: true).placement.ram?.should be_true
  end

  it "#summary et #placement_text disent ce qui est mesuré et décidé" do
    r = resources(7168_i64, 300_i64, kvm: false)
    r.summary.should contain("7.0 Gio de mémoire disponible, 0.3 Gio libres")
    r.summary.should contain("émulation")
    r.placement_text.should contain("en mémoire")
    resources(2048_i64, 300_i64).placement_text.should contain("ni assez de mémoire (5.0 Gio")
  end

  it "commandes : scripts sh valides, montage fait une seule fois" do
    [Resources.clean_command("/root/beryl-test"), Resources.command("/root/beryl-test"), Resources.mount_command("/root/beryl-test")].each do |cmd|
      Process.run("sh", ["-n", "-c", cmd]).success?.should be_true
    end
    Resources.clean_command("/root/beryl-test").should eq("mountpoint -q /root/beryl-test || rm -rf /root/beryl-test")
    Resources.mount_command("/root/beryl-test").should start_with("mountpoint -q /root/beryl-test || {")
  end
end
