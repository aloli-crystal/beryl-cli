require "../../spec_helper"
require "../../support/fake_dns_provider"
require "../../../src/beryl/cli/dns_import"

private ROOT      = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "dns-record"))
private ZONE_FILE = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "dns", "example.net.zone"))

# Zone par défaut d'OVH : NS du sommet, A et TXT de bienvenue.
private def ovh_defaults : Array(Beryl::DnsEntry)
  [
    Beryl::DnsEntry.new("", "NS", "dns200.anycast.me."),
    Beryl::DnsEntry.new("", "A", "192.0.2.250"),
    Beryl::DnsEntry.new("www", "TXT", %("3|welcome")),
    Beryl::DnsEntry.new("pkg", "A", "192.0.2.21"),
  ]
end

describe Beryl::CLI::DnsImport do
  it "arguments : 2 attendus, fichier existant" do
    Beryl::CLI::DnsImport.run(ROOT, ["example.net"]).should eq(Beryl::CLI::DnsImport::EXIT_USAGE)
    Beryl::CLI::DnsImport.run(ROOT, ["example.net", "/nulle/part.zone"]).should eq(Beryl::CLI::DnsImport::EXIT_USAGE)
  end

  it "fichier illisible → usage, rien d'écrit" do
    bad = File.tempname("bad", ".zone")
    File.write(bad, "x IN PTR y.\n")
    fake = FakeDnsProvider.new(ovh_defaults)
    with_fake_dns(fake) do
      Beryl::CLI::DnsImport.run(ROOT, ["example.net", bad, "--apply"]).should eq(Beryl::CLI::DnsImport::EXIT_USAGE)
    end
    fake.replaced.should be_empty
  ensure
    File.delete(bad) if bad && File.exists?(bad)
  end

  it "simulation : rien d'écrit" do
    fake = FakeDnsProvider.new(ovh_defaults)
    with_fake_dns(fake) do
      Beryl::CLI::DnsImport.run(ROOT, ["example.net", ZONE_FILE]).should eq(Beryl::CLI::DnsImport::EXIT_OK)
    end
    fake.replaced.should be_empty
  end

  it "--apply : la zone devient celle du fichier, NS du sommet gardés, valeurs en place non réécrites" do
    fake = FakeDnsProvider.new(ovh_defaults)
    with_fake_dns(fake) do
      Beryl::CLI::DnsImport.run(ROOT, ["example.net", ZONE_FILE, "--apply"]).should eq(Beryl::CLI::DnsImport::EXIT_OK)
    end
    wanted = Beryl::DnsZone.parse(File.read(ZONE_FILE), "example.net")
    Beryl::DnsZone.plan(fake.records, wanted).should be_empty
    fake.zone_records("example.net", "", "NS").map(&.value).should eq(["dns200.anycast.me."])
    fake.zone_records("example.net", "www", "TXT").should be_empty
    fake.replaced.map { |r| {r[0], r[1]} }.should_not contain({"pkg", "A"})
    fake.replaced.first.should eq({"www", "TXT", [] of String, nil})
    fake.refreshed.should eq(1)

    # Relancé : déjà conforme, aucune écriture.
    fake.replaced.clear
    with_fake_dns(fake) do
      Beryl::CLI::DnsImport.run(ROOT, ["example.net", ZONE_FILE, "--apply"]).should eq(Beryl::CLI::DnsImport::EXIT_OK)
    end
    fake.replaced.should be_empty
  end
end

describe Beryl::CLI::DnsExport do
  it "écrit un fichier de zone relisible par import" do
    fake = FakeDnsProvider.new(ovh_defaults + [Beryl::DnsEntry.new("", "TXT", "v=spf1 -all")])
    text = IO::Memory.new
    with_fake_dns(fake) do
      Beryl::CLI::DnsExport.presentable(Beryl::DnsEntry.new("", "TXT", "v=spf1 -all")).should eq(%("v=spf1 -all"))
      Beryl::CLI::DnsExport.run(ROOT, ["example.net", "-a", "inconnue"]).should eq(Beryl::CLI::DnsExport::EXIT_USAGE)
    end
    entries = fake.zone_records("example.net").map { |e| Beryl::DnsEntry.new(e.name, e.type, Beryl::CLI::DnsExport.presentable(e), e.ttl) }
    text << Beryl::DnsZone.format(entries, "example.net")
    Beryl::DnsZone.plan(fake.records, Beryl::DnsZone.parse(text.to_s, "example.net")).should be_empty
  end
end
