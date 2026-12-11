require "../spec_helper"
require "../../src/beryl/dns_zone"

private ZONE_FILE = File.expand_path(File.join(__DIR__, "..", "fixtures", "dns", "example.net.zone"))

private def entry(name : String, type : String, value : String, ttl : Int32? = nil) : Beryl::DnsEntry
  Beryl::DnsEntry.new(name, type, value, ttl)
end

describe Beryl::DnsZone do
  describe ".normalize" do
    it "SRV : « priorité poids port cible », cible absolue" do
      Beryl::DnsZone.normalize("SRV", "0 0 443 mail.example.org").should eq("0 0 443 mail.example.org.")
      expect_raises(ArgumentError, /SRV/) { Beryl::DnsZone.normalize("SRV", "0 443 mail.example.org") }
      expect_raises(ArgumentError, /SRV/) { Beryl::DnsZone.normalize("SRV", "0 0 99999 mail.example.org") }
    end

    it "CAA : drapeaux, étiquette en minuscules, valeur entre guillemets" do
      Beryl::DnsZone.normalize("CAA", "0 ISSUE letsencrypt.org").should eq(%(0 issue "letsencrypt.org"))
      Beryl::DnsZone.normalize("CAA", %(128 iodef "mailto:x@example.net")).should eq(%(128 iodef "mailto:x@example.net"))
      expect_raises(ArgumentError, /CAA/) { Beryl::DnsZone.normalize("CAA", "issue letsencrypt.org") }
    end

    it "TXT : entre guillemets, coupé en chaînes de 255 au plus" do
      Beryl::DnsZone.normalize("TXT", "v=spf1 -all").should eq(%("v=spf1 -all"))
      Beryl::DnsZone.normalize("TXT", %("déjà" "coupé")).should eq(%("déjà" "coupé"))
      long = Beryl::DnsZone.normalize("TXT", "a" * 300)
      long.should eq(%("#{"a" * 255}" "#{"a" * 45}"))
      Beryl::DnsZone.unquote(long).should eq("a" * 300)
    end

    it "NS et CNAME : un nom, absolu" do
      Beryl::DnsZone.normalize("NS", "ns1.example.org").should eq("ns1.example.org.")
      expect_raises(ArgumentError, /nom de domaine/) { Beryl::DnsZone.normalize("CNAME", "a b") }
    end
  end

  describe ".same?" do
    it "ignore guillemets, découpe des TXT, casse des noms et écriture des IPv6" do
      Beryl::DnsZone.same?("TXT", %("v=spf1 -all"), "v=spf1 -all").should be_true
      Beryl::DnsZone.same?("TXT", %("ab" "cd"), %("abcd")).should be_true
      Beryl::DnsZone.same?("MX", "10 MX.example.net.", "10  mx.example.net.").should be_true
      Beryl::DnsZone.same?("AAAA", "2001:db8:0:0::1", "2001:db8::1").should be_true
      Beryl::DnsZone.same?("A", "192.0.2.1", "192.0.2.2").should be_false
    end
  end

  describe ".apply_mode" do
    before = [%("v=a"), %("v=b")]

    it "Set : l'ensemble exact, valeurs en place gardées telles quelles" do
      Beryl::DnsZone.apply_mode(Beryl::DnsZone::Mode::Set, "TXT", before, ["v=b", %("v=c")]).should eq([%("v=b"), %("v=c")])
    end

    it "Add : ajoute sans retirer, sans doublon" do
      Beryl::DnsZone.apply_mode(Beryl::DnsZone::Mode::Add, "TXT", before, [%("v=a"), %("v=c")]).should eq([%("v=a"), %("v=b"), %("v=c")])
    end

    it "Delete : retire les valeurs données seulement" do
      Beryl::DnsZone.apply_mode(Beryl::DnsZone::Mode::Delete, "TXT", before, ["v=a", "v=z"]).should eq([%("v=b")])
    end
  end

  describe ".parse" do
    it "lit un fichier de zone complet : $ORIGIN, $TTL, @, nom omis, parenthèses, commentaires, noms relatifs" do
      entries = Beryl::DnsZone.parse(File.read(ZONE_FILE), "example.net")
      entries.should contain(entry("", "A", "185.199.108.153", 3600))
      entries.should contain(entry("", "A", "185.199.109.153", 3600))
      entries.should contain(entry("", "AAAA", "2606:50c0:8000::153", 300))
      entries.should contain(entry("", "MX", "1 mx0.mail.example.org.", 3600))
      entries.should contain(entry("", "TXT", %("v=spf1 include:mx.example.org ~all"), 3600))
      entries.should contain(entry("", "CAA", %(0 issue "letsencrypt.org"), 3600))
      entries.should contain(entry("_autodiscover._tcp", "SRV", "0 0 443 mail.example.org.", 3600))
      entries.should contain(entry("www", "CNAME", "example.github.io.", 3600))
      entries.should contain(entry("sub", "CNAME", "www.example.net.", 3600))
      entries.should contain(entry("", "NS", "ns1.provider.example.", 3600))
      entries.any? { |e| e.type == "SOA" }.should be_false
      entries.size.should eq(12)
    end

    it "TTL avec unités" do
      Beryl::DnsZone.ttl_seconds("1h30m").should eq(5400)
      Beryl::DnsZone.ttl_seconds("2d").should eq(172_800)
      Beryl::DnsZone.ttl_seconds("IN").should be_nil
    end

    it "refuse, avec le numéro de ligne : type inconnu, nom hors zone, $INCLUDE, guillemet ouvert" do
      expect_raises(Beryl::DnsZone::ParseError, /ligne 2 : type PTR non géré/) do
        Beryl::DnsZone.parse("www IN A 192.0.2.1\nx IN PTR y.\n", "example.net")
      end
      expect_raises(Beryl::DnsZone::ParseError, /ligne 1 : autre\.org n'est pas dans la zone/) do
        Beryl::DnsZone.parse("autre.org. IN A 192.0.2.1\n", "example.net")
      end
      expect_raises(Beryl::DnsZone::ParseError, /\$INCLUDE/) { Beryl::DnsZone.parse("$INCLUDE autre\n", "example.net") }
      expect_raises(Beryl::DnsZone::ParseError, /guillemet/) { Beryl::DnsZone.parse(%(@ IN TXT "ouvert\n), "example.net") }
      expect_raises(Beryl::DnsZone::ParseError, /ligne 1 : .*IPv4/) { Beryl::DnsZone.parse("@ IN A pas-une-ip\n", "example.net") }
    end
  end

  describe ".plan" do
    it "ne touche ni au SOA ni aux NS du sommet ; suppressions complètes en tête" do
      current = [
        entry("", "NS", "dns200.anycast.me."),
        entry("", "A", "192.0.2.1"),
        entry("", "TXT", %("1|www.example.net")),
        entry("www", "A", "192.0.2.1"),
        entry("mail", "MX", "1 redirect.example.org."),
      ]
      wanted = [
        entry("", "NS", "ns1.provider.example."),
        entry("", "A", "192.0.2.1"),
        entry("", "A", "192.0.2.2", 300),
        entry("www", "CNAME", "example.github.io."),
      ]
      changes = Beryl::DnsZone.plan(current, wanted)
      changes.map { |c| {c.name, c.type} }.should eq([{"", "TXT"}, {"mail", "MX"}, {"www", "A"}, {"", "A"}, {"www", "CNAME"}])
      apex = changes.find! { |c| c.name.empty? && c.type == "A" }
      apex.kept.should eq(["192.0.2.1"])
      apex.added.should eq(["192.0.2.2"])
      apex.ttl.should eq(300)
      changes.find! { |c| c.type == "TXT" }.removed.should eq([%("1|www.example.net")])
    end

    it "zone déjà conforme (écriture différente chez le fournisseur) : rien" do
      current = [entry("", "TXT", "v=spf1 -all"), entry("", "MX", "10 MX.example.net.")]
      wanted = [entry("", "TXT", %("v=spf1 -all")), entry("", "MX", "10 mx.example.net.")]
      Beryl::DnsZone.plan(current, wanted).should be_empty
    end
  end

  it ".format : relu par .parse à l'identique (SOA et NS du sommet omis)" do
    entries = Beryl::DnsZone.parse(File.read(ZONE_FILE), "example.net")
    text = Beryl::DnsZone.format(entries, "example.net")
    text.should start_with("$ORIGIN example.net.\n")
    text.should_not contain("ns1.provider.example")
    Beryl::DnsZone.plan(entries, Beryl::DnsZone.parse(text, "example.net")).should be_empty
    Beryl::DnsZone.parse(text, "example.net").size.should eq(11)
  end
end
