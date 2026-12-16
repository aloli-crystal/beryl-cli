require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/add_vm"
require "../../../src/beryl/ssh_config"

# Configuration jetable : `no` porte les VM, `web01` n'en porte pas.
private def with_config(&)
  root = File.join(Dir.tempdir, "beryl-add-vm-spec-#{Random::Secure.hex(6)}")
  domain = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(domain)
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "provider: ovh\n")
  File.write(File.join(domain, "no.host.yml"), <<-YAML)
    apply_recipes:
      - bhyve-host: { address: 10.100.0.1/24, bridge: bridge0, dataset: zroot/vm, root: /vm, subnet: 10.100.0.0/24 }
    freebsd:
      user: admin
    YAML
  File.write(File.join(domain, "web01.host.yml"), "apply_recipes:\n  - ntpd\n")
  yield root, domain
ensure
  FileUtils.rm_rf(root) if root
end

private def add_vm(root : String, *args : String) : Int32
  Beryl::CLI::AddVm.run(root, args.to_a + ["--non-interactive", "--no-commit"])
end

describe Beryl::CLI::AddVm do
  it "écrit une fiche complète, réponses par défaut comprises" do
    with_config do |root, domain|
      add_vm(root, "tang1", "--memory=1G", "--apply").should eq(0)
      path = File.join(domain, "vm", "tang1.host.yml")
      yaml = YAML.parse(File.read(path))
      yaml["bhyve"]["host"].as_s.should eq("no")
      yaml["bhyve"]["cpus"].as_i.should eq(2)
      yaml["bhyve"]["disk"].as_s.should eq("20G")
      yaml["bhyve"]["ip"].as_s.should eq("10.100.0.2")
      yaml["bhyve"]["memory"].as_s.should eq("1G")
      yaml["installed"].as_bool.should be_false
      File.read(path).should eq(Beryl::CLI::Fmt.normalize(path, File.read(path)))
    end
  end

  it "toutes les réponses en options : la fiche en une commande, sans question" do
    with_config do |root, domain|
      # Sans --non-interactive : une question lirait l'entrée et échouerait.
      Beryl::CLI::AddVm.run(root, %w[initech/tang1 --cpus=1 --disk=10G --group=services --host=no
        --ip=10.100.0.9 --memory=1G --no-commit --apply]).should eq(0)
      yaml = YAML.parse(File.read(File.join(domain, "services", "tang1.host.yml")))
      yaml["bhyve"].as_h.transform_keys(&.as_s).transform_values(&.to_s).should eq(
        {"cpus" => "1", "disk" => "10G", "host" => "no", "ip" => "10.100.0.9", "memory" => "1G"})
    end
  end

  it "essai à blanc par défaut : rien n'est écrit" do
    with_config do |root, domain|
      add_vm(root, "tang1").should eq(0)
      Dir.exists?(File.join(domain, "vm")).should be_false
    end
  end

  it "la VM écrite se joint par son porteur, à son adresse privée" do
    with_config do |root, _domain|
      add_vm(root, "tang1", "--apply").should eq(0)
      vm = Beryl::Config::Root.load(root).resolve("tang1")
      vm.kind.should eq("vm")
      vm.installed?.should be_false
      vm.ssh_host.should eq("10.100.0.2")
      vm.proxy_jumps("admin").should eq(["admin@no.initech.example"])
      conf = Beryl::SshConfig.render([vm]).values.first
      conf.should contain("HostName 10.100.0.2")
      conf.should contain("@no.initech.example")
    end
  end

  it "donne l'adresse suivante à la seconde VM, et refuse une adresse prise" do
    with_config do |root, domain|
      add_vm(root, "tang1", "--apply").should eq(0)
      add_vm(root, "web02", "--ip=10.100.0.2", "--apply").should eq(1)
      add_vm(root, "web02", "--apply").should eq(0)
      File.read(File.join(domain, "vm", "web02.host.yml")).should contain("ip: 10.100.0.3")
    end
  end

  it "refuse ce qui ne convient pas, sans rien écrire" do
    with_config do |root, domain|
      [
        ["web01"], ["Tang1"], ["tang-"], [] of String,
        ["tang1", "--host=web01"], ["tang1", "--group=keys"], ["tang1", "--group=../x"], ["tang1", "--group=web01"],
        ["tang1", "--cpus=0"], ["tang1", "--memory=4"], ["tang1", "--disk=20"],
        ["tang1", "--ip=10.100.0.1"], ["tang1", "--ip=10.100.0.255"], ["tang1", "--ip=10.200.0.2"],
      ].each do |args|
        Beryl::CLI::AddVm.run(root, args + ["--non-interactive", "--no-commit", "--apply"]).should eq(1), args.inspect
      end
      Dir.children(domain).sort.should eq(%w[no.host.yml web01.host.yml])
    end
  end

  it "sans serveur porteur : refus" do
    with_config do |root, domain|
      File.delete(File.join(domain, "no.host.yml"))
      add_vm(root, "tang1", "--apply").should eq(1)
    end
  end

  it "la commande proposée reprend toutes les réponses" do
    spec = Beryl::VmPlan::Spec.new("tang1", "no", "1", "1G", "20G", "10.100.0.2")
    Beryl::CLI::AddVm.rerun("initech", "vm", spec, false).should eq(
      "beryl add-vm initech/tang1 --cpus=1 --disk=20G --group=vm --host=no --ip=10.100.0.2 --memory=1G --apply")
  end
end

describe Beryl::VmPlan do
  it "première adresse libre : ni réseau, ni porteur, ni diffusion" do
    Beryl::VmPlan.free_ip("10.100.0.0/30", "10.100.0.1", [] of String).should eq("10.100.0.2")
    Beryl::VmPlan.free_ip("10.100.0.0/30", "10.100.0.1", ["10.100.0.2"]).should be_nil
    Beryl::VmPlan.free_ip("illisible", "10.100.0.1", [] of String).should be_nil
  end
end
