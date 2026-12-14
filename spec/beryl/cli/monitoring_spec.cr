require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/monitoring"

private CONFIG = File.expand_path("../../fixtures/config/inventory", __DIR__)

# API OVH factice : supervision coupée sur les deux serveurs de la fixture.
private def transport : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /dedicated\/server\/ns10[01]\.eu$/, status: 200, body: %({"monitoring":false}))
  t.stub("PUT", /dedicated\/server\/ns10[01]\.eu$/, status: 200, body: "null")
  t
end

private def fresh_ovh(t : FakeOvhTransport) : Beryl::CLI::AdapterScope::Fresh
  a = Beryl::Adapter::Ovh.new
  a.client = build_fake_ovh_client(t)
  ->(_registered : Beryl::Adapter::Abstract) { a.as(Beryl::Adapter::Abstract) }
end

private def puts_of(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("PUT")).map { |r| "#{r.url.split("/server/").last} #{r.body}" }
end

describe Beryl::CLI::Monitoring do
  it "texte d'état" do
    Beryl::CLI::Monitoring.status_text(true).should eq "monitoring actif"
    Beryl::CLI::Monitoring.status_text(false).should eq "monitoring coupé"
    Beryl::CLI::Monitoring.status_text(nil).should contain "illisible"
  end

  it "portée : écarte en le disant un serveur sans hébergeur qui supervise" do
    Beryl::CLI::Monitoring.run(CONFIG, ["nu"], fresh: fresh_ovh(transport)).should eq(Beryl::CLI::Monitoring::EXIT_USAGE)
  end

  it "on, essai à blanc : lit l'état, ne change rien" do
    t = transport
    Beryl::CLI::Monitoring.run(CONFIG, ["initech.example", "on"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Monitoring::EXIT_OK)
    puts_of(t).should be_empty
  end

  it "on --apply : remet en service chaque serveur de la portée" do
    t = transport
    Beryl::CLI::Monitoring.run(CONFIG, ["initech.example", "on", "--apply"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Monitoring::EXIT_OK)
    puts_of(t).sort.should eq [%(ns100.eu {"monitoring":true}), %(ns101.eu {"monitoring":true})]
  end

  it "erreur de l'API : signalée par serveur, code 7" do
    t = transport
    t.stub("GET", /dedicated\/server\/ns101\.eu$/, status: 500, body: %({"message":"boom"}))
    Beryl::CLI::Monitoring.run(CONFIG, ["initech.example"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Monitoring::EXIT_API_ERROR)
  end
end
