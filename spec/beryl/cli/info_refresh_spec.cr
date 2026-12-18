require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/info"

# `beryl info --refresh` par l'adaptateur de l'hébergeur (faux OVH).

private REFRESH_SN = "ns1.ip-192-0-2.eu"

# Configuration jetable : `srv1` (dédié OVH, référence dans la fiche) et
# `srv2` (dédié OVH, sans référence : trouvé par son IP).
private def with_refresh_config(&)
  root = File.join(Dir.tempdir, "beryl-refresh-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), "provider: ovh\novh:\n  service_name: #{REFRESH_SN}\n  ssh_key_name: admin\n")
  File.write(File.join(dom, "srv2.host.yml"), "provider: ovh\n")
  begin
    yield root, dom
  ensure
    FileUtils.rm_rf(root)
  end
end

private def refresh_transport : FakeOvhTransport
  t = FakeOvhTransport.new
  sn = Regex.escape(REFRESH_SN)
  t.stub("GET", /dedicated\/server$/, status: 200, body: %(["#{REFRESH_SN}"]))
  t.stub("GET", /dedicated\/server\/#{sn}$/, status: 200,
    body: %({"commercialRange":"advance-1","datacenter":"gra3","rack":"G123A","ip":"192.0.2.10"}))
  t
end

private def refresh_run(root : String, t : FakeOvhTransport, scope : String, dry_run : Bool = false) : Int32
  fresh = ->(registered : Beryl::Adapter::Abstract) do
    a = registered.class.new
    if ovh = a.as?(Beryl::Adapter::OvhBase)
      ovh.client = build_fake_ovh_client(t)
      ovh.env = {"OVH_APPLICATION_KEY" => "ak", "OVH_APPLICATION_SECRET" => "as", "OVH_CONSUMER_KEY" => "ck"}
    end
    a.as(Beryl::Adapter::Abstract)
  end
  root_cfg = Beryl::Config::Root.load(root)
  Beryl::CLI::Info.refresh_metadata(root_cfg, scope, no_commit: true, fresh: fresh, resolve_ip: ->(_name : String) { "192.0.2.10".as(String?) }, dry_run: dry_run)
end

describe "Beryl::CLI::Info --refresh par l'adaptateur" do
  it "écrit l'inventaire neutre dans la fiche, en gardant le bloc de l'hébergeur" do
    with_refresh_config do |root, dom|
      refresh_run(root, refresh_transport, "srv1").should eq 0
      yml = File.read(File.join(dom, "srv1.host.yml"))
      yml.should contain("ssh_key_name: admin")
      yml.should contain("inventory:\n  commercial_range: advance-1\n  datacenter: gra3\n  ipv4: 192.0.2.10\n")
      yml.should contain("rack: G123A")
    end
  end

  it "essai à blanc : l'API est lue, la fiche reste intacte" do
    with_refresh_config do |root, dom|
      path = File.join(dom, "srv1.host.yml")
      before = File.read(path)
      t = refresh_transport
      refresh_run(root, t, "srv1", dry_run: true).should eq 0
      t.requests.should_not be_empty
      File.read(path).should eq(before)
    end
  end

  it "fiche sans référence : serveur trouvé par l'IP de son nom, référence écrite" do
    with_refresh_config do |root, dom|
      refresh_run(root, refresh_transport, "srv2").should eq 0
      yml = File.read(File.join(dom, "srv2.host.yml"))
      yml.should contain("ovh:\n  service_name: #{REFRESH_SN}\n")
      yml.should contain("commercial_range: advance-1")
    end
  end

  it "identifiants absents : prévient une fois par compte, sans appel à l'API" do
    with_refresh_config do |root, _dom|
      t = refresh_transport
      fresh = ->(registered : Beryl::Adapter::Abstract) do
        a = registered.class.new
        a.env = {} of String => String
        a.as(Beryl::Adapter::Abstract)
      end
      Beryl::CLI::Info.refresh_metadata(Beryl::Config::Root.load(root), "srv1,srv2", no_commit: true, fresh: fresh,
        resolve_ip: ->(_name : String) { "192.0.2.10".as(String?) }).should eq 0
      t.requests.should be_empty
    end
  end
end

describe Beryl::CLI::Info do
  describe ".upsert_key" do
    it "ajoute la clé dans le bloc existant, sans toucher aux autres" do
      Beryl::CLI::Info.upsert_key("provider: ovh\novh:\n  ssh_key_name: admin\n", "ovh", "service_name", "ns1.eu")
        .should eq("provider: ovh\novh:\n  service_name: ns1.eu\n  ssh_key_name: admin\n")
    end

    it "remplace la valeur d'une clé présente" do
      Beryl::CLI::Info.upsert_key("ovh:\n  service_name: old\n", "ovh", "service_name", "ns1.eu")
        .should eq("ovh:\n  service_name: ns1.eu\n")
    end

    it "crée le bloc s'il est absent" do
      Beryl::CLI::Info.upsert_key("provider: ovh\n", "ovh", "service_name", "ns1.eu")
        .should eq("provider: ovh\n\novh:\n  service_name: ns1.eu\n")
    end
  end
end
