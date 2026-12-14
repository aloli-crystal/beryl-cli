require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/terminate"

private CONFIG = File.expand_path("../../fixtures/config/inventory", __DIR__)

private INFOS = %({"expiration":"2026-12-18","engagedUpTo":null,"status":"ok","canDeleteAtExpiration":true,) +
                %("renew":{"automatic":true,"deleteAtExpiration":false,"forced":false,"manualPayment":false,"period":1}})

# API OVH factice dont la facturation suit les PUT : un serveur résilié se
# relit résilié (vérification de `terminate` après le changement).
private class BillingTransport < FakeOvhTransport
  @terminating = {} of String => Bool

  def request(method, url, headers, body) : {Int32, String}
    if m = url.match(/dedicated\/server\/([^\/]+)\/serviceInfos$/)
      @requests << Request.new(method: method, url: url, headers: headers, body: body)
      sn = m[1]
      if method == "PUT"
        @terminating[sn] = JSON.parse(body)["renew"]["deleteAtExpiration"].as_bool
        return {200, "null"}
      end
      flag = @terminating[sn]? || false
      return {200, INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":#{flag}))}
    end
    super
  end
end

private def billing(**fields) : Beryl::Adapter::Billing
  Beryl::Adapter::Billing.new(**{expiration: "2026-12-18", automatic_renewal: true}.merge(fields))
end

# Adaptateur OVH branché sur `t`, rendu pour chaque compte.
private def fresh_ovh(t : FakeOvhTransport) : Beryl::CLI::AdapterScope::Fresh
  a = Beryl::Adapter::Ovh.new
  a.client = build_fake_ovh_client(t)
  ->(_registered : Beryl::Adapter::Abstract) { a.as(Beryl::Adapter::Abstract) }
end

private def puts_of(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("PUT")).map(&.url.split("/server/").last)
end

describe Beryl::CLI::Terminate do
  # Dates en français : LC_TIME fixé par spec_helper.
  it "plan : à résilier, déjà résilié, refusé par l'hébergeur" do
    a = Beryl::CLI::Terminate.action_text(billing, false, "2026-11-30", "OVHcloud")
    a[:change].should be_true
    a[:text].should contain "supprimé le 18/12/2026"
    Beryl::CLI::Terminate.action_text(billing(terminating: true), false, "2026-11-30", "OVHcloud")[:change].should be_false
    r = Beryl::CLI::Terminate.action_text(billing(can_terminate: false), false, "2026-11-30", "OVHcloud")
    r[:change].should be_false
    r[:text].should eq "REFUSÉ par OVHcloud — résiliation par son espace client"
  end

  it "plan : un engagement en cours est annoncé, un engagement échu ne l'est pas" do
    engaged = billing(engaged_up_to: "2027-03-31")
    Beryl::CLI::Terminate.action_text(engaged, false, "2026-11-30", "OVHcloud")[:text].should contain "engagement dû jusqu'au 31/03/2027"
    Beryl::CLI::Terminate.action_text(engaged, false, "2027-04-01", "OVHcloud")[:text].should_not contain "engagement"
  end

  it "plan --undo : seul un serveur résilié change" do
    Beryl::CLI::Terminate.action_text(billing, true, "2026-11-30", "OVHcloud")[:change].should be_false
    Beryl::CLI::Terminate.action_text(billing(terminating: true), true, "2026-11-30", "OVHcloud")[:change].should be_true
  end

  it "plan --undo : un serveur expiré n'est plus rétabli par l'API" do
    e = Beryl::CLI::Terminate.action_text(billing(terminating: true, expired: true), true, "2026-12-03", "OVHcloud")
    e[:change].should be_false
    e[:text].should contain "EXPIRÉ le 18/12/2026"
    e[:text].should contain "à repayer dans l'espace client de OVHcloud"
  end

  it "ligne d'état : prix mensuel ou de la période, écart de statut" do
    monthly = Beryl::Adapter::Price.new(99.99, "EUR", 1)
    Beryl::CLI::Terminate.billing_text(billing(price: monthly)).should eq \
      "échéance 18/12/2026, 99.99 € / mois HT, renouvellement automatique"
    yearly = Beryl::Adapter::Price.new(136.69, "EUR", 12)
    Beryl::CLI::Terminate.billing_text(billing(price: yearly, status: "unPaid")).should eq \
      "échéance 18/12/2026, 136.69 € / 12 mois HT, renouvellement automatique, statut unPaid"
    Beryl::CLI::Terminate.billing_text(billing(terminating: true)).should eq "échéance 18/12/2026, RÉSILIÉ (supprimé à l'échéance)"
  end

  it "ligne après changement : nomme l'hébergeur" do
    Beryl::CLI::Terminate.done_text(billing, false, "OVHcloud").should eq "résilié, supprimé par OVHcloud le 18/12/2026"
  end

  it "portée : écarte en le disant un serveur sans hébergeur qui résilie" do
    Beryl::CLI::Terminate.run(CONFIG, ["nu"], fresh: fresh_ovh(BillingTransport.new)).should eq(Beryl::CLI::Terminate::EXIT_USAGE)
  end

  it "essai à blanc : lit la facturation de chaque serveur, ne change rien" do
    t = BillingTransport.new
    Beryl::CLI::Terminate.run(CONFIG, ["initech.example"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Terminate::EXIT_OK)
    puts_of(t).should be_empty
  end

  it "--apply : confirmé par OUI, résilie chaque serveur et vérifie la relecture" do
    t = BillingTransport.new
    code = Beryl::CLI::Terminate.run(CONFIG, ["initech.example", "--apply"], confirm_io: IO::Memory.new("OUI\n"), fresh: fresh_ovh(t))
    code.should eq(Beryl::CLI::Terminate::EXIT_OK)
    puts_of(t).sort.should eq ["ns100.eu/serviceInfos", "ns101.eu/serviceInfos"]
  end

  it "--apply sans OUI : rien n'est changé" do
    t = BillingTransport.new
    code = Beryl::CLI::Terminate.run(CONFIG, ["initech.example", "--apply"], confirm_io: IO::Memory.new("non\n"), fresh: fresh_ovh(t))
    code.should eq(Beryl::CLI::Terminate::EXIT_CANCELLED)
    puts_of(t).should be_empty
  end
end
