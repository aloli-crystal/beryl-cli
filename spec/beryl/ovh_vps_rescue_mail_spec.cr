require "../spec_helper"
require "../support/fake_ovh_transport"
require "../../src/beryl/adapters/ovh_vps_rescue_mail"

private SERVICE = "vps-0000.vps.ovh.ca"
private TOKEN   = "abcdef0123456789abcdef"

private def stub_mail(transport, id, subject, link, date = "2026-12-10T07:00:00+01:00")
  transport.stub("GET", /\/email\/history\/#{id}$/, status: 200,
    body: {"body" => "Bonjour,\n#{link}\n", "date" => date, "id" => id, "subject" => subject}.to_json)
end

private def stub_ids(transport, ids)
  transport.stub("GET", /\/email\/history$/, status: 200, body: ids.to_json)
end

private def mail_for(transport) : Beryl::Adapter::OvhVpsRescueMail
  vps = Beryl::Adapter::OvhVps.new
  vps.client = build_fake_ovh_client(transport)
  Beryl::Adapter::OvhVpsRescueMail.new(vps, SERVICE)
end

private def secret_requests(transport)
  transport.requests.select(&.url.ends_with?("/secret/retrieve"))
end

describe Beryl::Adapter::OvhVpsRescueMail do
  it "prend le dernier courriel de rescue de ce VPS et échange son lien contre le mot de passe" do
    transport = FakeOvhTransport.new
    stub_ids(transport, [1, 2, 3, 4])
    stub_mail(transport, 1, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=ancien", "2026-12-09T20:00:00+01:00")
    stub_mail(transport, 2, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=#{TOKEN}")
    stub_mail(transport, 3, "[vps-1111.vps.ovh.ca] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=autre", "2026-12-10T08:00:00+01:00")
    stub_mail(transport, 4, "[#{SERVICE}] Votre facture", "https://www.ovh.com/secret?id=facture", "2026-12-10T08:00:00+01:00")
    transport.stub("POST", /\/secret\/retrieve$/, status: 200, body: %({"secret":"s3cr3t"}))

    mail_for(transport).password.should eq("s3cr3t")

    sent = secret_requests(transport)
    sent.size.should eq(1)
    JSON.parse(sent.first.body)["id"].should eq(TOKEN)
    sent.first.headers.has_key?("X-Ovh-Consumer").should be_false
  end

  it "ignore les courriels antérieurs à la demande de rescue" do
    transport = FakeOvhTransport.new
    stub_ids(transport, [1])
    stub_mail(transport, 1, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=ancien")
    mail = mail_for(transport)
    mail.remember_existing
    mail.password.should be_nil

    stub_ids(transport, [1, 2])
    stub_mail(transport, 2, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=#{TOKEN}")
    transport.stub("POST", /\/secret\/retrieve$/, status: 200, body: %({"secret":"s3cr3t"}))
    mail.password.should eq("s3cr3t")
  end

  it "droit d'API manquant : dit de régénérer la clé" do
    transport = FakeOvhTransport.new
    transport.stub("GET", /\/email\/history$/, status: 403, body: %({"message":"This call has not been granted"}))
    expect_raises(Beryl::Adapter::RescueFailed, /regen-credentials/) { mail_for(transport).remember_existing }
  end

  it "secret indisponible : échoue sans répéter l'identifiant" do
    transport = FakeOvhTransport.new
    stub_ids(transport, [1])
    stub_mail(transport, 1, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/secret?id=#{TOKEN}")
    transport.stub("POST", /\/secret\/retrieve$/, status: 404, body: %({"message":"#{TOKEN} not found"}))
    error = expect_raises(Beryl::Adapter::RescueFailed, /indisponible/) { mail_for(transport).password }
    error.message.to_s.should_not contain(TOKEN)
  end

  it "lien non reconnu : en montre la forme, valeurs masquées" do
    transport = FakeOvhTransport.new
    stub_ids(transport, [1])
    stub_mail(transport, 1, "[#{SERVICE}] Redémarrage en mode rescue [xx1-ovh]", "https://www.ovh.com/voir/#{TOKEN}?cle=abc")
    error = expect_raises(Beryl::Adapter::RescueFailed) { mail_for(transport).password }
    error.message.to_s.should contain("https://www.ovh.com/voir/…?cle=…")
    error.message.to_s.should_not contain(TOKEN)
  end

  describe ".secret_id" do
    it "lit l'identifiant dans la requête, le fragment ou le chemin" do
      [
        "https://www.ovh.com/secret?lang=fr&amp;id=#{TOKEN}",
        "https://www.ovh.com/manager/#/secret?id=#{TOKEN}",
        "<a href=\"https://www.ovh.com/secret/#{TOKEN}\">lien</a>",
        "https://www.ovh.com/manager/#/secret/#{TOKEN}.",
      ].each { |body| Beryl::Adapter::OvhVpsRescueMail.secret_id(body).should eq(TOKEN) }
    end

    it "ignore un lien qui n'est pas chez OVH" do
      Beryl::Adapter::OvhVpsRescueMail.secret_id("https://ovh.com.example/secret?id=#{TOKEN}").should be_nil
    end
  end
end
