require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/scan"

# `beryl scan` : référence du serveur et inventaire par l'adaptateur de
# l'hébergeur (faux OVH).

private FACTS_SN = "ns1.ip-192-0-2.eu"

# Configuration jetable : `srv1` (dédié OVH, référence dans la fiche) et
# `srv2` (dédié OVH, sans référence).
private def with_facts_config(&)
  root = File.join(Dir.tempdir, "beryl-scan-facts-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), "provider: ovh\novh:\n  service_name: #{FACTS_SN}\n")
  File.write(File.join(dom, "srv2.host.yml"), "provider: ovh\n")
  begin
    yield Beryl::Config::Root.load(root)
  ensure
    FileUtils.rm_rf(root)
  end
end

private def facts_transport : FakeOvhTransport
  t = FakeOvhTransport.new
  sn = Regex.escape(FACTS_SN)
  t.stub("GET", /dedicated\/server$/, status: 200, body: %(["#{FACTS_SN}"]))
  t.stub("GET", /dedicated\/server\/#{sn}$/, status: 200,
    body: %({"commercialRange":"advance-1","datacenter":"gra3","rack":"G123A","ip":"192.0.2.10"}))
  t
end

private def facts_fresh(t : FakeOvhTransport, env : Hash(String, String)) : Beryl::CLI::AdapterScope::Fresh
  ->(registered : Beryl::Adapter::Abstract) do
    a = registered.class.new
    if ovh = a.as?(Beryl::Adapter::OvhBase)
      ovh.client = build_fake_ovh_client(t)
    end
    a.env = env
    a.as(Beryl::Adapter::Abstract)
  end
end

private OVH_ENV = {"OVH_APPLICATION_KEY" => "ak", "OVH_APPLICATION_SECRET" => "as", "OVH_CONSUMER_KEY" => "ck"}
private FAKE_IP = ->(_name : String) { "192.0.2.10".as(String?) }

private def no_api(t : FakeOvhTransport) : Bool
  t.requests.none? { |r| !r.url.ends_with?("/auth/time") }
end

describe "Beryl::CLI::Scan.provider_facts" do
  it "référence de la fiche : inventaire lu chez l'hébergeur" do
    with_facts_config do |root|
      ref, inv = Beryl::CLI::Scan.provider_facts(root.resolve("srv1"), nil, nil, nil, facts_fresh(facts_transport, OVH_ENV), FAKE_IP)
      ref.try(&.value).should eq FACTS_SN
      inv.try(&.commercial_range).should eq "advance-1"
    end
  end

  it "fiche sans référence : serveur trouvé par son IP publique" do
    with_facts_config do |root|
      ref, inv = Beryl::CLI::Scan.provider_facts(root.resolve("srv2"), nil, nil, nil, facts_fresh(facts_transport, OVH_ENV), FAKE_IP)
      ref.try(&.value).should eq FACTS_SN
      inv.try(&.rack).should eq "G123A"
    end
  end

  it "identifiants absents : référence de la fiche gardée, sans appel à l'API" do
    with_facts_config do |root|
      t = facts_transport
      ref, inv = Beryl::CLI::Scan.provider_facts(root.resolve("srv1"), nil, nil, nil, facts_fresh(t, {} of String => String), FAKE_IP)
      ref.try(&.value).should eq FACTS_SN
      inv.should be_nil
      no_api(t).should be_true
    end
  end

  it "hébergeur sans adaptateur : rien" do
    with_facts_config do |root|
      t = facts_transport
      Beryl::CLI::Scan.provider_facts(root.resolve("srv1"), "hetzner", nil, nil, facts_fresh(t, OVH_ENV), FAKE_IP).should eq({nil, nil})
      no_api(t).should be_true
    end
  end
end

describe "Beryl::CLI::Scan.render_yaml : bloc de l'hébergeur" do
  it "Scaleway : server_id et zone" do
    with_facts_config do |root|
      ref = Beryl::Adapter::ServerRef.new("scaleway", "11111111-2222-3333-4444-555555555555", "pl-waw-3")
      yaml = Beryl::CLI::Scan.render_yaml(root.resolve("srv2"), "srv2", [] of Beryl::CLI::Scan::PoolSpec, provider_override: "scaleway", ref: ref)
      yaml.should contain("scaleway:\n  server_id: 11111111-2222-3333-4444-555555555555\n  zone: pl-waw-3\n")
    end
  end

  it "Dedibox : identifiant entier écrit nu" do
    with_facts_config do |root|
      ref = Beryl::Adapter::ServerRef.new("dedibox", "186260")
      yaml = Beryl::CLI::Scan.render_yaml(root.resolve("srv2"), "srv2", [] of Beryl::CLI::Scan::PoolSpec, provider_override: "dedibox", ref: ref)
      yaml.should contain("dedibox:\n  server_id: 186260\n")
    end
  end
end

describe "Beryl::CLI::Scan.ask_ref" do
  it "Dedibox : identifiant entier accepté" do
    with_facts_config do |root|
      ref = Beryl::CLI::Scan.ask_ref(root.resolve("srv2"), "dedibox", false, ->(_p : String) { "186260" })
      ref.as(Beryl::Adapter::ServerRef).value.should eq "186260"
    end
  end

  it "Dedibox : identifiant invalide refusé" do
    with_facts_config do |root|
      Beryl::CLI::Scan.ask_ref(root.resolve("srv2"), "dedibox", false, ->(_p : String) { "abc" }).should be_false
    end
  end

  it "--non-interactive : refus, sans question" do
    with_facts_config do |root|
      asked = false
      Beryl::CLI::Scan.ask_ref(root.resolve("srv2"), "scaleway", true, ->(_p : String) { asked = true; "" }).should be_false
      asked.should be_false
    end
  end

  it "OVH (référence trouvée par IP, rien à saisir) et hébergeur inconnu : pas de question" do
    with_facts_config do |root|
      Beryl::CLI::Scan.ask_ref(root.resolve("srv2"), nil, false, ->(_p : String) { raise "question posée" }).should be_nil
      Beryl::CLI::Scan.ask_ref(root.resolve("srv2"), "hetzner", false, ->(_p : String) { raise "question posée" }).should be_nil
    end
  end
end
