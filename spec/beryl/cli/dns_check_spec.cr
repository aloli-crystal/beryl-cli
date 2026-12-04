require "../../spec_helper"
require "../../../src/beryl/cli/dns_check"

describe Beryl::CLI::DnsCheck do
  it "conforme : l'adresse de la fiche est publiée" do
    Beryl::CLI::DnsCheck.problem("ren.example.net", "192.0.2.8", ["192.0.2.8"]).should be_nil
  end

  it "nom inconnu du DNS : signalé avec l'adresse attendue" do
    Beryl::CLI::DnsCheck.problem("ren.example.net", "192.0.2.8", [] of String).not_nil!.should contain("inconnu du DNS (attendu : 192.0.2.8")
  end

  it "mauvaise adresse : signalée avec celle publiée" do
    msg = Beryl::CLI::DnsCheck.problem("ren.example.net", "192.0.2.8", ["198.51.100.1"]).not_nil!
    msg.should contain("pointe sur 198.51.100.1")
    msg.should contain("192.0.2.8")
  end

  it "résolution : nom introuvable → aucune adresse" do
    Beryl::CLI::DnsCheck.resolved_ipv4("absent.invalid").should eq([] of String)
  end
end
