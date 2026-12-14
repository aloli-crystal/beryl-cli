require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/scan"

# `beryl scan --discover` par les adaptateurs (faux OVH : dédiés seulement).

private DISC_SN1 = "ns1.ip-192-0-2.eu"
private DISC_SN2 = "ns2.ip-192-0-2.eu"
private DISC_SN3 = "ns3.ip-192-0-2.eu"

# `srv1` : référence ns1 dans sa fiche ; `srv2` : sans référence, IP de ns3.
private def with_discover_config(&)
  root = File.join(Dir.tempdir, "beryl-discover-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), "provider: ovh\novh:\n  service_name: #{DISC_SN1}\n")
  File.write(File.join(dom, "srv2.host.yml"), "provider: ovh\n")
  begin
    yield root, dom
  ensure
    FileUtils.rm_rf(root)
  end
end

private def discover_transport : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /\/vps$/, status: 200, body: "[]")
  t.stub("GET", /dedicated\/server$/, status: 200, body: [DISC_SN1, DISC_SN2, DISC_SN3].to_json)
  t.stub("GET", /dedicated\/server\/#{Regex.escape(DISC_SN2)}$/, status: 200,
    body: %({"commercialRange":"advance-1","datacenter":"gra3","rack":"G123A","ip":"192.0.2.20"}))
  t.stub("GET", /dedicated\/server\/#{Regex.escape(DISC_SN3)}$/, status: 200,
    body: %({"commercialRange":"advance-2","datacenter":"gra3","ip":"192.0.2.30"}))
  t
end

private def discover_run(root : String, t : FakeOvhTransport, dry_run : Bool) : Int32
  fresh = ->(registered : Beryl::Adapter::Abstract) do
    a = registered.class.new
    if ovh = a.as?(Beryl::Adapter::OvhBase)
      ovh.client = build_fake_ovh_client(t)
      ovh.env = {"OVH_APPLICATION_KEY" => "ak", "OVH_APPLICATION_SECRET" => "as", "OVH_CONSUMER_KEY" => "ck"}
    else
      a.env = {} of String => String
    end
    a.as(Beryl::Adapter::Abstract)
  end
  Beryl::CLI::Scan.discover_servers(Beryl::Config::Root.load(root), root, "initech", nil, true, dry_run, fresh,
    ->(_name : String) { "192.0.2.30".as(String?) })
end

describe "Beryl::CLI::Scan --discover par les adaptateurs" do
  it "écrit le squelette du seul serveur inconnu (ni par référence, ni par IP)" do
    with_discover_config do |root, dom|
      discover_run(root, discover_transport, false).should eq 0
      new_files = Dir.children(dom).sort
      new_files.should eq ["new-ns2.host.yml", "srv1.host.yml", "srv2.host.yml"]
      yml = File.read(File.join(dom, "new-ns2.host.yml"))
      yml.should contain("ovh:\n  service_name: #{DISC_SN2}\n")
      yml.should contain("inventory:\n  commercial_range: advance-1\n")
      yml.should contain("provider: ovh\n")
      yml.should_not contain("kind:")
    end
  end

  it "essai à blanc : rien d'écrit" do
    with_discover_config do |root, dom|
      discover_run(root, discover_transport, true).should eq 0
      Dir.children(dom).size.should eq 2
    end
  end

  it "aucun identifiant : refus" do
    with_discover_config do |root, _dom|
      fresh = ->(registered : Beryl::Adapter::Abstract) do
        a = registered.class.new
        a.env = {} of String => String
        a.as(Beryl::Adapter::Abstract)
      end
      Beryl::CLI::Scan.discover_servers(Beryl::Config::Root.load(root), root, "initech", nil, true, false, fresh,
        ->(_name : String) { nil.as(String?) }).should eq Beryl::CLI::Scan::EXIT_BAD_CREDS
    end
  end
end

describe "Beryl::CLI::Scan.discover_skeleton" do
  it "Scaleway : server_id et zone ; VPS OVH : kind: vps" do
    sw = Beryl::Adapter::Scaleway.new
    ref = Beryl::Adapter::ServerRef.new("scaleway", "11111111-2222-3333-4444-555555555555", "pl-waw-3")
    yml = Beryl::CLI::Scan.discover_skeleton("web1", "initech.example", sw, ref, Beryl::Adapter::Inventory.new(ipv4: "192.0.2.40"))
    yml.should contain("provider: scaleway\nscaleway:\n  server_id: 11111111-2222-3333-4444-555555555555\n  zone: pl-waw-3\ninventory:\n  ipv4: 192.0.2.40\n")
    vps = Beryl::CLI::Scan.discover_skeleton("v1", "initech.example", Beryl::Adapter::OvhVps.new,
      Beryl::Adapter::ServerRef.new("ovh_vps", "vps-1.vps.ovh.net"), Beryl::Adapter::Inventory.new)
    vps.should contain("kind: vps\nprovider: ovh\novh:\n  service_name: vps-1.vps.ovh.net\n")
  end
end
