require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/ovh_credentials"

# Clé du coffre 200 (application 77) ; 100 et 300 : anciennes clés de beryl.
private def current_info : OvhApi::Endpoints::CredentialInfo
  OvhApi::Endpoints::CredentialInfo.new(
    credential_id: 200_i64, application_id: 77_i64, creation: Time.utc(2026, 12, 2),
    expiration: nil, last_use: nil, status: "validated", ovh_support: false)
end

private def transport : FakeOvhTransport
  t = FakeOvhTransport.new
  t.stub("GET", /\/me\/api\/credential\?applicationId=77$/, status: 200, body: "[300,200,100]")
  t.stub("GET", /\/me\/api\/credential\/100$/, status: 200,
    body: %({"credentialId":100,"status":"validated","creation":"2026-10-01T10:00:00+02:00","lastUse":"2026-11-30T08:00:00+01:00","expiration":null}))
  t.stub("GET", /\/me\/api\/credential\/300$/, status: 200,
    body: %({"credentialId":300,"status":"pendingValidation","creation":"2026-12-02T11:00:00+01:00","lastUse":null,"expiration":"2026-12-02T12:00:00+01:00"}))
  t
end

describe Beryl::CLI::OvhCredentials do
  it "autres clés : celles de l'application de beryl seulement, sans la clé du coffre, par numéro" do
    t = transport
    old = Beryl::CLI::OvhCredentials.others(build_fake_ovh_client(t), current_info)
    old.map(&.id).should eq [100_i64, 300_i64]
    t.requests.map(&.url).should_not contain("https://eu.api.ovh.com/1.0/me/api/credential/200")
    t.requests.select(&.method.==("DELETE")).should be_empty
  end

  it "ligne : statut et jours, jamais utilisée, sans expiration" do
    old = Beryl::CLI::OvhCredentials.others(build_fake_ovh_client(transport), current_info)
    Beryl::CLI::OvhCredentials.describe(old[0]).should eq "100 : validated, créée le 2026-10-01, dernier usage 2026-11-30, expiration illimitée"
    Beryl::CLI::OvhCredentials.describe(old[1]).should eq "300 : pendingValidation, créée le 2026-12-02, dernier usage jamais, expiration 2026-12-02"
  end

  it "aucune autre clé : liste vide" do
    t = FakeOvhTransport.new
    t.stub("GET", /\/me\/api\/credential\?applicationId=77$/, status: 200, body: "[200]")
    Beryl::CLI::OvhCredentials.others(build_fake_ovh_client(t), current_info).should be_empty
  end
end
