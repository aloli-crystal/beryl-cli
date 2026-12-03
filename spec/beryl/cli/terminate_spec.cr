require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/terminate"

private SN = "ns1.ip-1-2-3.eu"

private INFOS = %({"expiration":"2026-12-18","engagedUpTo":null,"status":"ok","canDeleteAtExpiration":true,) +
                %("renew":{"automatic":true,"deleteAtExpiration":false,"forced":false,"manualPayment":false,"period":1}})

private def transport_with(body : String) : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /dedicated\/server\/#{Regex.escape(SN)}\/serviceInfos$/, status: 200, body: body)
  t.stub("PUT", /dedicated\/server\/#{Regex.escape(SN)}\/serviceInfos$/, status: 200, body: "null")
  t
end

private def billing(json : String) : Beryl::CLI::Terminate::Billing
  Beryl::CLI::Terminate.parse(JSON.parse(json))
end

describe Beryl::CLI::Terminate do
  # Dates en français : LC_TIME fixé par spec_helper.
  it "lit l'échéance, l'engagement et le renouvellement de serviceInfos" do
    b = billing(INFOS)
    b.expiration.should eq "2026-12-18"
    b.engaged_up_to.should be_nil
    b.automatic.should be_true
    b.delete_at_expiration.should be_false
    b.can_delete_at_expiration.should be_true
  end

  it "réponse sans canDeleteAtExpiration : laisse OVH trancher" do
    billing(%({"expiration":"2026-12-18","renew":{"deleteAtExpiration":false}})).can_delete_at_expiration.should be_true
  end

  it "résilier : renvoie l'objet renew entier, deleteAtExpiration seul changé" do
    t = transport_with(INFOS)
    Beryl::CLI::Terminate.set_delete_at_expiration(build_fake_ovh_client(t), SN, true)
    put = t.requests.find!(&.method.==("PUT"))
    JSON.parse(put.body).should eq JSON.parse(
      %({"renew":{"automatic":true,"deleteAtExpiration":true,"forced":false,"manualPayment":false,"period":1}}))
  end

  it "--undo : remet deleteAtExpiration à false" do
    t = transport_with(INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":true)))
    Beryl::CLI::Terminate.set_delete_at_expiration(build_fake_ovh_client(t), SN, false)
    JSON.parse(t.requests.find!(&.method.==("PUT")).body)["renew"]["deleteAtExpiration"].as_bool.should be_false
  end

  it "plan : à résilier, déjà résilié, refusé par OVH" do
    a = Beryl::CLI::Terminate.action_text(billing(INFOS), false, "2026-11-30")
    a[:change].should be_true
    a[:text].should contain "supprimé le 18/12/2026"
    done = billing(INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":true)))
    Beryl::CLI::Terminate.action_text(done, false, "2026-11-30")[:change].should be_false
    refused = billing(INFOS.sub(%("canDeleteAtExpiration":true), %("canDeleteAtExpiration":false)))
    r = Beryl::CLI::Terminate.action_text(refused, false, "2026-11-30")
    r[:change].should be_false
    r[:text].should contain "REFUSÉ"
  end

  it "plan : un engagement en cours est annoncé, un engagement échu ne l'est pas" do
    engaged = billing(INFOS.sub(%("engagedUpTo":null), %("engagedUpTo":"2027-03-31")))
    Beryl::CLI::Terminate.action_text(engaged, false, "2026-11-30")[:text].should contain "engagement dû jusqu'au 31/03/2027"
    Beryl::CLI::Terminate.action_text(engaged, false, "2027-04-01")[:text].should_not contain "engagement"
  end

  it "plan --undo : seul un serveur résilié change" do
    Beryl::CLI::Terminate.action_text(billing(INFOS), true, "2026-11-30")[:change].should be_false
    done = billing(INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":true)))
    Beryl::CLI::Terminate.action_text(done, true, "2026-11-30")[:change].should be_true
  end

  it "plan --undo : un serveur expiré n'est plus rétabli par l'API" do
    expired = billing(INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":true)).sub(%("status":"ok"), %("status":"expired")))
    e = Beryl::CLI::Terminate.action_text(expired, true, "2026-12-03")
    e[:change].should be_false
    e[:text].should contain "EXPIRÉ le 18/12/2026"
    e[:text].should contain "à repayer dans l'espace client OVH"
  end

  it "ligne d'état" do
    Beryl::CLI::Terminate.billing_text(billing(INFOS), "99.99").should eq \
      "échéance 18/12/2026, 99.99 €/mois HT, renouvellement automatique"
    done = billing(INFOS.sub(%("deleteAtExpiration":false), %("deleteAtExpiration":true)))
    Beryl::CLI::Terminate.billing_text(done, nil).should eq "échéance 18/12/2026, RÉSILIÉ (supprimé à l'échéance)"
  end
end
