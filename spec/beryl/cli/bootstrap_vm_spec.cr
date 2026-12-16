require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/bootstrap_vm"

private FICHE = <<-YAML
  bhyve:
    cpus: 1
    disk: 20G
    host: "no"
    ip: 10.100.0.2
    memory: 1G
  installed: false
  kind: vm
  provider: bhyve
  YAML

# VM `form1` portée par `no` ; `web01` ne porte rien.
private def with_vm(fiche : String = FICHE, &)
  dir = File.join(Dir.tempdir, "beryl-bootstrap-vm-spec-#{Random::Secure.hex(6)}")
  domain = File.join(dir, "initech", "initech.example")
  Dir.mkdir_p(File.join(domain, "vm"))
  File.write(File.join(dir, "initech", "initech.example.domain.yml"), "provider: ovh\n")
  File.write(File.join(domain, "no.host.yml"), <<-YAML)
    apply_recipes:
      - bhyve-host: { address: 10.100.0.1/24, subnet: 10.100.0.0/24 }
    YAML
  File.write(File.join(domain, "web01.host.yml"), "os: freebsd\n")
  File.write(File.join(domain, "vm", "form1.host.yml"), fiche)
  root = Beryl::Config::Root.load(dir)
  yield root, root.resolve("form1"), dir
ensure
  FileUtils.rm_rf(dir) if dir
end

private def refusal(fiche : String) : String
  with_vm(fiche) do |root, host|
    ex = expect_raises(Beryl::CLI::Bootstrap::VmFailed) { Beryl::CLI::Bootstrap.vm_request(root, host) }
    return ex.message.to_s
  end
  ""
end

describe "beryl bootstrap d'une machine virtuelle" do
  it "lit le porteur et les réponses dans la fiche" do
    with_vm do |root, host|
      carrier, spec = Beryl::CLI::Bootstrap.vm_request(root, host)
      carrier.name.should eq("no")
      carrier.gateway.should eq("10.100.0.1")
      spec.should eq(Beryl::VmPlan::Spec.new("form1", "no", "1", "1G", "20G", "10.100.0.2"))
    end
  end

  it "refuse une fiche incomplète, un porteur qui n'en est pas un, un pool déclaré" do
    refusal(FICHE.sub("  memory: 1G\n", "")).should contain("`bhyve.memory`")
    refusal(FICHE.sub("ip: 10.100.0.2", "ip: 10.100.0.1")).should contain("`bhyve.ip`")
    refusal(FICHE.sub(%(host: "no"), "host: web01")).should contain("bhyve-host")
    refusal(FICHE.sub(%(  host: "no"\n), "")).should contain("bhyve.host")
    refusal(FICHE + "\nfreebsd:\n  zfs:\n    zroot:\n      boot: true\n").should contain("freebsd.zfs")
  end

  it "refuse les options sans objet, avant toute connexion" do
    with_vm do |_root, _host, dir|
      %w[--force --no-monitoring --iso-url=https://example.org/x.iso --provider=ovh].each do |option|
        Beryl::CLI::Bootstrap.run(dir, ["form1", option]).should eq(Beryl::CLI::Bootstrap::EXIT_USAGE), option
      end
    end
  end

  it "les commandes d'un hébergeur refusent une VM en la nommant" do
    with_vm do |_root, host|
      expect_raises(Beryl::Adapter::UnsupportedKind, /« vm » chez bhyve/) { Beryl::Server.for(host) }
    end
  end

  it "mémoire de la VM provisoire : 4 Go au moins" do
    Beryl::CLI::Bootstrap.vm_install_memory("512M").should eq("4096M")
    Beryl::CLI::Bootstrap.vm_install_memory("1G").should eq("4096M")
    Beryl::CLI::Bootstrap.vm_install_memory("4G").should eq("4G")
    Beryl::CLI::Bootstrap.vm_install_memory("8G").should eq("8G")
  end

  it "état du porteur : prêt, DNS, disque déjà en place" do
    state = Beryl::CLI::Bootstrap.parse_carrier_state(
      "root=/vm\nbridge=bridge0\nready=yes\ndisk=yes\nnameserver=192.0.2.53\nnameserver=192.0.2.54\n")
    state.should eq(Beryl::CLI::Bootstrap::CarrierState.new(true, "bridge0", "/vm", ["192.0.2.53", "192.0.2.54"], true))
    Beryl::CLI::Bootstrap.parse_carrier_state("root=\nbridge=\n").ready.should be_false
  end

  it "les scripts du porteur sont du sh valide" do
    [
      Beryl::CLI::Bootstrap.vm_carrier_script("form1"),
      Beryl::CLI::Bootstrap.vm_directory_script("/vm", "form1"),
      Beryl::CLI::Bootstrap.vm_start_script("form1"),
    ].each do |script|
      Process.run("sh", ["-n", "-c", script]).success?.should be_true, script
    end
    Beryl::CLI::Bootstrap.vm_carrier_script("form1").should contain(%q(!~ /^127\./))
    Beryl::CLI::Bootstrap.vm_carrier_script("form1").should contain(%q(printf "nameserver=%s\n"))
    Beryl::CLI::Bootstrap.vm_start_script("form1").should contain(%q(tr ' ' '\n'))
  end
end
