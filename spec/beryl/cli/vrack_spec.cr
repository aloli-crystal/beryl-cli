require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/vrack"

describe Beryl::CLI::Vrack do
  describe ".upsert_vrack_field" do
    it "met à jour une clé existante du bloc vrack:" do
      input = "provider: ovh\nvrack:\n  ip: 192.168.42.31\n  proxy_jump: old@bast.net\nfreebsd:\n  hostname: x\n"
      out = Beryl::CLI::Vrack.upsert_vrack_field(input, "proxy_jump", "admin@zsbg.popi.net")
      out.should eq("provider: ovh\nvrack:\n  ip: 192.168.42.31\n  proxy_jump: admin@zsbg.popi.net\nfreebsd:\n  hostname: x\n")
    end

    it "ajoute une clé en fin de bloc vrack: existant" do
      input = "vrack:\n  ip: 192.168.42.31\napply_recipes:\n  - clamav\n"
      out = Beryl::CLI::Vrack.upsert_vrack_field(input, "proxy_jump", "admin@z.net")
      out.should eq("vrack:\n  ip: 192.168.42.31\n  proxy_jump: admin@z.net\napply_recipes:\n  - clamav\n")
    end

    it "crée le bloc vrack: avant apply_recipes: s'il est absent" do
      input = "provider: ovh\napply_recipes:\n  - clamav\n"
      out = Beryl::CLI::Vrack.upsert_vrack_field(input, "bastion", "true")
      out.should eq("provider: ovh\nvrack:\n  bastion: true\napply_recipes:\n  - clamav\n")
    end

    it "crée le bloc vrack: en fin si pas d'apply_recipes:" do
      input = "provider: ovh\n"
      out = Beryl::CLI::Vrack.upsert_vrack_field(input, "bastion", "false")
      out.should eq("provider: ovh\nvrack:\n  bastion: false\n")
    end
  end

  describe ".remove_vrack_field" do
    it "retire une clé du bloc vrack:" do
      input = "vrack:\n  ip: 192.168.42.31\n  proxy_jump: admin@z.net\napply_recipes:\n  - clamav\n"
      out = Beryl::CLI::Vrack.remove_vrack_field(input, "proxy_jump")
      out.should eq("vrack:\n  ip: 192.168.42.31\napply_recipes:\n  - clamav\n")
    end

    it "retire le bloc vrack: entier si la dernière clé part" do
      input = "provider: ovh\nvrack:\n  proxy_jump: admin@z.net\napply_recipes:\n  - clamav\n"
      out = Beryl::CLI::Vrack.remove_vrack_field(input, "proxy_jump")
      out.should eq("provider: ovh\napply_recipes:\n  - clamav\n")
    end

    it "no-op si la clé est absente" do
      input = "vrack:\n  ip: 192.168.42.31\n"
      Beryl::CLI::Vrack.remove_vrack_field(input, "proxy_jump").should eq(input)
    end
  end

  describe ".derive_proxy_jump" do
    it "complète un nom court de bastion avec le domaine" do
      Beryl::CLI::Vrack.derive_proxy_jump("admin", "zsbg", "popi.net").should eq("admin@zsbg.popi.net")
    end

    it "respecte un bastion déjà en FQDN" do
      Beryl::CLI::Vrack.derive_proxy_jump("deploy", "bast.example.net", "popi.net").should eq("deploy@bast.example.net")
    end
  end

  describe ".derive_subnet" do
    it "dérive le /24 d'une IP vRack" do
      Beryl::CLI::Vrack.derive_subnet("192.168.42.31").should eq("192.168.42.0/24")
    end

    it "renvoie l'entrée telle quelle si ce n'est pas une IPv4 à 4 octets" do
      Beryl::CLI::Vrack.derive_subnet("pas-une-ip").should eq("pas-une-ip")
    end
  end
end

# --- par l'adaptateur de l'hébergeur (faux OVH) ---

private VRACK_SN = "ns1.ip-192-0-2.eu"

# Configuration jetable : `srv1` (dédié OVH), `vps1` (VPS OVH, sans vRack
# par l'API).
private def with_vrack_config(&)
  root = File.join(Dir.tempdir, "beryl-vrack-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), "provider: ovh\novh:\n  service_name: #{VRACK_SN}\n")
  File.write(File.join(dom, "vps1.host.yml"), "provider: ovh\nkind: vps\novh:\n  service_name: vps-1.vps.ovh.net\n")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

# OVH factice : interface vRack du serveur (dans `current`, ou dans aucun),
# deux… ou un vRack sur le compte, rattachement en tâche 9, tâche dans
# l'état `task_status`.
private def vrack_transport(current : String? = nil, vracks : Array(String) = ["pn-1"], task_status : String = "done") : FakeOvhTransport
  t = FakeOvhTransport.new
  sn = Regex.escape(VRACK_SN)
  t.stub("GET", /dedicated\/server\/#{sn}\/virtualNetworkInterface$/, status: 200, body: %(["uuid-pub","uuid-priv"]))
  t.stub("GET", /virtualNetworkInterface\/uuid-pub$/, status: 200, body: %({"mode":"public","vrack":null}))
  t.stub("GET", /virtualNetworkInterface\/uuid-priv$/, status: 200, body: %({"mode":"vrack","vrack":#{current.to_json}}))
  t.stub("GET", /\/vrack$/, status: 200, body: vracks.to_json)
  t.stub("POST", /\/vrack\/pn-1\/dedicatedServerInterface$/, status: 200, body: %({"id":9,"function":"addDedicatedServerInterface","status":"init"}))
  t.stub("GET", /\/vrack\/pn-1\/task\/9$/, status: 200, body: %({"id":9,"status":"#{task_status}"}))
  t
end

private def vrack_run(root : String, t : FakeOvhTransport, args : Array(String)) : Int32
  fresh = ->(registered : Beryl::Adapter::Abstract) do
    a = registered.class.new
    if ovh = a.as?(Beryl::Adapter::OvhBase)
      ovh.client = build_fake_ovh_client(t)
    end
    a.as(Beryl::Adapter::Abstract)
  end
  Beryl::CLI::Vrack.run(root, args, fresh, 0.seconds)
end

private def vrack_posts(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("POST")).map(&.url)
end

describe "Beryl::CLI::Vrack par l'adaptateur" do
  it "déjà dans un vRack : état seulement" do
    t = vrack_transport(current: "pn-1")
    with_vrack_config { |root| vrack_run(root, t, ["srv1"]).should eq Beryl::CLI::Vrack::EXIT_OK }
    vrack_posts(t).should be_empty
  end

  it "--attach sans --apply : essai à blanc" do
    t = vrack_transport
    with_vrack_config { |root| vrack_run(root, t, ["srv1", "--attach"]).should eq Beryl::CLI::Vrack::EXIT_OK }
    vrack_posts(t).should be_empty
  end

  it "plusieurs vRacks sans --vrack : refus" do
    t = vrack_transport(vracks: ["pn-1", "pn-2"])
    with_vrack_config { |root| vrack_run(root, t, ["srv1", "--attach", "--apply"]).should eq Beryl::CLI::Vrack::EXIT_USAGE }
    vrack_posts(t).should be_empty
  end

  it "--attach --apply : rattachement de l'interface vRack, suivi jusqu'au bout" do
    t = vrack_transport
    with_vrack_config { |root| vrack_run(root, t, ["srv1", "--attach", "--apply"]).should eq Beryl::CLI::Vrack::EXIT_OK }
    vrack_posts(t).map(&.split("/1.0").last).should eq ["/vrack/pn-1/dedicatedServerInterface"]
    JSON.parse(t.requests.find!(&.method.==("POST")).body.not_nil!)["dedicatedServerInterface"].should eq "uuid-priv"
  end

  it "tâche en échec : EXIT_FAIL" do
    t = vrack_transport(task_status: "error")
    with_vrack_config { |root| vrack_run(root, t, ["srv1", "--attach", "--apply"]).should eq Beryl::CLI::Vrack::EXIT_FAIL }
  end

  it "VPS : son adaptateur ne rattache pas de vRack, refus clair" do
    t = vrack_transport
    with_vrack_config { |root| vrack_run(root, t, ["vps1"]).should eq Beryl::CLI::Vrack::EXIT_USAGE }
    t.requests.select { |r| !r.url.ends_with?("/auth/time") }.should be_empty
  end
end
