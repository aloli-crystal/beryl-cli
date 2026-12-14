require "../spec_helper"
require "../support/adapter_conformance"
require "../support/fake_ovh_transport"
require "../support/fake_scaleway_transport"
require "../support/fake_dedibox_transport"
require "../support/fake_gandi_transport"

# Adaptateurs de calcul fournis par beryl, éprouvés par la spec de
# conformité commune sur leurs faux transports HTTP.

private OVH_SN        = "ns1.ip-192-0-2.eu"
private SCW_ID        = "11111111-2222-3333-4444-555555555555"
private DEDIBOX_ID    = 186260
private FAILURE_BODY  = %({"message":"boom"})
private ADAPTERS_WAIT = ->(_span : Time::Span) { nil }

# Zone OVH factice (`/domain/zone`) : deux A au sommet, un A pour `www`
# que rend aussi le filtre `subDomain` d'OVH (beryl refiltre).
private def stub_ovh_zone(t : FakeOvhTransport) : Nil
  rec = ->(id : Int32, sub : String, target : String) {
    %({"id":#{id},"zone":"example.net","subDomain":"#{sub}","fieldType":"A","target":"#{target}","ttl":0})
  }
  t.stub("GET", /\/domain\/zone\/example\.net\/record(\?.*)?$/, status: 200, body: "[1,2,3]")
  t.stub("GET", /\/domain\/zone\/example\.net\/record\/1$/, status: 200, body: rec.call(1, "", "192.0.2.1"))
  t.stub("GET", /\/domain\/zone\/example\.net\/record\/2$/, status: 200, body: rec.call(2, "", "192.0.2.9"))
  t.stub("GET", /\/domain\/zone\/example\.net\/record\/3$/, status: 200, body: rec.call(3, "www", "192.0.2.1"))
  t.stub("DELETE", /\/domain\/zone\/example\.net\/record\/\d+$/, status: 200, body: "")
  t.stub("POST", /\/domain\/zone\/example\.net\/record$/, status: 200, body: rec.call(4, "", "192.0.2.2"))
  t.stub("POST", /\/domain\/zone\/example\.net\/refresh$/, status: 200, body: "")
end

# --- OVH ---

private OVH_SERVICE_INFOS = %({"expiration":"2026-12-18","engagedUpTo":null,"status":"ok","canDeleteAtExpiration":true,) +
                            %("renew":{"automatic":true,"deleteAtExpiration":false,"forced":false,"manualPayment":false,"period":1}})

# Facturation OVH du serveur du banc (`serviceInfos`).
private def stub_service_infos(t : FakeOvhTransport) : Nil
  path = /dedicated\/server\/#{Regex.escape(OVH_SN)}\/serviceInfos$/
  t.stub("GET", path, status: 200, body: OVH_SERVICE_INFOS)
  t.stub("PUT", path, status: 200, body: "null")
end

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
    {"GET", "POST", "PUT"}.each { |m| @transport.stub(m, /dedicated\/server|domain\/zone/, status: 500, body: FAILURE_BODY) }
  end

  def stub_dns_zone : Nil
    stub_ovh_zone(@transport)
  end

  private def task_json(status : String) : String
    %({"taskId":7,"function":"hardReboot","status":"#{status}"})
  end
end

# --- OVH VPS : mode de démarrage, tâches en cours et état du VPS ---

private OVH_VPS_SN = "vps-3f2780d2.vps.ovh.ca"

class DynamicOvhVpsTransport < FakeOvhTransport
  property failing = false
  property settled = true
  getter netboot = "local"
  getter netboot_changes = 0
  getter reboots = 0

  def initialize
    super
    vps = Regex.escape(OVH_VPS_SN)
    stub("GET", /\/vps$/, status: 200, body: %(["#{OVH_VPS_SN}"]))
    stub("GET", /\/vps\/#{vps}\/ips$/, status: 200, body: %(["192.0.2.40","2001:db8:0:0:0:0:0:40"]))
    stub("GET", /\/vps\/#{vps}\/ips\/2001/, status: 200, body: %({"gateway":"2001:db8::1"}))
    stub("GET", /me\/sshKey\/admin$/, status: 200, body: %({"keyName":"admin","key":"ssh-ed25519 AAAA admin@initech.example"}))
    # Aucun courriel reçu : le rescue relève l'historique avant de redémarrer.
    stub("GET", /\/email\/history$/, status: 200, body: "[]")
  end

  # Remet le VPS dans un état donné (ex. déjà en rescue).
  def put_in(mode : String) : Nil
    @netboot = mode
    @settled = true
  end

  def request(method, url, headers, body) : {Int32, String}
    return {500, FAILURE_BODY} if @failing
    path = URI.parse(url).path
    base = "/vps/#{OVH_VPS_SN}"
    if path.ends_with?(base) && method == "PUT"
      @netboot = JSON.parse(body)["netbootMode"].as_s
      @netboot_changes += 1
      return {200, ""}
    end
    return {200, vps_json} if path.ends_with?(base) && method == "GET"
    return {200, @settled ? "[]" : "[3]"} if path.ends_with?("#{base}/tasks") && method == "GET"
    if path.ends_with?("#{base}/reboot") && method == "POST"
      @reboots += 1
      return {200, %({"id":42})}
    end
    super
  end

  private def vps_json : String
    state = @settled ? (@netboot == "rescue" ? "rescued" : "running") : "rebooting"
    %({"state":"#{state}","netbootMode":"#{@netboot}","displayName":"#{OVH_VPS_SN}",) \
    %("model":{"name":"vps-2025-model2"},"zone":"Region OpenStack: os-bhs7"})
  end
end

class OvhVpsHarness < AdapterHarness
  getter transport = DynamicOvhVpsTransport.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::OvhVps.new
    a.client = build_fake_ovh_client(@transport)
    a.sleeper = ADAPTERS_WAIT
    a
  end

  def ref_block : String
    "ovh:\n  service_name: #{OVH_VPS_SN}\n  ssh_key_name: admin\n"
  end

  def expected_ref : String
    OVH_VPS_SN
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    @transport.settled = state.done?
  end

  def fail_next_call : Nil
    @transport.failing = true
  end

  # Un VPS n'a pas d'état d'échec : il finit dans l'état voulu ou l'attente
  # expire.
  def task_can_fail? : Bool
    false
  end

  def stub_dns_zone : Nil
    stub_ovh_zone(@transport)
  end
end

# --- Gandi LiveDNS : DNS seulement ---

class GandiDnsTransport < FakeGandiTransport
  property failing = false

  def request(method, url, headers, body) : {Int32, String}
    @requests << Request.new(method, url, body)
    return {500, FAILURE_BODY} if @failing
    case {method, URI.parse(url).path}
    when {"GET", /\/domains\/example\.net\/records\/@\/A$/}
      {200, %({"rrset_name":"@","rrset_type":"A","rrset_ttl":300,"rrset_values":["192.0.2.1","192.0.2.9"]})}
    when {"GET", /\/domains\/example\.net\/records$/}
      {200, %([{"rrset_name":"@","rrset_type":"A","rrset_ttl":300,"rrset_values":["192.0.2.1","192.0.2.9"]},) \
            %({"rrset_name":"www","rrset_type":"A","rrset_ttl":300,"rrset_values":["192.0.2.1"]}])}
    when {"GET", /\/records\//}    then {404, %({"message":"not found"})}
    when {"PUT", /\/records\//}    then {201, %({"message":"DNS Record Created"})}
    when {"DELETE", /\/records\//} then {404, %({"message":"not found"})}
    else                                {404, %({"message":"not found"})}
    end
  end
end

class GandiHarness < AdapterHarness
  getter transport = GandiDnsTransport.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::Gandi.new
    a.client = build_fake_gandi_client(@transport)
    a
  end

  # Gandi ne sert aucun serveur : rien à référencer ni à attendre.
  def ref_block : String
    ""
  end

  def expected_ref : String
    ""
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
  end

  def fail_next_call : Nil
    @transport.failing = true
  end
end

# --- Scaleway : l'état du serveur dit où en est le redémarrage ---

class DynamicScalewayTransport < FakeScalewayTransport
  property failing = false
  property outcome : String? = nil # "done", "failed" ou nil (en cours)
  getter last_boot = "normal"
  # Clés posées à l'installation (`install.ssh_key_ids`).
  property install_keys = [] of String

  def request(method, url, headers, body) : {Int32, String}
    return {500, FAILURE_BODY} if @failing
    if method == "GET" && (m = url.match(/\/ssh-keys\/([\w-]+)$/))
      return {200, %({"id":"#{m[1]}","name":"#{m[1]}","public_key":"ssh-ed25519 #{m[1].upcase}KEY #{m[1]}@initech.example"})}
    end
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
    %("install":{"ssh_key_ids":#{@install_keys.to_json}},) \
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
it_behaves_like_an_adapter(OvhVpsHarness)
it_behaves_like_an_adapter(ScalewayHarness)
it_behaves_like_an_adapter(DediboxHarness)
it_behaves_like_an_adapter(GandiHarness)

describe "Beryl::Adapter.for_host" do
  it "n'emploie l'adaptateur sans sorte que pour un serveur dédié" do
    Beryl::Adapter.for_host("scaleway", "dedicated").should be_a(Beryl::Adapter::Scaleway)
    Beryl::Adapter.for_host("scaleway", "vps").should be_nil
  end

  it "VPS chez un hébergeur sans adaptateur VPS : erreur claire" do
    with_adapter_host("scaleway", "kind: vps\nscaleway:\n  server_id: #{SCW_ID}\n") do |host|
      expect_raises(Beryl::Adapter::UnsupportedKind, /vps/) { Beryl::Server.for(host) }
    end
  end
end

describe Beryl::Adapter::Ovh do
  it "est enregistré sous `ovh`, capacités calcul et DNS" do
    Beryl::Adapter.find("ovh").should be_a(Beryl::Adapter::Ovh)
    Beryl::Adapter::Ovh.new.capabilities.should eq([:compute, :dns])
  end

  it "relève ses verbes facultatifs" do
    Beryl::Adapter::Ovh.new.defined_verbs.should eq(
      %w[billing cancel_termination! edge_firewall edge_firewall! find_by_ip os_images os_install! os_install_plan os_install_progress pending_task private_network private_network_attach! private_networks provider_monitoring provider_monitoring! public_addresses reverse_dns! servers task_comment terminate!]
    )
  end

  it "identifiants communs aux serveurs dédiés et aux VPS" do
    Beryl::Adapter::Ovh.new.credentials.map(&.name).should eq(Beryl::Adapter::OvhVps.new.credentials.map(&.name))
    Beryl::Adapter::Ovh.new.credentials.map(&.name).should eq(["OVH_APPLICATION_KEY", "OVH_APPLICATION_SECRET", "OVH_CONSUMER_KEY", "OVH_ENDPOINT"])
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

  it "reconnaît le refus « redémarrage déjà demandé » sous ses deux formes (403)" do
    msg = %(HTTP 403 : {"message":"A reboot has already been requested"})
    Beryl::Adapter::Ovh.already_requested?(OvhApi::ApiError.new(msg, 403)).should be_true
    Beryl::Adapter::Ovh.already_requested?(OvhApi::AuthenticationError.new("OVH API POST /dedicated/server/x/reboot → #{msg}")).should be_true
  end

  it "ne prend pas les autres erreurs pour ce refus" do
    Beryl::Adapter::Ovh.already_requested?(OvhApi::ApiError.new("HTTP 403 : forbidden", 403)).should be_false
    Beryl::Adapter::Ovh.already_requested?(OvhApi::ApiError.new("already been requested", 500)).should be_false
    Beryl::Adapter::Ovh.already_requested?(Exception.new("already been requested")).should be_false
  end

  it "redémarrage déjà demandé chez OVH : Busy, avec la tâche en cours" do
    h = OvhHarness.new
    sn = Regex.escape(OVH_SN)
    h.transport.stub("POST", /dedicated\/server\/#{sn}\/reboot$/, status: 403, body: %({"message":"A reboot has already been requested"}))
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/task\?.*status=doing/, status: 200, body: "[]")
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/task\?.*status=todo/, status: 200, body: "[12]")
    with_adapter_host("ovh", h.ref_block) do |host|
      ex = expect_raises(Beryl::Adapter::Busy) { Beryl::Server.new(host, h.adapter).boot_disk! }
      ex.task.id.should eq("12")
    end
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

  it "lit la facturation dans serviceInfos : échéance, engagement, renouvellement" do
    b = Beryl::Adapter::Ovh.billing_from(JSON.parse(OVH_SERVICE_INFOS))
    b.expiration.should eq("2026-12-18")
    b.engaged_up_to.should be_nil
    b.automatic_renewal.should be_true
    b.terminating.should be_false
    b.can_terminate.should be_true
    b.expired.should be_false
    b.status.should be_nil
  end

  it "facturation : réponse sans canDeleteAtExpiration, OVH tranche ; statut expiré signalé" do
    Beryl::Adapter::Ovh.billing_from(JSON.parse(%({"expiration":"2026-12-18","renew":{"deleteAtExpiration":false}}))).can_terminate.should be_true
    expired = Beryl::Adapter::Ovh.billing_from(JSON.parse(OVH_SERVICE_INFOS.sub(%("status":"ok"), %("status":"expired"))))
    expired.expired.should be_true
    expired.status.should eq("expired")
  end

  it "résilie et rétablit : renvoie l'objet renew entier, deleteAtExpiration seul changé" do
    h = OvhHarness.new
    stub_service_infos(h.transport)
    with_adapter_host("ovh", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.terminate!
      server.cancel_termination!
    end
    bodies = h.transport.requests.select(&.method.==("PUT")).map { |r| JSON.parse(r.body) }
    bodies.first.should eq(JSON.parse(
      %({"renew":{"automatic":true,"deleteAtExpiration":true,"forced":false,"manualPayment":false,"period":1}})))
    bodies.last["renew"]["deleteAtExpiration"].as_bool.should be_false
  end

  it "cite le commentaire d'OVH sur une tâche en échec (TaskFailed, Task#comment)" do
    h = OvhHarness.new
    sn = Regex.escape(OVH_SN)
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/task\/77$/, status: 200,
      body: %({"taskId":77,"function":"reinstallServer","status":"customerError","comment":"Aucun disque compatible"}))
    with_adapter_host("ovh", h.ref_block) do |host|
      task = Beryl::Adapter::Task.new(h.adapter.as(Beryl::Adapter::Compute), "77", Beryl::Server.new(host, h.adapter).ref)
      task.comment.should eq "Aucun disque compatible"
      ex = expect_raises(Beryl::Adapter::TaskFailed) { task.wait!(timeout: 1.second, interval: 0.seconds, sleeper: ADAPTER_SPEC_NO_WAIT) }
      ex.message.not_nil!.should end_with "— Aucun disque compatible"
    end
  end

  it "lit les adresses publiques : IPv4, bloc IPv6 routé et son adresse ::1" do
    h = OvhHarness.new
    sn = Regex.escape(OVH_SN)
    h.transport.stub("GET", /dedicated\/server\/#{sn}\/specifications\/network$/, status: 200,
      body: %({"routing":{"ipv6":{"ip":"2001:0db8:0364:3e00::/56"}}}))
    with_adapter_host("ovh", h.ref_block) do |host|
      a = Beryl::Server.new(host, h.adapter).public_addresses
      a.ipv4.should eq("192.0.2.10")
      a.ipv6_block.should eq("2001:db8:364:3e00::/56")
      a.ipv6.should eq("2001:db8:364:3e00::1")
      a.commercial_range.should be_nil
    end
  end

  it "lit la supervision d'OVH : active, coupée, ou illisible si le champ manque" do
    bodies = [%({"monitoring":true}), %({"monitoring":false}), %({"name":"x"})]
    bodies.zip([true, false, nil] of Bool?).each do |body, expected|
      h = OvhHarness.new
      h.transport.stub("GET", /dedicated\/server\/#{Regex.escape(OVH_SN)}$/, status: 200, body: body)
      with_adapter_host("ovh", h.ref_block) do |host|
        Beryl::Server.new(host, h.adapter).provider_monitoring.should eq(expected)
      end
    end
  end
end

describe Beryl::Adapter::OvhVps do
  it "sert `provider: ovh` avec `kind: vps` ; le dédié garde `ovh`" do
    Beryl::Adapter.for_host("ovh", "vps").should be_a(Beryl::Adapter::OvhVps)
    Beryl::Adapter.for_host("ovh", "dedicated").should be_a(Beryl::Adapter::Ovh)
    Beryl::Adapter.provider_names.should_not contain("ovh_vps")
  end

  it "reconnaît un VPS à son nom de service, sans `kind:` dans la fiche" do
    h = OvhVpsHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      Beryl::Server.for(host).adapter.should be_a(Beryl::Adapter::OvhVps)
    end
  end

  it "relève les verbes de la base commune (reverse DNS) et pas le vRack" do
    Beryl::Adapter::OvhVps.new.defined_verbs.should eq(%w[edge_firewall edge_firewall! find_by_ip rescue_access reverse_dns! servers])
  end

  it "rescue : bascule le mode de démarrage, puis redémarre" do
    h = OvhVpsHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).rescue!.context.should eq("rescued")
    end
    {h.transport.netboot, h.transport.netboot_changes, h.transport.reboots}.should eq({"rescue", 1, 1})
  end

  it "rescue relancé sur un VPS déjà en rescue : ni bascule ni redémarrage" do
    h = OvhVpsHarness.new
    h.transport.put_in("rescue")
    with_adapter_host("ovh", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).rescue!.wait!(timeout: 1.second, interval: 0.seconds, sleeper: ADAPTERS_WAIT).state.done?.should be_true
    end
    {h.transport.netboot_changes, h.transport.reboots}.should eq({0, 0})
  end

  it "ne redémarre pas une seconde fois quand OVH l'a déjà fait" do
    h = OvhVpsHarness.new
    h.transport.settled = false
    with_adapter_host("ovh", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).rescue!
    end
    {h.transport.netboot_changes, h.transport.reboots}.should eq({1, 0})
  end

  it "rescue_access : rien tant que le courriel d'OVH n'est pas arrivé" do
    h = OvhVpsHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.rescue_access(server.rescue!).should be_nil
    end
  end

  it "reboot! redémarre toujours, sur le disque" do
    h = OvhVpsHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      Beryl::Server.new(host, h.adapter).reboot!.context.should eq("running")
    end
    {h.transport.netboot, h.transport.reboots}.should eq({"local", 1})
  end

  it "lit l'inventaire au format neutre" do
    h = OvhVpsHarness.new
    with_adapter_host("ovh", h.ref_block) do |host|
      inv = Beryl::Server.new(host, h.adapter).inventory
      {inv.commercial_range, inv.datacenter, inv.display_name}.should eq({"vps-2025-model2", "bhs7", nil})
      {inv.ipv4, inv.ipv6, inv.ipv6_gateway}.should eq({"192.0.2.40", "2001:db8::40", "2001:db8::1"})
    end
  end

  it "retrouve un VPS par son IP" do
    h = OvhVpsHarness.new
    h.adapter.as(Beryl::Adapter::OvhVps).find_by_ip("192.0.2.40").try(&.value).should eq(OVH_VPS_SN)
    h.adapter.as(Beryl::Adapter::OvhVps).find_by_ip("192.0.2.99").should be_nil
  end
end

describe "Beryl::Adapter — DNS" do
  it "Gandi : enregistré sous `gandi`, DNS seulement, choisi par `dns_provider:`" do
    Beryl::Adapter::Gandi.new.capabilities.should eq([:dns])
    Beryl::Zone.find("example.net", "gandi").adapter.should be_a(Beryl::Adapter::Gandi)
    Beryl::Zone.find("example.net", "ovh").adapter.should be_a(Beryl::Adapter::Ovh)
    expect_raises(Beryl::Adapter::UnknownAdapter, "inconnu") { Beryl::Zone.find("example.net", "inconnu") }
  end

  it "Gandi : PUT du rrset entier ; supprimer un rrset absent n'est pas une erreur" do
    h = GandiHarness.new
    zone = Beryl::Zone.new("example.net", h.adapter)
    zone.replace_rrset!("", "A", ["192.0.2.1", "192.0.2.2"], 600)
    put = h.transport.last
    {put.method, URI.parse(put.url).path.ends_with?("/records/@/A")}.should eq({"PUT", true})
    JSON.parse(put.body)["rrset_values"].as_a.map(&.as_s).should eq(["192.0.2.1", "192.0.2.2"])
    zone.replace_rrset!("old", "TXT", [] of String)
    h.transport.last.method.should eq("DELETE")
  end

  it "OVH : ne réécrit que ce qui change dans le rrset, puis rafraîchit" do
    h = OvhHarness.new
    h.stub_dns_zone
    zone = Beryl::Zone.new("example.net", h.adapter)
    zone.replace_rrset!("", "A", ["192.0.2.1", "192.0.2.2"], 600)
    zone.refresh!
    writes = h.transport.requests.reject { |r| r.method == "GET" }
    writes.map { |r| {r.method, r.url.sub(/\A.*\/domain\/zone\/example\.net/, "")} }
      .should eq([{"DELETE", "/record/2"}, {"POST", "/record"}, {"POST", "/refresh"}])
  end

  it "un adaptateur de calcul seul ne sert pas de zone" do
    expect_raises(Beryl::Adapter::Unsupported, "records") { Beryl::Zone.find("example.net", "scaleway").records }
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

  it "rescue : on entre en `rescue`, par clé, puis sudo ; la tâche ne prouve pas le redémarrage" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.rescue_access(server.rescue!).should eq(Beryl::Adapter::RescueAccess.new("rescue"))
      server.confirms_reboot?.should be_false
    end
  end

  it "vérifie que le rescue acceptera la clé locale (clés de l'installation)" do
    h = ScalewayHarness.new
    h.transport.install_keys = ["k1", "k2"]
    with_adapter_host("scaleway", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.check_rescue_key!("ssh-ed25519 K2KEY autre-commentaire")
      error = expect_raises(Beryl::Adapter::RescueFailed) { server.check_rescue_key!("ssh-ed25519 AUTRE moi@initech.example") }
      error.message.to_s.should contain("scaleway-reinstall")
    end
  end

  it "refuse un serveur installé sans clé SSH" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", h.ref_block) do |host|
      expect_raises(Beryl::Adapter::RescueFailed, /install.ssh_key_ids/) do
        Beryl::Server.new(host, h.adapter).check_rescue_key!("ssh-ed25519 AAAA moi@initech.example")
      end
    end
  end

  it "retrouve la zone d'un serveur désigné par son seul UUID" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", "scaleway:\n  server_id: #{SCW_ID}\n") do |host|
      Beryl::Server.new(host, h.adapter).rescue!.ref.zone.should eq("fr-par-2")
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

describe "Beryl::Adapter::Scaleway — reverse DNS et nom" do
  it "reverse IPv4 par le PATCH du serveur, IPv6 par celui de l'IP ; nom par le PATCH du serveur" do
    h = ScalewayHarness.new
    server_body = %({"id":"#{SCW_ID}","status":"ready","zone":"fr-par-2","ips":[]})
    h.transport.stub("PATCH", /servers\/#{SCW_ID}$/, 200, server_body)
    h.transport.stub("PATCH", /servers\/#{SCW_ID}\/ips\/ip-2$/, 200, %({"id":"ip-2","address":"2001:db8::30","version":"IPv6"}))
    with_adapter_host("scaleway", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.reverse_dns!("192.0.2.30", "srv1.initech.example")
      server.reverse_dns!("2001:db8::30", "srv1.initech.example")
      server.rename!("srv1")
    end
    patches = h.transport.requests.select(&.method.==("PATCH"))
    patches.map(&.url.split("/fr-par-2").last).should eq ["/servers/#{SCW_ID}", "/servers/#{SCW_ID}/ips/ip-2", "/servers/#{SCW_ID}"]
    JSON.parse(patches[0].body.not_nil!)["reverse"].should eq "srv1.initech.example"
    JSON.parse(patches[1].body.not_nil!)["reverse"].should eq "srv1.initech.example"
    JSON.parse(patches[2].body.not_nil!)["name"].should eq "srv1"
  end

  it "refuse une adresse qui n'est pas celle du serveur" do
    h = ScalewayHarness.new
    with_adapter_host("scaleway", h.ref_block) do |host|
      expect_raises(Beryl::Adapter::Error, /198.51.100.1/) do
        Beryl::Server.new(host, h.adapter).reverse_dns!("198.51.100.1", "srv1.initech.example")
      end
    end
  end
end

describe Beryl::Adapter::Dedibox do
  it "renomme le serveur dans la console (PUT du hostname)" do
    h = DediboxHarness.new
    h.transport.stub("PUT", /\/server\/#{DEDIBOX_ID}$/, 200, "true")
    with_adapter_host("dedibox", h.ref_block) { |host| Beryl::Server.new(host, h.adapter).rename!("srv1") }
    put = h.transport.requests.find!(&.method.==("PUT"))
    put.body.to_s.should contain("srv1")
  end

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

  it "rescue : on entre en `sd-<id>` par clé, puis sudo avec le mot de passe de l'API" do
    h = DediboxHarness.new
    with_adapter_host("dedibox", h.ref_block) do |host|
      server = Beryl::Server.new(host, h.adapter)
      server.rescue_access(server.rescue!).should eq(Beryl::Adapter::RescueAccess.new("sd-1", "-"))
      server.confirms_reboot?.should be_false
    end
  end
end

describe "Beryl::Adapter — client construit d'après les identifiants de l'adaptateur" do
  it "identifiant absent : AuthError, qui nomme la variable" do
    ovh = Beryl::Adapter::Ovh.new
    ovh.env = {"OVH_APPLICATION_KEY" => "ak"}
    expect_raises(Beryl::Adapter::AuthError, /OVH_APPLICATION_SECRET/) { ovh.client }
    dedibox = Beryl::Adapter::Dedibox.new
    dedibox.env = {} of String => String
    expect_raises(Beryl::Adapter::AuthError, /DEDIBOX_TOKEN/) { dedibox.client }
  end

  it "point d'entrée OVH inconnu : refus clair" do
    ovh = Beryl::Adapter::Ovh.new
    ovh.env = {"OVH_APPLICATION_KEY" => "ak", "OVH_APPLICATION_SECRET" => "as", "OVH_CONSUMER_KEY" => "ck", "OVH_ENDPOINT" => "mars"}
    expect_raises(Beryl::Adapter::Error, /OVH_ENDPOINT invalide : "mars"/) { ovh.client }
  end

  it "identifiants présents (env= du compte, pas l'ENV du processus) : client construit" do
    scw = Beryl::Adapter::Scaleway.new
    scw.env = {"SCW_SECRET_KEY" => "sk"}
    scw.client.should be_a(ScalewayApi::Client)
    dedibox = Beryl::Adapter::Dedibox.new
    dedibox.env = {"DEDIBOX_TOKEN" => "tk"}
    dedibox.client.should be_a(DediboxApi::Client)
  end
end

describe "Beryl::Adapter — hébergeur vu par init, add-provider et add-domain" do
  it "for_provider : l'adaptateur des serveurs dédiés, pas une variante" do
    Beryl::Adapter.for_provider("ovh").should be_a(Beryl::Adapter::Ovh)
    Beryl::Adapter.for_provider("gandi").should be_a(Beryl::Adapter::Gandi)
    Beryl::Adapter.for_provider("ovh_vps").should be_nil
    Beryl::Adapter.for_provider("inconnu").should be_nil
  end

  it "provider_capabilities : toutes variantes réunies" do
    Beryl::Adapter.provider_capabilities("ovh").should eq([:compute, :dns])
    Beryl::Adapter.provider_capabilities("gandi").should eq([:dns])
    Beryl::Adapter.provider_capabilities("scaleway").should eq([:compute])
    Beryl::Adapter.provider_capabilities("inconnu").should be_empty
  end

  it "ssh_key_settings : ssh_key_name chez OVH, rien où toutes les clés sont posées" do
    Beryl::Adapter::Ovh.new.ssh_key_settings("admin").should eq({"ssh_key_name" => "admin"})
    Beryl::Adapter::Scaleway.new.ssh_key_settings("uuid").should be_empty
    Beryl::Adapter::Dedibox.new.ssh_key_settings("42").should be_empty
  end

  it "bootstrap_plan : OVH annonce la génération de la consumer key, les autres rien" do
    Beryl::Adapter::Ovh.new.bootstrap_plan.to_s.should contain("POST /auth/credential")
    Beryl::Adapter::Scaleway.new.bootstrap_plan.should be_nil
  end
end

describe "Beryl::Adapter — Gandi, Dedibox et Scaleway sans ancien fournisseur" do
  it "Gandi : une entrée par valeur, @ = sommet ; un rrset nommé est lu seul" do
    t = FakeGandiTransport.new
    t.status = 200
    t.response_body = %([{"rrset_name":"@","rrset_type":"MX","rrset_ttl":10800,"rrset_values":["1 mx0.example.org.","5 mx1.example.org."]},) +
                      %({"rrset_name":"www","rrset_type":"CNAME","rrset_ttl":300,"rrset_values":["example.github.io."]}])
    gandi = Beryl::Adapter::Gandi.new
    gandi.client = build_fake_gandi_client(t)
    gandi.records("example.org").should eq([
      Beryl::DnsEntry.new("", "MX", "1 mx0.example.org.", 10800),
      Beryl::DnsEntry.new("", "MX", "5 mx1.example.org.", 10800),
      Beryl::DnsEntry.new("www", "CNAME", "example.github.io.", 300),
    ])
    one = FakeGandiTransport.new
    one.status = 200
    one.response_body = %({"rrset_name":"www","rrset_type":"CNAME","rrset_ttl":300,"rrset_values":["example.github.io."]})
    gandi.client = build_fake_gandi_client(one)
    gandi.records("example.org", "www", "CNAME").map(&.value).should eq(["example.github.io."])
    one.last.url.should end_with("/records/www/CNAME")
  end

  it "Gandi : refresh_zone! sans appel (LiveDNS propage seul), jeton GANDI_PAT" do
    t = FakeGandiTransport.new
    gandi = Beryl::Adapter::Gandi.new
    gandi.client = build_fake_gandi_client(t)
    gandi.refresh_zone!("example.org")
    t.requests.should be_empty
    gandi.credentials.map(&.name).should eq(["GANDI_PAT"])
    gandi.help_details.to_s.should contain("LiveDNS")
  end

  it "Dedibox : clés IAM du compte (id, description, clé publique)" do
    t = FakeDediboxTransport.new
    t.stub("GET", /\/user\/key\/ssh$/, status: 200, body: %(["/api/v1/user/key/ssh/42"]))
    t.stub("GET", /\/user\/key\/ssh\/42$/, status: 200, body: %({"id":42,"description":"admin","key":"ssh-ed25519 AAAA admin@initech.example"}))
    dedibox = Beryl::Adapter::Dedibox.new
    dedibox.client = DediboxApi::Client.new(token: "test-token", transport: t)
    keys = dedibox.ssh_keys
    keys.map { |k| {k.id, k.name, k.public_key} }.should eq([{"42", "admin", "ssh-ed25519 AAAA admin@initech.example"}])
    dedibox.credentials.map(&.name).should eq(["DEDIBOX_TOKEN"])
  end

  it "Scaleway : clés IAM du projet, identifiées par UUID" do
    t = FakeScalewayTransport.new
    t.stub("GET", /iam\/v1alpha1\/ssh-keys/, status: 200,
      body: %({"ssh_keys":[{"id":"11111111-2222-3333-4444-555555555555","name":"admin","public_key":"ssh-ed25519 AAAA admin@initech.example"}]}))
    scw = Beryl::Adapter::Scaleway.new
    scw.client = build_fake_scaleway_client(t)
    scw.ssh_keys.map { |k| {k.id, k.name} }.should eq([{"11111111-2222-3333-4444-555555555555", "admin"}])
  end

  it "Scaleway : organisation obligatoire, zone et projet facultatifs ; droits IAM dans l'aide" do
    vars = Beryl::Adapter::Scaleway.new.credentials
    vars.map(&.name).should eq(["SCW_ACCESS_KEY", "SCW_SECRET_KEY", "SCW_DEFAULT_ORGANIZATION_ID", "SCW_DEFAULT_ZONE", "SCW_DEFAULT_PROJECT_ID"])
    vars.select(&.optional).map(&.name).should eq(["SCW_DEFAULT_ZONE", "SCW_DEFAULT_PROJECT_ID"])
    vars.find!(&.name.==("SCW_DEFAULT_ZONE")).default.should eq("fr-par-2")
    help = Beryl::Adapter::Scaleway.new.help_details.to_s
    Beryl::Adapter::Scaleway::REQUIRED_PERMISSIONS.each { |perm| help.should contain(perm) }
  end
end
