require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/vm"

private alias Resize = Beryl::CLI::VmResize

describe Beryl::CLI::VmResize do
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
