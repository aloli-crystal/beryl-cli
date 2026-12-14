# Spec de conformité des adaptateurs d'hébergeurs
# (adoc/provider-adapters-architecture.adoc, « Spec de conformité »).
#
# Chaque adaptateur fournit un banc (`AdapterHarness`) qui pilote son faux
# client d'API, puis appelle :
#
#     it_behaves_like_an_adapter(MonBanc)
#
# Un adaptateur tiers lance la même macro dans son propre shard.

require "file_utils"

abstract class AdapterHarness
  # Adaptateur neuf, branché sur un faux client.
  abstract def adapter : Beryl::Adapter::Abstract

  # Bloc `<adaptateur>:` d'une fiche complète (référence et clé SSH).
  abstract def ref_block : String

  # Valeur de référence attendue pour `ref_block`.
  abstract def expected_ref : String

  # La prochaine tâche interrogée sera dans cet état.
  abstract def next_task_state(state : Beryl::Adapter::TaskState) : Nil

  # Les appels à l'API suivants lèveront l'erreur propre à l'hébergeur.
  abstract def fail_next_call : Nil

  # Identifiants complets, pour `available?` : une valeur par variable.
  def full_env : Hash(String, String)
    adapter.credentials.to_h { |spec| {spec.name, "x"} }
  end

  # Faux si l'hébergeur n'a pas d'état d'échec à rapporter (Dedibox).
  def task_can_fail? : Bool
    true
  end

  # --- DNS (adaptateurs qui incluent `Dns`) ---

  # Zone servie par le faux client.
  def dns_zone : String
    "example.net"
  end

  # Prépare la zone : au sommet, le rrset A vaut 192.0.2.1 et 192.0.2.9 ;
  # `www` a aussi un A (le filtre par nom doit l'écarter).
  def stub_dns_zone : Nil
  end
end

# Construit une fiche jetable `provider: <nom>` et rend l'hôte résolu.
def with_adapter_host(adapter_name : String, block : String, &)
  root = File.join(Dir.tempdir, "beryl-adapter-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), "provider: #{adapter_name}\n#{block}")
  begin
    yield Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
  ensure
    FileUtils.rm_rf(root)
  end
end

# Appel de chaque verbe facultatif de `Beryl::Server`, pour vérifier qu'un
# verbe absent lève `Unsupported`.
OPTIONAL_SERVER_CALLS = {
  "billing"                 => ->(s : Beryl::Server) { s.billing; nil },
  "cancel_termination!"     => ->(s : Beryl::Server) { s.cancel_termination!; nil },
  "check_rescue_key!"       => ->(s : Beryl::Server) { s.check_rescue_key!("ssh-ed25519 AAAA srv1@initech.example"); nil },
  "edge_firewall"           => ->(s : Beryl::Server) { s.edge_firewall("192.0.2.1"); nil },
  "edge_firewall!"          => ->(s : Beryl::Server) { s.edge_firewall!("192.0.2.1", true); nil },
  "os_images"               => ->(s : Beryl::Server) { s.os_images; nil },
  "os_install!"             => ->(s : Beryl::Server) { s.os_install!(Beryl::Adapter::OsInstall.new("debian13_64", "srv1.initech.example", "ssh-ed25519 AAAA admin")); nil },
  "os_install_plan"         => ->(s : Beryl::Server) { s.os_install_plan(Beryl::Adapter::OsInstall.new("debian13_64", "srv1.initech.example", "ssh-ed25519 AAAA admin")); nil },
  "os_install_progress"     => ->(s : Beryl::Server) { s.os_install_progress; nil },
  "pending_task"            => ->(s : Beryl::Server) { s.pending_task; nil },
  "private_network"         => ->(s : Beryl::Server) { s.private_network; nil },
  "private_network_attach!" => ->(s : Beryl::Server) { s.private_network_attach!("net-1"); nil },
  "private_networks"        => ->(s : Beryl::Server) { s.private_networks; nil },
  "provider_monitoring"     => ->(s : Beryl::Server) { s.provider_monitoring; nil },
  "provider_monitoring!"    => ->(s : Beryl::Server) { s.provider_monitoring!(false); nil },
  "reverse_dns!"            => ->(s : Beryl::Server) { s.reverse_dns!("192.0.2.1", "srv1.initech.example"); nil },
  "terminate!"              => ->(s : Beryl::Server) { s.terminate!; nil },
}

ADAPTER_SPEC_NO_WAIT = ->(_span : Time::Span) { nil }

macro it_behaves_like_an_adapter(harness_class)
  describe "contrat d'adaptateur ({{ harness_class.id }})" do
    it "a un nom, un nom affiché et au moins une capacité" do
      a = {{ harness_class }}.new.adapter
      a.name.should_not be_empty
      a.display_name.should_not be_empty
      a.capabilities.should_not be_empty
    end

    it "déclare ses identifiants et n'est disponible qu'avec eux" do
      h = {{ harness_class }}.new
      a = h.adapter
      a.credentials.should_not be_empty
      a.env = {} of String => String
      a.available?.should be_false
      a.env = h.full_env
      a.available?.should be_true
    end

    it "liste identifiants et aide sans construire de client (beryl init)" do
      bare = {{ harness_class }}.new.adapter.class.new
      bare.credentials.should_not be_empty
      bare.help_url
      bare.help_details
    end

    it "ne relève que des verbes facultatifs connus" do
      a = {{ harness_class }}.new.adapter
      (a.defined_verbs - Beryl::Adapter::OPTIONAL_VERBS).should be_empty
    end

    it "lit la référence du serveur dans la fiche" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        Beryl::Server.new(host, a).ref.value.should eq(h.expected_ref)
      end
    end

    it "est l'adaptateur choisi pour sa fiche (`provider:` et `kind:`)" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless Beryl::Adapter.find(a.name)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        Beryl::Server.for(host).adapter.class.should eq(a.class)
      end
    end

    it "refuse une fiche sans référence (MissingRef)" do
      a = {{ harness_class }}.new.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, "") do |host|
        expect_raises(Beryl::Adapter::MissingRef, a.ref_field) { Beryl::Server.new(host, a).ref }
      end
    end

    it "rescue!, boot_disk! et reboot! rendent une tâche qui aboutit" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        server = Beryl::Server.new(host, a)
        [-> { server.rescue! }, -> { server.boot_disk! }, -> { server.reboot!(hard: true) }].each do |action|
          h.next_task_state(Beryl::Adapter::TaskState::Done)
          action.call.wait!(timeout: 1.second, interval: 0.seconds, sleeper: ADAPTER_SPEC_NO_WAIT).state.done?.should be_true
        end
      end
    end

    it "une tâche en échec lève TaskFailed" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute) && h.task_can_fail?
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        task = Beryl::Server.new(host, a).boot_disk!
        h.next_task_state(Beryl::Adapter::TaskState::Failed)
        expect_raises(Beryl::Adapter::TaskFailed) { task.wait!(timeout: 1.second, interval: 0.seconds, sleeper: ADAPTER_SPEC_NO_WAIT) }
      end
    end

    it "inventory ne rend que des champs fournis (aucune valeur inventée)" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        inv = Beryl::Server.new(host, a).inventory
        [inv.ipv4, inv.ipv6, inv.datacenter].compact.each(&.should_not(be_empty))
      end
    end

    it "traduit une erreur d'API d'une action en Adapter::ApiError" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        h.fail_next_call
        err = expect_raises(Beryl::Adapter::ApiError) { Beryl::Server.new(host, a).boot_disk! }
        err.cause.should_not be_nil
      end
    end

    it "DNS : lit un rrset, filtré par nom et type" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Dns)
      h.stub_dns_zone
      entries = Beryl::Zone.new(h.dns_zone, a).records("", "A")
      entries.map { |e| {e.name, e.type} }.uniq.should eq([{"", "A"}])
      entries.map(&.value).sort.should eq(["192.0.2.1", "192.0.2.9"])
    end

    it "DNS : remplace un rrset puis rafraîchit la zone" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Dns)
      h.stub_dns_zone
      zone = Beryl::Zone.new(h.dns_zone, a)
      zone.replace_rrset!("", "A", ["192.0.2.1", "192.0.2.2"], 600)
      zone.replace_rrset!("old", "TXT", [] of String)
      zone.refresh!
    end

    it "DNS : traduit une erreur d'API en Adapter::ApiError" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Dns)
      h.fail_next_call
      expect_raises(Beryl::Adapter::ApiError) { Beryl::Zone.new(h.dns_zone, a).records }
    end

    it "sans capacité DNS, une zone lève Unsupported avant tout appel" do
      h = {{ harness_class }}.new
      a = h.adapter
      next if a.is_a?(Beryl::Adapter::Dns)
      h.fail_next_call
      expect_raises(Beryl::Adapter::Unsupported, "records") { Beryl::Zone.new(h.dns_zone, a).records }
    end

    it "lève Unsupported pour chaque verbe facultatif absent, avant tout appel" do
      h = {{ harness_class }}.new
      a = h.adapter
      next unless a.is_a?(Beryl::Adapter::Compute)
      with_adapter_host(a.provider_name, h.ref_block) do |host|
        server = Beryl::Server.new(host, a)
        OPTIONAL_SERVER_CALLS.each do |verb, call|
          next if a.supports?(verb)
          h.fail_next_call
          expect_raises(Beryl::Adapter::Unsupported, verb) { call.call(server) }
        end
      end
    end
  end
end
