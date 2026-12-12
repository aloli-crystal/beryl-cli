require "../../spec_helper"
require "../../support/adapter_conformance"
require "../../support/fake_adapter"
require "../../support/command_host"
require "../../../src/beryl/cli/boot_hd"

# `beryl boot-hd` passe par `Beryl::Server` : éprouvé ici sur le faux
# hébergeur, sans réseau ni SSH.

private FICHE_BOOT_HD = "provider: fakecloud\nfakecloud:\n  server_id: 4242\n"

private def boot_hd(root : String, h : FakeCloudHarness, args : Array(String), ssh_ok : Bool = true) : Int32
  Beryl::CLI::BootHd.run(
    root, args,
    server_factory: ->(host : Beryl::Config::ResolvedHost, _provider : String?) { Beryl::Server.new(host, h.adapter) },
    sleeper: ->(_span : Time::Span) { nil },
    wait_for_ssh: ->(_h : String, _p : Int32, _u : String, _t : Time::Span, _i : Time::Span) { ssh_ok },
  )
end

describe Beryl::CLI::BootHd do
  it "essai à blanc par défaut : aucun appel à l'hébergeur" do
    with_command_config(FICHE_BOOT_HD) do |root|
      h = FakeCloudHarness.new
      boot_hd(root, h, ["initech/srv1"]).should eq(Beryl::CLI::BootHd::EXIT_OK)
      h.fake.calls.should be_empty
    end
  end

  it "--apply : démarrage sur le disque, attente de la tâche puis de SSH" do
    with_command_config(FICHE_BOOT_HD) do |root|
      h = FakeCloudHarness.new
      boot_hd(root, h, ["initech/srv1", "--apply"]).should eq(Beryl::CLI::BootHd::EXIT_OK)
      h.fake.calls.should eq(["boot_disk 4242"])
    end
  end

  it "redémarrage déjà en cours : l'attend, puis redemande" do
    with_command_config(FICHE_BOOT_HD) do |root|
      h = FakeCloudHarness.new
      h.fake.busy_next = true
      boot_hd(root, h, ["initech/srv1", "--apply"]).should eq(Beryl::CLI::BootHd::EXIT_OK)
      h.fake.calls.should eq(["boot_disk 4242"])
    end
  end

  it "tâche en échec chez l'hébergeur : code dédié" do
    with_command_config(FICHE_BOOT_HD) do |root|
      h = FakeCloudHarness.new
      h.next_task_state(Beryl::Adapter::TaskState::Failed)
      boot_hd(root, h, ["initech/srv1", "--apply"]).should eq(Beryl::CLI::BootHd::EXIT_TASK_FAILED)
    end
  end

  it "erreur d'API : code dédié" do
    with_command_config(FICHE_BOOT_HD) do |root|
      h = FakeCloudHarness.new
      h.fail_next_call
      boot_hd(root, h, ["initech/srv1", "--apply"]).should eq(Beryl::CLI::BootHd::EXIT_API_ERROR)
    end
  end

  it "fiche sans référence chez l'hébergeur : configuration manquante" do
    with_command_config("provider: fakecloud\n") do |root|
      boot_hd(root, FakeCloudHarness.new, ["initech/srv1", "--apply"]).should eq(Beryl::CLI::BootHd::EXIT_MISSING_CONFIG)
    end
  end

  it "SSH ne revient pas : échec SSH" do
    with_command_config(FICHE_BOOT_HD) do |root|
      boot_hd(root, FakeCloudHarness.new, ["initech/srv1", "--apply"], ssh_ok: false).should eq(Beryl::CLI::BootHd::EXIT_SSH_FAILED)
    end
  end
end

describe Beryl::CLI::AdapterExit do
  it "garde les codes de sortie des commandes d'hébergeur" do
    ref = Beryl::Adapter::ServerRef.new("fakecloud", "4242")
    task = Beryl::Adapter::Task.new(Beryl::Adapter::FakeCloud.new, "t1", ref)
    {
      Beryl::Adapter::AuthError.new("fakecloud", "FAKECLOUD_TOKEN")   => 4,
      Beryl::Adapter::Unsupported.new("fakecloud", "rescue!")         => 5,
      Beryl::Adapter::MissingRef.new("fakecloud", "server_id", "srv") => 6,
      Beryl::Adapter::ApiError.new("fakecloud", "boom")               => 7,
      Beryl::Adapter::TaskFailed.new(task)                            => 9,
    }.each { |ex, code| Beryl::CLI::AdapterExit.code(ex).should eq(code) }
  end
end
