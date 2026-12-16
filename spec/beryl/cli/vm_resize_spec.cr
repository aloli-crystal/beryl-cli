require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/vm"

private alias Resize = Beryl::CLI::VmResize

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

describe Beryl::CLI::VmResize do
  it "tailles : octets et retour" do
    Resize.bytes("512M").should eq(512_i64 * 1024 * 1024)
    Resize.bytes("10G").should eq(GB * 10)
    Resize.bytes("2T").should eq(GB * 2048)
    Resize.human(GB * 10).should eq("10G")
    Resize.human(GB * 10 - GB // 2).should eq("9.5G")
  end

  it "ne liste que ce qui change" do
    state = Resize::State.new("1", GB * 10, "1G", true)
    Resize.changes(state, spec_of).should be_empty
    Resize.changes(state, spec_of(disk: "20G")).should eq(["disque : 10G → 20G"])
    Resize.changes(state, spec_of(cpus: "2", memory: "2G")).should eq(["processeurs : 1 → 2", "mémoire : 1G → 2G"])
  end

  it "relevé du porteur" do
    Resize.parse_state("disk=#{GB * 10}\ncpus=1\nmemory=1G\nrunning=yes\n").should eq(Resize::State.new("1", GB * 10, "1G", true))
    Resize.parse_state("disk=\ncpus=\nmemory=\n").should eq(Resize::State.new("", 0_i64, "", false))
  end

  it "invité : place hors partition, ou extension du pool en attente" do
    Resize.parse_guest("slack=10240\nexpand=-\npool=9126805504\n").not_nil!.grow?.should be_true
    Resize.parse_guest("slack=0\nexpand=-\npool=9126805504\n").not_nil!.grow?.should be_false
    Resize.parse_guest("slack=0\nexpand=10737418240\npool=9126805504\n").not_nil!.grow?.should be_true
    Resize.parse_guest("").should be_nil
  end

  it "scripts de l'invité, sur un disque de 20G dont la partition s'arrête à 10G" do
    table = "printf '=> 40 20971440 vtbd0 GPT (10G)\\n 40 1024 1 freebsd-boot (512K)\\n 2510848 18458624 4 freebsd-zfs (8.8G)\\n'"
    fakes = {
      "diskinfo" => "echo 'vtbd0 512 21474836480 41943040 0 0'",
      "gpart"    => "case $1 in\nlist) printf '   end: 1063\\n   start: 2510848\\n   end: 20969471\\n' ;;\nshow) #{table} ;;\n*) echo \"gpart $*\" ;;\nesac",
      "zpool"    => "case \"$*\" in\n*expandsize*) echo - ;;\n*' size '*) echo 9126805504 ;;\n" \
                 "'list -HPv zroot') printf 'zroot\\t8.5G\\n\\t/dev/gpt/zfs0\\t8.5G\\n' ;;\n*) echo \"zpool $*\" ;;\nesac",
    }
    guest = Resize.parse_guest(sh(Resize.guest_script, fakes)).not_nil!
    guest.should eq(Resize::Guest.new(10241_i64, false, 9126805504_i64))
    sh(Resize.grow_script, fakes).lines.should eq([
      "gpart recover vtbd0",
      "gpart resize -i 4 vtbd0",
      "zpool online -e zroot /dev/gpt/zfs0",
    ])
  end

  it "les scripts du porteur sont du sh valide" do
    [Resize.state_script("/vm/form1", "form1"), Resize.stop_script("form1")].each do |script|
      Process.run("sh", ["-n", "-c", script]).success?.should be_true, script
    end
  end

  it "fiche : valeur changée sur place, commentaires gardés" do
    fiche = "# form1\nbhyve:\n  cpus: 1\n  disk: 10G # petit\n  ip: 10.100.0.2\n\nkind: vm\ndisk: autre\n"
    Resize.set_field(fiche, "disk", "20G").should eq(fiche.sub("disk: 10G #", "disk: 20G #"))
    Resize.set_field(fiche, "memory", "2G").not_nil!.should contain("bhyve:\n  memory: 2G\n  cpus: 1\n")
    Resize.set_field("kind: vm\n", "disk", "20G").should be_nil
  end

  it "refuse, avant toute connexion, une option fausse, un serveur ordinaire, une VM pas installée" do
    dir = File.join(Dir.tempdir, "beryl-vm-resize-spec-#{Random::Secure.hex(6)}")
    domain = File.join(dir, "initech", "initech.example")
    Dir.mkdir_p(File.join(domain, "vm"))
    File.write(File.join(dir, "initech", "initech.example.domain.yml"), "provider: ovh\n")
    File.write(File.join(domain, "no.host.yml"), "apply_recipes:\n  - bhyve-host: { address: 10.100.0.1/24, subnet: 10.100.0.0/24 }\n")
    fiche = "bhyve:\n  cpus: 1\n  disk: 10G\n  host: \"no\"\n  ip: 10.100.0.2\n  memory: 1G\nkind: vm\nprovider: bhyve\n"
    File.write(File.join(domain, "vm", "form1.host.yml"), fiche)
    File.write(File.join(domain, "vm", "form2.host.yml"), fiche.sub("0.2\n", "0.3\n") + "installed: false\n")
    [%w[resize], %w[resize no], %w[resize form2], %w[resize form1 --disk=20], %w[resize form1 --cpus=0], %w[inconnue], [] of String].each do |args|
      Beryl::CLI::Vm.run(dir, args).should eq(1), args.inspect
    end
    File.read(File.join(domain, "vm", "form1.host.yml")).should eq(fiche)
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
