require "../../spec_helper"
require "../../support/fake_scaleway_transport"
require "../../../src/beryl/cli/provider_shortcut"

# Raccourci `<société>/<ID>` : l'adaptateur reconnaît l'identifiant, trouve
# la zone (Scaleway) et l'IP publique.

private UUID = "11111111-2222-3333-4444-555555555555"

describe Beryl::CLI::ProviderShortcut do
  it "Scaleway : UUID → zone cherchée dans toutes les zones, puis IP" do
    t = FakeScalewayTransport.new
    t.stub("GET", /\/zones\/fr-par-1\/servers\/#{UUID}$/, 404, %({"message":"not found"}))
    t.stub("GET", /\/zones\/[a-z-0-9]+\/servers\/#{UUID}$/, 404, %({"message":"not found"}))
    t.stub("GET", /\/zones\/pl-waw-3\/servers\/#{UUID}$/, 200,
      %({"id":"#{UUID}","status":"ready","name":"srv1","zone":"pl-waw-3","ips":[{"id":"ip-1","address":"192.0.2.30","version":"IPv4"}]}))
    a = Beryl::Adapter::Scaleway.new
    a.client = build_fake_scaleway_client(t)
    Beryl::CLI::ProviderShortcut.resolve(UUID, a).should eq({ip: "192.0.2.30", server_id: UUID, zone: "pl-waw-3"})
  end

  it "nom d'hôte ordinaire, ou hébergeur sans raccourci (OVH) : nil, sans appel" do
    t = FakeScalewayTransport.new
    a = Beryl::Adapter::Scaleway.new
    a.client = build_fake_scaleway_client(t)
    Beryl::CLI::ProviderShortcut.resolve("srv1", a).should be_nil
    Beryl::CLI::ProviderShortcut.resolve(UUID, Beryl::Adapter::Ovh.new).should be_nil
    t.requests.should be_empty
  end
end
