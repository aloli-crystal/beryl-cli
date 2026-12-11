require "../../spec_helper"
require "../../support/fake_dns_provider"
require "../../../src/beryl/cli/dns_record"

private ROOT = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "dns-record"))

private def entry(name : String, type : String, value : String) : Beryl::DnsEntry
  Beryl::DnsEntry.new(name, type, value)
end

describe Beryl::CLI::DnsRecord do
  describe ".sub_domain" do
    it "@ et vide désignent le sommet de la zone" do
      Beryl::CLI::DnsRecord.sub_domain("@").should eq("")
      Beryl::CLI::DnsRecord.sub_domain(" _acme-challenge.pkg ").should eq("_acme-challenge.pkg")
    end
  end

  describe ".normalize_target" do
    it "CNAME : nom absolu (point final ajouté)" do
      Beryl::CLI::DnsRecord.normalize_target("CNAME", "_acme-challenge.pkg.example.net")
        .should eq("_acme-challenge.pkg.example.net.")
      Beryl::CLI::DnsRecord.normalize_target("CNAME", "a.example.net.").should eq("a.example.net.")
    end

    it "A / AAAA : adresses validées" do
      Beryl::CLI::DnsRecord.normalize_target("A", "192.0.2.1").should eq("192.0.2.1")
      Beryl::CLI::DnsRecord.normalize_target("AAAA", "2001:db8::1").should eq("2001:db8::1")
      expect_raises(ArgumentError, /IPv4/) { Beryl::CLI::DnsRecord.normalize_target("A", "a.example.net") }
      expect_raises(ArgumentError, /IPv6/) { Beryl::CLI::DnsRecord.normalize_target("AAAA", "192.0.2.1") }
    end

    it "MX : « priorité serveur », serveur absolu" do
      Beryl::CLI::DnsRecord.normalize_target("MX", "10 mx.example.net").should eq("10 mx.example.net.")
      expect_raises(ArgumentError, /priorité/) { Beryl::CLI::DnsRecord.normalize_target("MX", "mx.example.net") }
    end

    it "TXT entre guillemets ; SRV et CAA gérés ; type inconnu refusé" do
      Beryl::CLI::DnsRecord.normalize_target("TXT", "v=spf1 -all").should eq(%("v=spf1 -all"))
      Beryl::CLI::DnsRecord.normalize_target("SRV", "0 0 443 mail.example.org").should eq("0 0 443 mail.example.org.")
      Beryl::CLI::DnsRecord.normalize_target("CAA", "0 issue letsencrypt.org").should eq(%(0 issue "letsencrypt.org"))
      expect_raises(ArgumentError, /non géré/) { Beryl::CLI::DnsRecord.normalize_target("PTR", "x") }
    end
  end

  it "zone inconnue → usage" do
    root = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "machine-kind"))
    Beryl::CLI::DnsRecord.run(root, ["inconnue.example", "www", "A", "192.0.2.1"]).should eq(Beryl::CLI::DnsRecord::EXIT_USAGE)
  end

  it "zone sans dns_provider → usage" do
    root = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "machine-kind"))
    Beryl::CLI::DnsRecord.run(root, ["initech.example", "www", "A", "192.0.2.1"]).should eq(Beryl::CLI::DnsRecord::EXIT_USAGE)
  end

  it "mauvais nombre d'arguments, --add avec --delete → usage" do
    Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "www", "A"]).should eq(Beryl::CLI::DnsRecord::EXIT_USAGE)
    Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "www", "A", "192.0.2.1", "--add", "--delete"])
      .should eq(Beryl::CLI::DnsRecord::EXIT_USAGE)
  end

  it "simulation : lit le rrset, n'écrit rien" do
    fake = FakeDnsProvider.new([entry("", "A", "192.0.2.1")])
    with_fake_dns(fake) do
      Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "@", "A", "192.0.2.1", "192.0.2.2"]).should eq(Beryl::CLI::DnsRecord::EXIT_OK)
    end
    fake.replaced.should be_empty
    fake.refreshed.should eq(0)
  end

  it "ensemble exact : plusieurs valeurs, les autres retirées" do
    fake = FakeDnsProvider.new([entry("", "A", "192.0.2.1"), entry("", "A", "192.0.2.9"), entry("www", "A", "192.0.2.1")])
    with_fake_dns(fake) do
      Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "@", "A", "192.0.2.1", "192.0.2.2", "--apply"])
        .should eq(Beryl::CLI::DnsRecord::EXIT_OK)
    end
    fake.zone_records("example.net", "", "A").map(&.value).should eq(["192.0.2.1", "192.0.2.2"])
    fake.zone_records("example.net", "www", "A").size.should eq(1)
    fake.refreshed.should eq(1)
  end

  it "--add ajoute une valeur sans toucher aux autres (MX)" do
    fake = FakeDnsProvider.new([entry("", "MX", "1 mx0.example.org.")])
    with_fake_dns(fake) do
      Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "@", "MX", "5 mx1.example.org", "--add", "--apply"])
        .should eq(Beryl::CLI::DnsRecord::EXIT_OK)
    end
    fake.zone_records("example.net", "", "MX").map(&.value).should eq(["1 mx0.example.org.", "5 mx1.example.org."])
  end

  it "--delete retire une valeur précise (TXT écrit sans guillemets chez le fournisseur)" do
    fake = FakeDnsProvider.new([entry("", "TXT", "v=spf1 -all"), entry("", "TXT", "google-site-verification=x")])
    with_fake_dns(fake) do
      Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "@", "TXT", "v=spf1 -all", "--delete", "--apply"])
        .should eq(Beryl::CLI::DnsRecord::EXIT_OK)
    end
    fake.zone_records("example.net", "", "TXT").map(&.value).should eq(["google-site-verification=x"])
  end

  it "rien à changer : aucune écriture, même avec --apply" do
    fake = FakeDnsProvider.new([entry("_sip._tcp", "SRV", "10 60 5060 sip.example.net.")])
    with_fake_dns(fake) do
      Beryl::CLI::DnsRecord.run(ROOT, ["example.net", "_sip._tcp", "SRV", "10 60 5060 sip.example.net", "--apply"])
        .should eq(Beryl::CLI::DnsRecord::EXIT_OK)
    end
    fake.replaced.should be_empty
  end
end
