require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../support/fake_dns_provider"
require "../../support/fake_scaleway_transport"
require "../../../src/beryl/cli/dns_apply"
require "../../../src/beryl/cli/dns_alias"
require "../../../src/beryl/cli/dns_purge"

# `beryl dns host`, `alias` et `purge` par les adaptateurs : la zone chez
# son `dns_provider` (ici Gandi, factice), le reverse chez l'hébergeur du
# serveur (OVH, sur un faux transport).

private SILENT = ->(_m : String) { nil }

# Configuration jetable : zone chez Gandi, deux serveurs OVH. `srv1` a un
# inventaire périmé (203.0.113.10, OVH déclare 203.0.113.30) ; `nu` n'en a
# pas.
private def with_dns_config(&)
  root = File.join(Dir.tempdir, "beryl-dns-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.domain.yml"),
    "dns_provider: gandi\nssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), <<-YAML)
    provider: ovh
    ovh:
      service_name: ns1.eu
    inventory:
      ipv4: 203.0.113.10
      ipv6: "2001:db8:10::1"
      ipv6_block: "2001:db8:10::/56"
    YAML
  File.write(File.join(dom, "nu.host.yml"), "provider: ovh\novh:\n  service_name: ns2.eu\n")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# OVH factice : reverse accepté ; `ns1.eu` déclare 203.0.113.30 et son bloc
# IPv6, `ns2.eu` son IPv4 seule.
private def ovh_transport : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("POST", /\/ip\/.+\/reverse$/, status: 200, body: %({"ipReverse":"x","reverse":"y"}))
  t.stub("GET", /dedicated\/server\/ns1\.eu$/, status: 200, body: %({"ip":"203.0.113.30"}))
  t.stub("GET", /dedicated\/server\/ns1\.eu\/specifications\/network$/, status: 200, body: %({"routing":{"ipv6":{"ip":"2001:db8:10::/56"}}}))
  t.stub("GET", /dedicated\/server\/ns2\.eu$/, status: 200, body: %({"ip":"203.0.113.20","commercialRange":"rise-1"}))
  t.stub("GET", /dedicated\/server\/ns2\.eu\/.*/, status: 404, body: %({"message":"absent"}))
  t.stub("GET", /\/services|serviceInfos/, status: 404, body: %({"message":"absent"}))
  t
end

# Adaptateurs neufs : le faux Gandi pour la zone, OVH pour les serveurs.
private def fresh(dns : FakeDnsAdapter, t : FakeOvhTransport) : Beryl::CLI::AdapterScope::Fresh
  ovh = Beryl::Adapter::Ovh.new
  ovh.client = build_fake_ovh_client(t)
  ->(registered : Beryl::Adapter::Abstract) do
    registered.name == "gandi" ? dns.as(Beryl::Adapter::Abstract) : ovh.as(Beryl::Adapter::Abstract)
  end
end

private def reverses(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("POST")).map { |r| "#{r.url.split("/ip/").last} #{r.body}" }
end

describe Beryl::CLI::DnsApply do
  it "dns host : forward dans la zone du dns_provider, reverse chez l'hébergeur ; IPv4 relue chez lui, IPv6 de la fiche" do
    dns = FakeDnsAdapter.new([Beryl::DnsEntry.new("srv1", "A", "198.51.100.9")], "gandi")
    t = ovh_transport
    with_dns_config do |root|
      with_fake_dns(dns) do
        host = Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
        r = Beryl::CLI::DnsApply.for_host(host, nil, nil, false, true, fresh: fresh(dns, t))
        r.outcome.applied?.should be_true
        r.warnings.should be_empty
      end
    end
    dns.records("initech.example", "srv1").map { |e| {e.type, e.value} }.should eq [{"A", "203.0.113.30"}, {"AAAA", "2001:db8:10::1"}]
    dns.refreshed.should eq 1
    reverses(t).should eq [
      %(203.0.113.30/reverse {"ipReverse":"203.0.113.30","reverse":"srv1.initech.example."}),
      %(2001:db8:10::%2F56/reverse {"ipReverse":"2001:db8:10::1","reverse":"srv1.initech.example."}),
    ]
  end

  it "dns host : clé OVH sans le droit de lister les blocs, forward posé, la commande de régénération est donnée" do
    dns = FakeDnsAdapter.new([] of Beryl::DnsEntry, "gandi")
    t = ovh_transport
    t.stub("GET", /\/ip\?/, status: 403, body: %({"message":"This call has not been granted"}))
    with_dns_config do |root|
      File.write(File.join(root, "initech", "initech.example", "v6.host.yml"),
        "provider: ovh\novh:\n  service_name: ns2.eu\ninventory:\n  ipv4: 203.0.113.20\n  ipv6: \"2001:db8:20::1\"\n")
      with_fake_dns(dns) do
        host = Beryl::Config::Root.load(root).resolve("v6", account_hint: "initech")
        r = Beryl::CLI::DnsApply.for_host(host, nil, nil, false, true, fresh: fresh(dns, t))
        r.outcome.applied?.should be_true
        r.warnings.join.should contain("beryl add-provider ovh --account=initech --regen-credentials --apply")
      end
    end
    reverses(t).size.should eq 1 # IPv4 seulement
  end

  it "dns host : fiche sans inventaire, adresses lues chez l'hébergeur" do
    dns = FakeDnsAdapter.new([] of Beryl::DnsEntry, "gandi")
    t = ovh_transport
    with_dns_config do |root|
      with_fake_dns(dns) do
        host = Beryl::Config::Root.load(root).resolve("nu", account_hint: "initech")
        Beryl::CLI::DnsApply.for_host(host, nil, nil, false, true, fresh: fresh(dns, t)).outcome.applied?.should be_true
      end
    end
    dns.records("initech.example", "nu", "A").map(&.value).should eq ["203.0.113.20"]
  end

  it "scan --dns, Scaleway : référence donnée par scan, reverse et nom posés chez l'hébergeur" do
    id = "11111111-2222-3333-4444-555555555555"
    dns = FakeDnsAdapter.new([] of Beryl::DnsEntry, "gandi")
    t = FakeScalewayTransport.new
    t.stub("GET", /zones\/pl-waw-3\/servers\/#{id}$/, 200,
      %({"id":"#{id}","status":"ready","name":"old","zone":"pl-waw-3","ips":[{"id":"ip-1","address":"192.0.2.30","version":"IPv4"}]}))
    t.stub("PATCH", /zones\/pl-waw-3\/servers\/#{id}$/, 200, %({"id":"#{id}","status":"ready","zone":"pl-waw-3","ips":[]}))
    scw = Beryl::Adapter::Scaleway.new
    scw.client = build_fake_scaleway_client(t)
    fresh = ->(registered : Beryl::Adapter::Abstract) do
      registered.name == "gandi" ? dns.as(Beryl::Adapter::Abstract) : scw.as(Beryl::Adapter::Abstract)
    end
    with_dns_config do |root|
      File.write(File.join(root, "initech", "initech.example", "web1.host.yml"), "provider: scaleway\n")
      with_fake_dns(dns) do
        host = Beryl::Config::Root.load(root).resolve("web1", account_hint: "initech")
        ref = Beryl::Adapter::ServerRef.new("scaleway", id, "pl-waw-3")
        r = Beryl::CLI::DnsApply.for_host(host, "web1", nil, false, true, fresh: fresh, ref: ref)
        r.outcome.applied?.should be_true
        r.warnings.should be_empty
      end
    end
    dns.records("initech.example", "web1", "A").map(&.value).should eq ["192.0.2.30"]
    bodies = t.requests.select(&.method.==("PATCH")).map { |q| JSON.parse(q.body.not_nil!).as_h.keys }
    bodies.should eq [["reverse"], ["name"]]
  end

  it "dns host : essai à blanc, aucun appel d'écriture" do
    dns = FakeDnsAdapter.new([] of Beryl::DnsEntry, "gandi")
    t = ovh_transport
    with_dns_config do |root|
      with_fake_dns(dns) do
        host = Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
        Beryl::CLI::DnsApply.for_host(host, nil, nil, true, true, fresh: fresh(dns, t)).outcome.dry_run?.should be_true
      end
    end
    dns.replaced.should be_empty
    reverses(t).should be_empty
  end

  it "forward partagé (scan) : refus clair sans adaptateur DNS du nom donné" do
    with_dns_config do |root|
      host = Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
      Beryl::Adapter.unregister("gandi")
      begin
        expect_raises(Exception, /gandi/) do
          Beryl::CLI::DnsApply.forward_via_dns_provider(host, "initech.example", "srv1", "203.0.113.10", nil, SILENT)
        end
      ensure
        Beryl::Adapter.register(Beryl::Adapter::Gandi.new)
      end
    end
  end
end

describe Beryl::CLI::DnsAlias do
  it "pose l'alias dans la zone du dns_provider, sans reverse" do
    dns = FakeDnsAdapter.new([] of Beryl::DnsEntry, "gandi")
    t = ovh_transport
    with_dns_config do |root|
      with_fake_dns(dns) do
        code = Beryl::CLI::DnsAlias.run(root, ["srv1", "--name=headscale", "--account=initech", "--apply"], fresh: fresh(dns, t))
        code.should eq Beryl::CLI::DnsAlias::EXIT_OK
      end
    end
    dns.records("initech.example", "headscale").map(&.value).sort.should eq ["2001:db8:10::1", "203.0.113.30"]
    reverses(t).should be_empty
  end
end

describe Beryl::CLI::DnsPurge do
  it "réécrit chaque rrset touché sans les valeurs des serveurs rendus" do
    dns = FakeDnsAdapter.new([
      Beryl::DnsEntry.new("srv1", "A", "203.0.113.10"),
      Beryl::DnsEntry.new("", "A", "203.0.113.10"),
      Beryl::DnsEntry.new("", "A", "192.0.2.1"),
      Beryl::DnsEntry.new("www", "CNAME", "srv1.initech.example."),
      Beryl::DnsEntry.new("garde", "A", "192.0.2.1"),
    ], "gandi")
    with_dns_config do |root|
      with_fake_dns(dns) do
        Beryl::CLI::DnsPurge.run(root, ["srv1", "--apply"]).should eq Beryl::CLI::DnsPurge::EXIT_OK
      end
    end
    dns.records("initech.example").map { |e| {e.name, e.type, e.value} }.sort.should eq [
      {"", "A", "192.0.2.1"},
      {"garde", "A", "192.0.2.1"},
    ]
    dns.refreshed.should eq 1
  end
end
