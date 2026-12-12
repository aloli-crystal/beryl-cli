require "../spec_helper"
require "../support/adapter_conformance"
require "../support/fake_adapter"

# Adaptateur DNS seul : vérifie qu'une capacité absente se refuse proprement.
class Beryl::Adapter::FakeDns < Beryl::Adapter::Abstract
  include Beryl::Adapter::Dns

  adapter :fakedns, "Fake DNS"
  credential :key, env: "FAKEDNS_KEY", help: "Clé d'API"

  getter rrsets = {} of {String, String} => Array(String)

  def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
    @rrsets.flat_map do |(n, t), values|
      next [] of Beryl::DnsEntry if (name && n != name) || (type && t != type)
      values.map { |v| Beryl::DnsEntry.new(n, t, v) }
    end
  end

  def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
    values.empty? ? @rrsets.delete({name, type}) : (@rrsets[{name, type}] = values)
  end
end

private NO_SLEEP = ->(_span : Time::Span) { nil }

it_behaves_like_an_adapter(FakeCloudHarness)

describe Beryl::Adapter do
  it "enregistre les adaptateurs déclarés par la macro `adapter`" do
    Beryl::Adapter.names.should contain("fakecloud")
    Beryl::Adapter.find("fakedns").should be_a(Beryl::Adapter::FakeDns)
  end

  it "déduit les capacités des modules inclus" do
    Beryl::Adapter::FakeCloud.new.capabilities.should eq([:compute])
    Beryl::Adapter::FakeDns.new.capabilities.should eq([:dns])
  end

  it "relève à la compilation les verbes facultatifs définis par la classe" do
    Beryl::Adapter::FakeCloud.new.defined_verbs.should eq(["reverse_dns!"])
    Beryl::Adapter::FakeDns.new.defined_verbs.should be_empty
  end

  it "sait dire ce qu'il supporte" do
    a = Beryl::Adapter::FakeCloud.new
    a.supports?(:rescue!).should be_true
    a.supports?("reverse_dns!").should be_true
    a.supports?(:os_install!).should be_false
    a.supports?(:replace_rrset!).should be_false
    Beryl::Adapter::FakeDns.new.supports?(:replace_rrset!).should be_true
  end

  describe "identifiants" do
    it "rend la valeur d'un identifiant présent" do
      a = Beryl::Adapter::FakeCloud.new
      a.env = {"FAKECLOUD_TOKEN" => "t0k3n"}
      a.credential(:token).should eq("t0k3n")
      a.help_url.should eq("https://console.fakecloud.example/api")
    end

    it "lève AuthError, avec le nom de la variable, s'il manque" do
      a = Beryl::Adapter::FakeCloud.new
      a.env = {} of String => String
      expect_raises(Beryl::Adapter::AuthError, "FAKECLOUD_TOKEN") { a.credential(:token) }
    end

    it "garde ses identifiants propres à chaque adaptateur" do
      Beryl::Adapter::FakeCloud.new.credentials.map(&.name).should eq(["FAKECLOUD_TOKEN", "FAKECLOUD_REGION"])
      Beryl::Adapter::FakeDns.new.credentials.map(&.name).should eq(["FAKEDNS_KEY"])
    end
  end

  describe Beryl::Adapter::Task do
    it "lève TaskTimeout si la tâche ne se termine pas à temps" do
      fake = FakeCloud::Client.new
      fake.next_state = Beryl::Adapter::TaskState::Running
      a = Beryl::Adapter::FakeCloud.new
      a.client = fake
      task = a.boot_disk!(Beryl::Adapter::ServerRef.new("fakecloud", "1"))
      expect_raises(Beryl::Adapter::TaskTimeout) { task.wait!(timeout: 0.seconds, interval: 0.seconds, sleeper: NO_SLEEP) }
    end
  end
end

describe Beryl::Server do
  it "choisit l'adaptateur nommé par `provider:`" do
    with_adapter_host("fakecloud", "fakecloud:\n  server_id: 7\n") do |host|
      Beryl::Server.for(host).adapter.should be_a(Beryl::Adapter::FakeCloud)
    end
  end

  it "refuse un adaptateur inconnu en listant les connus" do
    with_adapter_host("nulle-part", "") do |host|
      expect_raises(Beryl::Adapter::UnknownAdapter, "fakecloud") { Beryl::Server.for(host) }
    end
  end

  it "passe la clé SSH de la fiche au rescue" do
    harness = FakeCloudHarness.new
    with_adapter_host("fakecloud", harness.ref_block) do |host|
      Beryl::Server.new(host, harness.adapter).rescue!
      harness.fake.calls.should eq(["rescue 4242 key=admin"])
    end
  end

  it "refuse un verbe de calcul sur un adaptateur DNS seul" do
    with_adapter_host("fakedns", "") do |host|
      expect_raises(Beryl::Adapter::Unsupported, "boot_disk!") { Beryl::Server.for(host).boot_disk! }
    end
  end

  it "adapter_as rend l'adaptateur typé, ou Unsupported ailleurs" do
    harness = FakeCloudHarness.new
    with_adapter_host("fakecloud", harness.ref_block) do |host|
      server = Beryl::Server.new(host, harness.adapter)
      server.adapter_as(Beryl::Adapter::FakeCloud).name.should eq("fakecloud")
      expect_raises(Beryl::Adapter::Unsupported) { server.adapter_as(Beryl::Adapter::FakeDns) }
    end
  end
end
