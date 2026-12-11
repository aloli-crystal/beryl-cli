require "../spec_helper"
require "../support/adapter_conformance"
require "../support/fake_ovh_transport"
require "../support/fake_scaleway_transport"
require "../support/fake_dedibox_transport"

# Adaptateurs de calcul fournis par beryl, éprouvés par la spec de
# conformité commune sur leurs faux transports HTTP.

private OVH_SN        = "ns1.ip-192-0-2.eu"
private SCW_ID        = "11111111-2222-3333-4444-555555555555"
private DEDIBOX_ID    = 186260
private FAILURE_BODY  = %({"message":"boom"})
private ADAPTERS_WAIT = ->(_span : Time::Span) { nil }

# --- OVH ---

class OvhHarness < AdapterHarness
  getter transport = FakeOvhTransport.new

  def initialize
    t = @transport
    sn = Regex.escape(OVH_SN)
    t.stub("GET", /dedicated\/server\/#{sn}\/boot$/, status: 200, body: "[1,2]")
    t.stub("GET", /\/boot\/1$/, status: 200, body: %({"bootId":1,"bootType":"harddisk","kernel":"hdd","supportsUEFI":"yes"}))
    t.stub("GET", /\/boot\/2$/, status: 200, body: %({"bootId":2,"bootType":"rescue","kernel":"rescue64-pro","supportsUEFI":"yes"}))
    t.stub("GET", /me\/sshKey\/admin$/, status: 200, body: %({"keyName":"admin","key":"ssh-ed25519 AAAA admin@initech.example"}))
    t.stub("PUT", /dedicated\/server\/#{sn}$/, status: 200, body: "")
    t.stub("POST", /dedicated\/server\/#{sn}\/reboot$/, status: 200, body: task_json("todo"))
    t.stub("GET", /dedicated\/server\/#{sn}$/, status: 200,
      body: %({"commercialRange":"advance-1","datacenter":"gra3","rack":"G123A","ip":"192.0.2.10"}))
  end

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::Ovh.new
    a.client = build_fake_ovh_client(@transport)
    a
  end

  def ref_block : String
    "ovh:\n  service_name: #{OVH_SN}\n  ssh_key_name: admin\n"
  end

  def expected_ref : String
    OVH_SN
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    status = state.done? ? "done" : (state.failed? ? "ovhError" : "doing")
    @transport.stub("GET", /dedicated\/server\/#{Regex.escape(OVH_SN)}\/task\/7$/, status: 200, body: task_json(status))
  end

  def fail_next_call : Nil
    {"GET", "POST", "PUT"}.each { |m| @transport.stub(m, /dedicated\/server/, status: 500, body: FAILURE_BODY) }
  end

  private def task_json(status : String) : String
    %({"taskId":7,"function":"hardReboot","status":"#{status}"})
  end
end

# --- Scaleway : l'état du serveur dit où en est le redémarrage ---

class DynamicScalewayTransport < FakeScalewayTransport
  property failing = false
  property outcome : String? = nil # "done", "failed" ou nil (en cours)
  getter last_boot = "normal"

  def request(method, url, headers, body) : {Int32, String}
    return {500, FAILURE_BODY} if @failing
    if method == "POST" && url.ends_with?("/reboot")
      @last_boot = body.includes?("rescue") ? "rescue" : "normal"
      return {200, server_json("stopping")}
    end
    return {200, server_json(current_status)} if method == "GET" && url.ends_with?("/servers/#{SCW_ID}")
    super
  end

  private def current_status : String
    case @outcome
    when "done"   then @last_boot == "rescue" ? "rescue" : "ready"
    when "failed" then "error"
    else               "starting"
    end
  end

  private def server_json(status : String) : String
    %({"id":"#{SCW_ID}","status":"#{status}","name":"srv1","offer_name":"EM-A115X","zone":"fr-par-2",) \
    %("ips":[{"id":"ip-1","address":"192.0.2.30","version":"IPv4"},{"id":"ip-2","address":"2001:db8::30","version":"IPv6"}]})
  end
end

class ScalewayHarness < AdapterHarness
  getter transport = DynamicScalewayTransport.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::Scaleway.new
    a.client = build_fake_scaleway_client(@transport)
    a
  end

  def ref_block : String
    "scaleway:\n  server_id: #{SCW_ID}\n  zone: fr-par-2\n"
  end

  def expected_ref : String
    SCW_ID
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    @transport.outcome = state.done? ? "done" : (state.failed? ? "failed" : nil)
  end

  def fail_next_call : Nil
    @transport.failing = true
  end
end

# --- Dedibox : le mode de démarrage dit où en est le redémarrage ---

class DynamicDediboxTransport < FakeDediboxTransport
  property failing = false
  property settled = true
  getter last_boot = "normal"

  def request(method, url, headers, body) : {Int32, String}
    return {500, FAILURE_BODY} if @failing
    if method == "POST"
      @last_boot = "rescue" if url.includes?("/server/boot/rescue/")
      @last_boot = "normal" if url.includes?("/server/boot/normal/")
      return {200, %({"login":"sd-1","password":"-","ip":"192.0.2.20","protocol":"ssh"})} if url.includes?("/boot/rescue/")
      return {200, "true"}
    end
    if method == "GET" && url.includes?("/server/#{DEDIBOX_ID}")
      mode = @settled ? @last_boot : "test"
      return {200, %({"id":#{DEDIBOX_ID},"offer":"Start-2-S","hostname":"srv1","boot_mode":"#{mode}",) \
                   %("ip":[{"address":"192.0.2.20","type":"public"}]})}
    end
    super
  end
end

class DediboxHarness < AdapterHarness
  getter transport = DynamicDediboxTransport.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::Dedibox.new
    a.client = DediboxApi::Client.new(token: "test-token", transport: @transport)
    a
  end

  def ref_block : String
    "dedibox:\n  server_id: #{DEDIBOX_ID}\n"
  end

  def expected_ref : String
    DEDIBOX_ID.to_s
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    @transport.settled = state.done?
  end

  def fail_next_call : Nil
    @transport.failing = true
  end

  # Dedibox n'a pas d'état d'échec : un refus arrive à l'appel même.
  def task_can_fail? : Bool
    false
  end
end

it_behaves_like_an_adapter(OvhHarness)
it_behaves_like_an_adapter(ScalewayHarness)
it_behaves_like_an_adapter(DediboxHarness)

describe Beryl::Adapter::Ovh do
  it "est enregistré sous `ovh`, capacité calcul" do
    Beryl::Adapter.find("ovh").should be_a(Beryl::Adapter::Ovh)
    Beryl::Adapter::Ovh.new.capabilities.should eq([:compute])
  end

  it "relève ses verbes facultatifs" do
    Beryl::Adapter::Ovh.new.defined_verbs.should eq(
      %w[find_by_ip pending_task private_network_attach! private_networks reverse_dns! servers]
    )
  end

  it "reprend les identifiants du provider OVH" do
    Beryl::Adapter::Ovh.new.credentials.map(&.name).should eq(Beryl::Providers::Ovh.new.credentials_env_vars.map(&.name))
  end

  it "traduit les états des tâches de serveur" do
    Beryl::Adapter::Ovh.server_state("done").done?.should be_true
    Beryl::Adapter::Ovh.server_state("ovhError").failed?.should be_true
    Beryl::Adapter::Ovh.server_state("cancelled").failed?.should be_true
    Beryl::Adapter::Ovh.server_state("doing").running?.should be_true
    Beryl::Adapter::Ovh.server_state("todo").pending?.should be_true
  end

  it "tient pour finie une tâche vRack purgée par OVH" do
    Beryl::Adapter::Ovh.vrack_state(nil).done?.should be_true
    Beryl::Adapter::Ovh.vrack_state("error").failed?.should be_true
  end

  it "reprend une tâche de redémarrage déjà en cours" do
    h = OvhHarness.new
    sn = Regex.escape(OVH_SN)
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/task\?.*status=doing/, status: 200, body: "[]")
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/task\?.*status=todo/, status: 200, body: "[5,9]")
    task = h.adapter.as(Beryl::Adapter::Ovh).pending_task(Beryl::Adapter::ServerRef.new("ovh", OVH_SN))
    task.try(&.id).should eq("9")
  end

  it "rattache au vRack et suit la tâche du vRack, pas celle du serveur" do
    h = OvhHarness.new
    sn = Regex.escape(OVH_SN)
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/virtualNetworkInterface$/, status: 200, body: %(["uuid-1"]))
    h.transport.stub("GET", /virtualNetworkInterface\/uuid-1$/, status: 200, body: %({"mode":"vrack","vrack":null}))
    h.transport.stub("POST", /vrack\/pn-1\/dedicatedServerInterface$/, status: 200, body: %({"id":31}))
    h.transport.stub("GET", /vrack\/pn-1\/task\/31$/, status: 200, body: %({"status":"done"}))
    with_adapter_host("ovh", h.ref_block) do |host|
      task = Beryl::Server.new(host, h.adapter).private_network_attach!("pn-1")
      task.context.should eq("pn-1")
      task.wait!(timeout: 1.second, interval: 0.seconds, sleeper: ADAPTERS_WAIT).state.done?.should be_true
    end
  end

  it "lit l'inventaire au format neutre" do
    h = OvhHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      inv = Beryl::Server.new(host, h.adapter).inventory
      inv.commercial_range.should eq("advance-1")
      inv.datacenter.should eq("gra3")
      inv.ipv4.should eq("192.0.2.10")
      inv.rack.should eq("G123A")
    end
  end
end

describe Beryl::Adapter::Scaleway do
  it "porte la zone de la fiche dans la référence" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).ref.zone.should eq("fr-par-2")
    end
  end

  it "rescue sans clé déclarée : Scaleway pose celles du projet" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", "scaleway:\n  server_id: #{SCW_ID}\n") do |host|
      Beryl::Server.new(host, h.adapter).rescue!.context.should eq("rescue")
      h.transport.last_boot.should eq("rescue")
    end
  end

  it "ne tient le rescue pour fini qu'à l'état `rescue`" do
    Beryl::Adapter::Scaleway.server_state("ready", "rescue").running?.should be_true
    Beryl::Adapter::Scaleway.server_state("rescue", "rescue").done?.should be_true
    Beryl::Adapter::Scaleway.server_state("error", "ready").failed?.should be_true
  end

  it "lit IPv4, IPv6, offre et zone" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", h.ref_block) do |host|
      inv = Beryl::Server.new(host, h.adapter).inventory
      {inv.ipv4, inv.ipv6, inv.commercial_range, inv.datacenter}.should eq({"192.0.2.30", "2001:db8::30", "EM-A115X", "fr-par-2"})
    end
  end
end

describe Beryl::Adapter::Dedibox do
  it "refuse une référence non entière" do
    h = DediboxHarness.new
    with_adapter_host("dedibox", "dedibox:\n  server_id: abc\n") do |host|
      expect_raises(Beryl::Adapter::InvalidRef, "dedibox.server_id") { Beryl::Server.new(host, h.adapter).boot_disk! }
    end
  end

  it "rescue sans clé déclarée : Dedibox pose celles du compte" do
    h = DediboxHarness.new
    with_adapter_host("dedibox", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).rescue!.context.should eq("rescue")
      h.transport.last_boot.should eq("rescue")
    end
  end
end
