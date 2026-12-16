require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/vm_sync"

private alias Sync = Beryl::CLI::VmSync

private GB = 1024_i64 ** 3

private def spec_of(cpus = "1", memory = "1G", disk = "10G") : Beryl::VmPlan::Spec
  Beryl::VmPlan::Spec.new("form1", "no", cpus, memory, disk, "10.100.0.2")
end

# Joue un script sh avec de fausses commandes (`nom => corps`).
private def sh(script : String, fakes : Hash(String, String)) : String
  functions = fakes.map { |name, body| "#{name}() {\n#{body}\n}\n" }.join
  output = IO::Memory.new
  Process.run("sh", ["-c", functions + script], output: output, error: output).success?.should be_true, output.to_s
  output.to_s
end

describe Beryl::CLI::VmSync do
  it "tailles : octets et retour" do
    Sync.bytes("512M").should eq(512_i64 * 1024 * 1024)
    Sync.bytes("10G").should eq(GB * 10)
    Sync.bytes("2T").should eq(GB * 2048)
    Sync.human(GB * 10).should eq("10G")
    Sync.human(GB * 10 - GB // 2).should eq("9.5G")
  end

  it "ne liste que ce qui change" do
    state = Sync::State.new("1", GB * 10, "1G", true)
    Sync.changes(state, spec_of).should be_empty
    Sync.changes(state, spec_of(disk: "20G")).should eq(["disque : 10G → 20G"])
    Sync.changes(state, spec_of(cpus: "2", memory: "2G")).should eq(["processeurs : 1 → 2", "mémoire : 1G → 2G"])
  end

  it "relevé du porteur" do
    Sync.parse_state("disk=#{GB * 10}\ncpus=1\nmemory=1G\nrunning=yes\n").should eq(Sync::State.new("1", GB * 10, "1G", true))
    Sync.parse_state("disk=\ncpus=\nmemory=\n").should eq(Sync::State.new("", 0_i64, "", false))
  end

  it "invité : place hors partition, ou extension du pool en attente" do
    Sync.parse_guest("slack=10240\nexpand=-\npool=9126805504\n").not_nil!.grow?.should be_true
    Sync.parse_guest("slack=0\nexpand=-\npool=9126805504\n").not_nil!.grow?.should be_false
    Sync.parse_guest("slack=0\nexpand=10737418240\npool=9126805504\n").not_nil!.grow?.should be_true
    Sync.parse_guest("").should be_nil
  end

  it "scripts de l'invité, sur un disque de 20G dont la partition s'arrête à 10G" do
    table = "printf '=> 40 20971440 vtbd0 GPT (10G)\\n 40 1024 1 freebsd-boot (512K)\\n 2510848 18458624 4 freebsd-zfs (8.8G)\\n'"
    fakes = {
      "diskinfo" => "echo 'vtbd0 512 21474836480 41943040 0 0'",
      "gpart"    => "case $1 in\nlist) printf '   end: 1063\\n   start: 2510848\\n   end: 20969471\\n' ;;\nshow) #{table} ;;\n*) echo \"gpart $*\" ;;\nesac",
      "zpool"    => "case \"$*\" in\n*expandsize*) echo - ;;\n*' size '*) echo 9126805504 ;;\n" \
                 "'list -HPv zroot') printf 'zroot\\t8.5G\\n\\t/dev/gpt/zfs0\\t8.5G\\n' ;;\n*) echo \"zpool $*\" ;;\nesac",
    }
    guest = Sync.parse_guest(sh(Sync.guest_script, fakes)).not_nil!
    guest.should eq(Sync::Guest.new(10241_i64, false, 9126805504_i64))
    sh(Sync.grow_script, fakes).lines.should eq([
      "gpart recover vtbd0",
      "gpart resize -i 4 vtbd0",
      "zpool online -e zroot /dev/gpt/zfs0",
    ])
  end

  it "les scripts du porteur sont du sh valide" do
    [Sync.state_script("/vm/form1", "form1"), Sync.stop_script("form1")].each do |script|
      Process.run("sh", ["-n", "-c", script]).success?.should be_true, script
    end
  end

  it "reconnaît une VM à son adresse, par l'interface du porteur" do
    fakes = {
      "ping"     => "true",
      "arp"      => "echo '? (10.100.0.2) at 58:9c:fc:00:00:02 on bridge0 expires in 1200 seconds [bridge]'",
      "ifconfig" => "case $1 in\nbridge0) printf '\\t58:9c:fc:00:00:01 Vlan1 tap0 1199 flags=0<>\\n\\t58:9c:fc:00:00:02 Vlan1 tap1 1190 flags=0<>\\n' ;;\n" \
                    "tap1) printf 'tap1: flags=1008943<UP>\\n\\tdescription: bhyve form1\\n\\toptions=80000\\n' ;;\nesac",
    }
    sh(Sync.identity_script("/vm-absent", "bridge0", "10.100.0.2", "form2"), fakes).should eq("form1\n")
    fakes["arp"] = "echo '10.100.0.2 (10.100.0.2) -- no entry'"
    sh(Sync.identity_script("/vm-absent", "bridge0", "10.100.0.2", "form2"), fakes).should eq("")
  end

  it "reprend un renommage interrompu, d'après le but noté dans le dossier" do
    dir = File.join(Dir.tempdir, "beryl-vm-sync-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(dir, "form1"))
    File.write(File.join(dir, "form1", "rename-to"), "form2\n")
    sh(Sync.identity_script(dir, "bridge0", "10.100.0.2", "form2"), {} of String => String).should eq("form1\n")
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it "renomme sur le porteur : liste de démarrage, puis dataset" do
    fakes = {
      "sysrc" => "case $1 in\n-n) echo 'dns1 form1 web1' ;;\n*) echo \"sysrc $*\" ;;\nesac",
      "zfs"   => "case $1 in\nlist) echo zroot/vm ;;\n*) echo \"zfs $*\" ;;\nesac",
    }
    script = Sync.rename_script("/vm-absent", "form1", "form2")
    sh(script, fakes).lines.should eq(["sysrc bhyve_vm_list=dns1 web1 form2", "zfs rename zroot/vm/form1 zroot/vm/form2"])
    fakes["sysrc"] = "case $1 in\n-n) echo form1 ;;\n*) echo \"sysrc $*\" ;;\nesac"
    sh(script, fakes).lines.first.should eq("sysrc bhyve_vm_list=form2")
  end

  it "clé d'hôte : l'entrée passe au nouveau nom, les autres restent" do
    before = Beryl::HostKey.with_entry(Beryl::HostKey.with_entry("", "form1.initech.example", "ssh-ed25519 AAA1"), "web01.initech.example", "ssh-ed25519 AAA2")
    after = Sync.rename_key(before, "form1.initech.example", "form2.initech.example").not_nil!
    after.should contain("form2.initech.example ssh-ed25519 AAA1\n")
    after.should contain("web01.initech.example ssh-ed25519 AAA2\n")
    after.should_not contain("form1.")
    hybrid = Beryl::HostKey.with_entries(before, "form1.initech.example", ["ssh-ed25519 AAA1", "ssh-mldsa44-ed25519 MMM1"])
    Sync.rename_key(hybrid, "form1.initech.example", "form2.initech.example").not_nil!
      .should contain("form2.initech.example ssh-ed25519 AAA1\nform2.initech.example ssh-mldsa44-ed25519 MMM1\n")
    Sync.rename_key(before, "autre.initech.example", "form2.initech.example").should be_nil
  end
end
