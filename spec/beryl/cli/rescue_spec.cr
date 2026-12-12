require "../../spec_helper"
require "../../support/adapter_conformance"
require "../../support/fake_adapter"
require "../../support/fake_ovh_transport"
require "../../support/command_host"
require "../../../src/beryl/cli/rescue"

# `beryl rescue` passe par `Beryl::Server` : éprouvé ici sur le faux
# hébergeur, puis sur l'adaptateur VPS OVH réel (faux transport), sans
# réseau ni SSH. La clé locale est un fichier factice de la configuration
# jetable.

private VPS_SN = "vps-0000.vps.ovh.ca"

# Fiche d'un serveur avec sa clé locale (fichier privé factice et `.pub`).
private def fiche(root_dir : String, body : String) : String
  key = File.join(root_dir, "id_srv1")
  "#{body}identity_file: #{key}\nrescue_ssh_host: 192.0.2.10\n"
end

private def write_key(root : String) : String
  key = File.join(root, "id_srv1")
  File.write(key, "factice")
  File.write("#{key}.pub", "ssh-ed25519 AAAA srv1@initech.example\n")
  "#{key}.pub"
end

# Ce que la commande a fait, côté SSH.
private class SshLog
  getter drops = 0
  getter promoted = [] of {String, String?}
  getter pushed = [] of {String, String}
  # Réponses successives de « root entre par clé ? » (puis faux).
  property root_answers = [] of Bool
  property promote_ok = true
  property push_ok = true
  property ssh_ok = true

  def root_check : Beryl::CLI::Rescue::RootCheck
    ->(_h : Beryl::Config::ResolvedHost) { @root_answers.shift? || false }
  end

  def ssh_drop : Beryl::CLI::Rescue::SshDrop
    ->(_h : String, _p : Int32, _t : Time::Span) { @drops += 1; true }
  end

  def pusher : Beryl::CLI::RescueKey::Pusher
    ->(_h : Beryl::Config::ResolvedHost, pub : String, password : String) { @pushed << {pub, password}; @push_ok }
  end

  def promoter : Beryl::CLI::RescueKey::Promoter
    ->(_h : Beryl::Config::ResolvedHost, user : String, password : String?, _t : Time::Span) { @promoted << {user, password}; @promote_ok }
  end
end

private def rescue_cmd(root : String, adapter : Beryl::Adapter::Abstract, args : Array(String), ssh : SshLog) : Int32
  Beryl::CLI::Rescue.run(
    root, args,
    server_factory: ->(host : Beryl::Config::ResolvedHost, _p : String?) { Beryl::Server.new(host, adapter) },
    sleeper: ->(_span : Time::Span) { nil },
    wait_for_ssh: ->(_h : String, _p : Int32, _u : String, _t : Time::Span, _i : Time::Span) { ssh.ssh_ok },
    dns_resolver: ->(_h : String) { true },
    ssh_drop: ssh.ssh_drop,
    root_check: ssh.root_check,
    key_pusher: ssh.pusher,
    promoter: ssh.promoter,
  )
end

# Configuration jetable dont la fiche de `srv1` est `body`, et sa clé.
private def with_rescue_host(body : String, &)
  dir = File.join(Dir.tempdir, "beryl-rescue-key-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  begin
    pub = write_key(dir)
    with_command_config(fiche(dir, body)) { |root| yield root, pub }
  ensure
    FileUtils.rm_rf(dir)
  end
end

private FAKE_FICHE = "provider: fakecloud\nfakecloud:\n  server_id: 4242\n  ssh_key_name: admin\n"

describe Beryl::CLI::Rescue do
  it "essai à blanc par défaut : aucun appel à l'hébergeur ni connexion" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      ssh = SshLog.new
      rescue_cmd(root, h.adapter, ["initech/srv1"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should be_empty
      {ssh.drops, ssh.pushed.size, ssh.promoted.size}.should eq({0, 0, 0})
    end
  end

  it "--apply : rescue avec la clé de la fiche ; root entre par clé, rien d'autre" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      ssh = SshLog.new
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should eq(["rescue 4242 key=admin"])
      {ssh.drops, ssh.pushed.size, ssh.promoted.size}.should eq({0, 0, 0})
    end
  end

  it "rescue déjà en place (root répond en Linux) : aucun redémarrage" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      ssh = SshLog.new
      ssh.root_answers = [true]
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should be_empty
    end
  end

  it "redémarrage déjà en cours : l'attend, puis redemande" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fake.busy_next = true
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should eq(["rescue 4242 key=admin"])
    end
  end

  it "--server-id : désigne le serveur à la place de la fiche" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      rescue_cmd(root, h.adapter, ["initech/srv1", "--server-id=99", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should eq(["rescue 99 key=admin"])
    end
  end

  it "--no-wait : demande le rescue sans attendre ni toucher à root" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fake.rescue_access = Beryl::Adapter::RescueAccess.new("rescue")
      ssh = SshLog.new
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply", "--no-wait"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      h.fake.calls.should eq(["rescue 4242 key=admin"])
      ssh.promoted.should be_empty
    end
  end

  it "autre utilisateur sur le rescue : guette la chute de sshd, puis promeut root par sudo" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fake.rescue_access = Beryl::Adapter::RescueAccess.new("sd-4242", "pw")
      h.fake.confirms_reboot = false
      ssh = SshLog.new
      ssh.root_answers = [false, false, true]
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      ssh.drops.should eq(1)
      ssh.promoted.should eq([{"sd-4242", "pw"}])
      ssh.pushed.should be_empty
    end
  end

  it "promotion échouée : code d'échec de tâche" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fake.rescue_access = Beryl::Adapter::RescueAccess.new("rescue")
      ssh = SshLog.new
      ssh.promote_ok = false
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_TASK_FAILED)
    end
  end

  it "root avec mot de passe : pose la clé publique locale par mot de passe" do
    with_rescue_host(FAKE_FICHE) do |root, pub|
      h = FakeCloudHarness.new
      h.fake.rescue_access = Beryl::Adapter::RescueAccess.new("root", "s3cr3t")
      ssh = SshLog.new
      ssh.root_answers = [false, false, true]
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      ssh.pushed.should eq([{pub, "s3cr3t"}])
    end
  end

  it "clé posée mais root n'entre toujours pas : code d'échec de tâche" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fake.rescue_access = Beryl::Adapter::RescueAccess.new("root", "s3cr3t")
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_TASK_FAILED)
    end
  end

  it "tâche en échec chez l'hébergeur : code dédié" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.next_task_state(Beryl::Adapter::TaskState::Failed)
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_TASK_FAILED)
    end
  end

  it "erreur d'API : code dédié" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      h = FakeCloudHarness.new
      h.fail_next_call
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_API_ERROR)
    end
  end

  it "SSH ne revient pas : échec SSH" do
    with_rescue_host(FAKE_FICHE) do |root, _pub|
      ssh = SshLog.new
      ssh.ssh_ok = false
      rescue_cmd(root, FakeCloudHarness.new.adapter, ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_SSH_FAILED)
    end
  end

  it "clé du rescue absente de la fiche : configuration manquante, essai à blanc compris" do
    with_rescue_host("provider: fakecloud\nfakecloud:\n  server_id: 4242\n") do |root, _pub|
      h = FakeCloudHarness.new
      rescue_cmd(root, h.adapter, ["initech/srv1"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_MISSING_CONFIG)
      h.fake.calls.should be_empty
    end
  end

  it "clé locale introuvable : configuration manquante, avant tout redémarrage" do
    with_command_config("#{FAKE_FICHE}identity_file: /nulle/part/id\n") do |root|
      h = FakeCloudHarness.new
      rescue_cmd(root, h.adapter, ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_MISSING_CONFIG)
      h.fake.calls.should be_empty
    end
  end
end

# --- VPS OVH : l'adaptateur réel, sur un faux transport ---

# VPS dont l'état suit le mode de démarrage, et courriels d'OVH.
private class VpsRescueTransport < FakeOvhTransport
  getter netboot = "local"
  getter reboots = 0
  # Identifiants des courriels reçus ; le courriel 5 est celui du rescue.
  property mails = [] of Int64
  property mails_status = 200

  def initialize
    super
    stub("GET", /\/vps\/#{Regex.escape(VPS_SN)}\/tasks/, status: 200, body: "[]")
    stub("GET", /\/email\/history\/5$/, status: 200, body: {
      "body"    => "https://www.ovh.com/secret?id=abcdef0123456789",
      "date"    => "2026-12-10T07:00:00+01:00",
      "subject" => "[#{VPS_SN}] Redémarrage en mode rescue [xx1-ovh]",
    }.to_json)
    stub("POST", /\/secret\/retrieve$/, status: 200, body: %({"secret":"s3cr3t"}))
  end

  def put_in_rescue : Nil
    @netboot = "rescue"
  end

  def request(method, url, headers, body) : {Int32, String}
    path = URI.parse(url).path
    base = "/vps/#{VPS_SN}"
    if path.ends_with?("/email/history") && method == "GET"
      requests << Request.new(method: method, url: url, headers: headers, body: body)
      return {@mails_status, @mails_status == 200 ? @mails.to_json : "{}"}
    end
    if path.ends_with?(base) && method == "PUT"
      requests << Request.new(method: method, url: url, headers: headers, body: body)
      @netboot = JSON.parse(body)["netbootMode"].as_s
      return {200, ""}
    end
    if path.ends_with?(base) && method == "GET"
      requests << Request.new(method: method, url: url, headers: headers, body: body)
      return {200, %({"state":"#{@netboot == "rescue" ? "rescued" : "running"}","netbootMode":"#{@netboot}"})}
    end
    if path.ends_with?("#{base}/reboot") && method == "POST"
      requests << Request.new(method: method, url: url, headers: headers, body: body)
      @reboots += 1
      # Le courriel du rescue arrive après la demande.
      @mails << 5_i64
      return {200, %({"id":42})}
    end
    super
  end
end

private def vps_adapter(transport : VpsRescueTransport) : Beryl::Adapter::OvhVps
  a = Beryl::Adapter::OvhVps.new
  a.client = build_fake_ovh_client(transport)
  a.sleeper = ->(_span : Time::Span) { nil }
  a
end

private VPS_FICHE = "provider: ovh\nkind: vps\novh:\n  service_name: #{VPS_SN}\n"

describe "Beryl::CLI::Rescue — VPS OVH" do
  it "redémarre en rescue, lit le mot de passe du courriel d'OVH et pose la clé" do
    with_rescue_host(VPS_FICHE) do |root, pub|
      t = VpsRescueTransport.new
      t.mails = [1_i64] # courriel antérieur, écarté
      ssh = SshLog.new
      ssh.root_answers = [false, false, true]
      rescue_cmd(root, vps_adapter(t), ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      {t.netboot, t.reboots}.should eq({"rescue", 1})
      ssh.pushed.should eq([{pub, "s3cr3t"}])
    end
  end

  it "déjà en rescue : ni redémarrage, ni courriel attendu ; le dernier reçu vaut" do
    with_rescue_host(VPS_FICHE) do |root, _pub|
      t = VpsRescueTransport.new
      t.put_in_rescue
      t.mails = [5_i64]
      ssh = SshLog.new
      ssh.root_answers = [false, false, true]
      rescue_cmd(root, vps_adapter(t), ["initech/srv1", "--apply"], ssh).should eq(Beryl::CLI::Rescue::EXIT_OK)
      t.reboots.should eq(0)
      ssh.pushed.map(&.[1]).should eq(["s3cr3t"])
    end
  end

  it "courriels illisibles par la clé d'API : échoue avant tout redémarrage" do
    with_rescue_host(VPS_FICHE) do |root, _pub|
      t = VpsRescueTransport.new
      t.mails_status = 403
      rescue_cmd(root, vps_adapter(t), ["initech/srv1", "--apply"], SshLog.new).should eq(Beryl::CLI::Rescue::EXIT_TASK_FAILED)
      {t.netboot, t.reboots}.should eq({"local", 0})
    end
  end

  it "courriel jamais arrivé : échoue au bout du délai, sans poser de clé" do
    with_rescue_host(VPS_FICHE) do |root, _pub|
      t = VpsRescueTransport.new
      t.put_in_rescue
      ssh = SshLog.new
      rescue_cmd(root, vps_adapter(t), ["initech/srv1", "--apply", "--timeout=0"], ssh).should eq(Beryl::CLI::Rescue::EXIT_TASK_FAILED)
      ssh.pushed.should be_empty
    end
  end
end

describe Beryl::CLI::RescueKey do
  it "essaie la convention beryl `x.key` → `x.pub` avant `x.key.pub`" do
    Beryl::CLI::RescueKey.public_key_candidates("/k/pne.example.key")
      .should eq(["/k/pne.example.pub", "/k/pne.example.key.pub"])
  end

  it "suffixe `.pub` pour une clé OpenSSH" do
    Beryl::CLI::RescueKey.public_key_candidates("/k/id_ed25519").should eq(["/k/id_ed25519.pub"])
  end

  it "répond le mot de passe tel quel, sans l'écrire dans le script, puis l'efface" do
    password = %q(a$b"c'd\e %s)
    script = Beryl::CLI::RescueKey.with_askpass(password) do |env|
      path = env["SSH_ASKPASS"]
      output = IO::Memory.new
      Process.run(path, env: env, output: output)
      output.to_s.should eq("#{password}\n")
      File.read(path).should_not contain(password)
      path
    end
    File.exists?(script).should be_false
  end

  it "promeut root avec les clés de l'utilisateur du rescue" do
    script = Beryl::CLI::RescueKey.promote_script("sd-4242")
    script.should contain("cp /home/sd-4242/.ssh/authorized_keys /root/.ssh/authorized_keys")
    script.should contain("PermitRootLogin yes")
  end

  it "refuse un nom d'utilisateur qui sortirait du script" do
    with_command_config(FAKE_FICHE) do |root|
      host = Beryl::Config::Root.load(root).resolve("srv1")
      Beryl::CLI::RescueKey.promote(host, "x; rm -rf /", nil, 1.second).should be_false
    end
  end

  it "masque le mot de passe du moyen d'entrer" do
    Beryl::Adapter::RescueAccess.new("root", "s3cr3t").inspect.should_not contain("s3cr3t")
  end
end
