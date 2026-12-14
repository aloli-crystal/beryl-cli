require "../../spec_helper"
require "../../support/adapter_conformance"
require "../../../src/beryl/adapters"

private HETZNER_ID = 2345678
private HETZNER_FP = "aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"

# Faux Robot : retient l'ordre de rescue et les appels reçus.
class FakeHetznerTransport < HetznerApi::HttpTransport
  record Request, method : String, url : String, body : String

  getter requests = [] of Request
  property failing = false
  # Faux : le serveur a démarré sur l'ordre de rescue, Hetzner l'a effacé.
  property consumed = false
  property rescue_active = false
  property reset_types = %w[sw hw man]
  property ipv6_net : String? = "2001:db8:1:2::"

  def request(method, url, headers, body) : {Int32, String}
    @requests << Request.new(method, url, body)
    return {500, %({"error":{"status":500,"code":"INTERNAL_ERROR","message":"boom"}})} if @failing
    path = URI.parse(url).path
    case {method, path}
    when {"GET", "/server"}
      {200, %([{"server":#{server_json}}])}
    when {"GET", "/server/#{HETZNER_ID}"}
      {200, %({"server":#{server_json}})}
    when {"POST", "/server/#{HETZNER_ID}"}
      {200, %({"server":#{server_json}})}
    when {"GET", "/boot/#{HETZNER_ID}/rescue"}
      {200, rescue_json(@rescue_active && !@consumed)}
    when {"POST", "/boot/#{HETZNER_ID}/rescue"}
      @rescue_active = true
      pw = body.includes?("authorized_key") ? "null" : %("Tz3k9mPq")
      {200, rescue_json(true, pw)}
    when {"DELETE", "/boot/#{HETZNER_ID}/rescue"}
      @rescue_active = false
      {200, rescue_json(false)}
    when {"GET", "/reset/#{HETZNER_ID}"}
      {200, %({"reset":{"server_number":#{HETZNER_ID},"type":#{@reset_types.to_json}}})}
    when {"POST", "/reset/#{HETZNER_ID}"}
      {200, %({"reset":{"server_number":#{HETZNER_ID},"type":"hw"}})}
    when {"GET", "/key"}
      {200, %([{"key":{"name":"admin","fingerprint":"#{HETZNER_FP}","type":"ED25519","size":256,"data":"ssh-ed25519 AAAA admin@initech.example"}}])}
    else
      if method == "POST" && path.starts_with?("/rdns/")
        ip = path.lchop("/rdns/")
        {201, %({"rdns":{"ip":"#{ip}","ptr":"#{URI::Params.parse(body)["ptr"]}"}})}
      else
        raise "Faux Robot : #{method} #{path} non prévu"
      end
    end
  end

  def posted?(path : String) : Bool
    @requests.any? { |r| r.method == "POST" && r.url.ends_with?(path) }
  end

  private def server_json : String
    v6 = @ipv6_net.try { |n| %("#{n}") } || "null"
    %({"server_number":#{HETZNER_ID},"server_ip":"192.0.2.30","server_ipv6_net":#{v6},) \
    %("server_name":"srv1","product":"AX41-NVMe","dc":"FSN1-DC14","status":"ready"})
  end

  private def rescue_json(active : Bool, password : String = "null") : String
    %({"rescue":{"server_number":#{HETZNER_ID},"os":"linux","active":#{active},"password":#{password}}})
  end
end

class HetznerHarness < AdapterHarness
  getter transport = FakeHetznerTransport.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::Hetzner.new
    a.client = HetznerApi::Client.new(username: "#ws+test", password: "test", transport: @transport)
    a
  end

  def ref_block : String
    "hetzner:\n  server_number: #{HETZNER_ID}\n  ssh_key_name: \"#{HETZNER_FP}\"\n"
  end

  def expected_ref : String
    HETZNER_ID.to_s
  end

  # Fini quand l'ordre de rescue n'attend plus : le serveur a démarré
  # dessus. Un retour au disque l'a déjà retiré.
  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    @transport.consumed = state.done?
  end

  def fail_next_call : Nil
    @transport.failing = true
  end

  # Robot n'a pas d'état d'échec : un refus arrive à l'appel même.
  def task_can_fail? : Bool
    false
  end
end

it_behaves_like_an_adapter(HetznerHarness)

describe Beryl::Adapter::Hetzner do
  it "est choisi par `provider: hetzner`, sans rien changer à la CLI" do
    Beryl::Adapter.for_provider("hetzner").should be_a(Beryl::Adapter::Hetzner)
    Beryl::Adapter.provider_names.should contain("hetzner")
    Beryl::Adapter.provider_capabilities("hetzner").should eq([:compute])
  end

  it "identifiants : l'utilisateur, puis son mot de passe (secret)" do
    specs = Beryl::Adapter::Hetzner.new.credentials
    specs.map(&.name).should eq(%w[HETZNER_ROBOT_USER HETZNER_ROBOT_PASSWORD])
    specs.map(&.secret).should eq([false, true])
  end

  it "rescue : ordre Linux avec l'empreinte de la clé de la fiche, puis bouton reset" do
    h = HetznerHarness.new
    with_adapter_host("hetzner", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      task = server.rescue!
      order = h.transport.requests.find! { |r| r.method == "POST" && r.url.ends_with?("/boot/#{HETZNER_ID}/rescue") }
      URI::Params.parse(order.body).fetch_all("authorized_key[]").should eq([HETZNER_FP])
      h.transport.posted?("/reset/#{HETZNER_ID}").should be_true
      server.rescue_access(task).should eq(Beryl::Adapter::RescueAccess.new)
      server.confirms_reboot?.should be_true
    end
  end

  it "rescue : la tâche court tant que l'ordre attend, finit quand le serveur l'a pris" do
    h = HetznerHarness.new
    with_adapter_host("hetzner", h.ref_block) do |host|
      task = Beryl::Server.new(host, h.adapter).rescue!
      task.state.running?.should be_true
      h.transport.consumed = true
      task.state.done?.should be_true
    end
  end

  it "rescue sans clé : root par le mot de passe que rend Hetzner" do
    a = HetznerHarness.new.adapter.as(Beryl::Adapter::Hetzner)
    task = a.rescue!(Beryl::Adapter::ServerRef.new("hetzner", HETZNER_ID.to_s), Beryl::Adapter::SshKeyRef.new(""))
    a.rescue_access(task).should eq(Beryl::Adapter::RescueAccess.new("root", "Tz3k9mPq"))
  end

  it "rescue : un ordre déjà en attente est remplacé (la clé est la bonne)" do
    h = HetznerHarness.new
    h.transport.rescue_active = true
    with_adapter_host("hetzner", h.ref_block) { |host| Beryl::Server.new(host, h.adapter).rescue! }
    h.transport.requests.map(&.method).should contain("DELETE")
  end

  it "boot_disk! : retire l'ordre de rescue en attente, redémarre, et la tâche est finie" do
    h = HetznerHarness.new
    h.transport.rescue_active = true
    with_adapter_host("hetzner", h.ref_block) do |host|
      task = Beryl::Server.new(host, h.adapter).boot_disk!
      h.transport.rescue_active.should be_false
      h.transport.posted?("/reset/#{HETZNER_ID}").should be_true
      task.state.done?.should be_true
    end
  end

  it "reboot! sans --hard : refusé si le serveur n'accepte pas Ctrl+Alt+Suppr" do
    h = HetznerHarness.new
    h.transport.reset_types = %w[power hw man]
    with_adapter_host("hetzner", h.ref_block) do |host|
      expect_raises(Beryl::Adapter::Refused, "--hard") { Beryl::Server.new(host, h.adapter).reboot!(hard: false) }
    end
    h.transport.posted?("/reset/#{HETZNER_ID}").should be_false
  end

  it "inventory : gamme, centre, nom, IPv4 et bloc IPv6 en /64 ; disques et prix à nil" do
    h = HetznerHarness.new
    with_adapter_host("hetzner", h.ref_block) do |host|
      inv = Beryl::Server.new(host, h.adapter).inventory
      inv.commercial_range.should eq("AX41-NVMe")
      inv.datacenter.should eq("FSN1-DC14")
      inv.display_name.should eq("srv1")
      inv.ipv4.should eq("192.0.2.30")
      inv.ipv6.should be_nil
      inv.ipv6_block.should eq("2001:db8:1:2::/64")
      inv.ipv6_gateway.should eq("fe80::1")
      inv.disks.should be_nil
      inv.price.should be_nil
    end
  end

  it "inventory sans IPv6 : ni bloc ni passerelle" do
    h = HetznerHarness.new
    h.transport.ipv6_net = nil
    with_adapter_host("hetzner", h.ref_block) do |host|
      inv = Beryl::Server.new(host, h.adapter).inventory
      inv.ipv6_block.should be_nil
      inv.ipv6_gateway.should be_nil
    end
  end

  it "clés du panel : l'empreinte sert d'identifiant" do
    keys = HetznerHarness.new.adapter.as(Beryl::Adapter::Hetzner).ssh_keys
    keys.map { |k| {k.id, k.name} }.should eq([{HETZNER_FP, "admin"}])
  end

  it "serveurs, recherche par IP et raccourci `<société>/<numéro>`" do
    a = HetznerHarness.new.adapter.as(Beryl::Adapter::Hetzner)
    a.servers.map(&.value).should eq([HETZNER_ID.to_s])
    a.find_by_ip("192.0.2.30").try(&.value).should eq(HETZNER_ID.to_s)
    a.find_by_ip("192.0.2.99").should be_nil
    a.ref_from_id("2345678").try(&.value).should eq("2345678")
    a.ref_from_id("srv1").should be_nil
  end

  it "reverse posé par adresse, sans point final ; renommage dans le panel" do
    h = HetznerHarness.new
    with_adapter_host("hetzner", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.reverse_dns!("192.0.2.30", "srv1.initech.example.")
      server.rename!("srv1")
    end
    rdns = h.transport.requests.find!(&.url.ends_with?("/rdns/192.0.2.30"))
    URI::Params.parse(rdns.body)["ptr"].should eq("srv1.initech.example")
    h.transport.posted?("/server/#{HETZNER_ID}").should be_true
  end

  it "refuse un numéro de serveur non entier" do
    h = HetznerHarness.new
    with_adapter_host("hetzner", "hetzner:\n  server_number: abc\n") do |host|
      expect_raises(Beryl::Adapter::InvalidRef, "hetzner.server_number") { Beryl::Server.new(host, h.adapter).boot_disk! }
    end
  end
end
