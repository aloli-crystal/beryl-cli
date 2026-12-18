require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/firewall"

private CONFIG = File.expand_path("../../fixtures/config/inventory", __DIR__)
private IP     = "141.94.97.138"
private BLOCK  = "141.94.97.138%2F32"

private alias OvhFirewall = Beryl::Adapter::OvhFirewall

# IP sous protection GAME (mode pare-feu `game_mode`, nil : 404 d'OVH) ;
# pare-feu réseau créé (`edge`, actif ou non) ou absent (nil : liste vide).
private def stub_ip(t : FakeOvhTransport, ip : String, game_mode : Bool?, edge : Bool?, cidr : String? = nil) : Nil
  block = Regex.escape((cidr || "#{ip}/32").gsub('/', "%2F"))
  addr = Regex.escape(ip)
  if game_mode.nil?
    t.stub("GET", /\/ip\/#{block}\/game$/, status: 404, body: %({"message":"not found"}))
  else
    t.stub("GET", /\/ip\/#{block}\/game$/, status: 200, body: %(["#{ip}"]))
    t.stub("GET", /\/ip\/#{block}\/game\/#{addr}$/, status: 200, body: %({"firewallModeEnabled":#{game_mode},"ipOnGame":"#{ip}"}))
  end
  if edge.nil?
    t.stub("GET", /\/ip\/#{block}\/firewall$/, status: 200, body: "[]")
  else
    t.stub("GET", /\/ip\/#{block}\/firewall$/, status: 200, body: %(["#{ip}"]))
    t.stub("GET", /\/ip\/#{block}\/firewall\/#{addr}$/, status: 200, body: %({"enabled":#{edge},"ipOnFirewall":"#{ip}"}))
  end
  t.stub("GET", /\/ip\/#{block}\/mitigation$/, status: 200, body: "[]")
  t.stub("PUT", /\/ip\/#{block}\/(game|firewall)\/#{addr}$/, status: 200, body: "null")
end

private def transport_with(game_mode : Bool?, edge : Bool?) : FakeOvhTransport
  t = FakeOvhTransport.new
  stub_ip(t, IP, game_mode, edge)
  t
end

private def puts_of(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("PUT")).map { |r| "#{r.url.split("/ip/").last} #{r.body}" }
end

private def fresh_ovh(t : FakeOvhTransport) : Beryl::CLI::AdapterScope::Fresh
  a = Beryl::Adapter::Ovh.new
  a.client = build_fake_ovh_client(t)
  ->(_registered : Beryl::Adapter::Abstract) { a.as(Beryl::Adapter::Abstract) }
end

# Les deux serveurs de la fixture (`inventory.ipv4`) : GAME actif, pare-feu
# réseau absent. neuf a aussi une IPv6 (`inventory.ipv6`, bloc /56) :
# `game_v6` y règle le mode pare-feu GAME (nil : 404 d'OVH).
private NEUF_V6       = "2001:db8:364:3e00::1"
private NEUF_V6_BLOCK = "2001:db8:364:3e00::/56"

private def fleet_transport(game_v6 : Bool? = nil) : FakeOvhTransport
  t = FakeOvhTransport.new
  {"203.0.113.10", "203.0.113.11"}.each { |ip| stub_ip(t, ip, true, nil) }
  stub_ip(t, NEUF_V6, game_v6, nil, NEUF_V6_BLOCK)
  t
end

describe Beryl::Adapter::OvhFirewall do
  it "chemins : bloc /32 encodé, puis l'IP" do
    OvhFirewall.path(IP, "game").should eq "/ip/141.94.97.138%2F32/game/141.94.97.138"
    OvhFirewall.path(IP, "firewall").should eq "/ip/141.94.97.138%2F32/firewall/141.94.97.138"
  end

  it "chemins IPv6 : le bloc donné, `/` encodé, `:` bruts" do
    OvhFirewall.path("2001:db8::1", "game", "2001:db8::/64").should eq "/ip/2001:db8::%2F64/game/2001:db8::1"
  end

  it "IPv6 sans bloc : refusée, jamais de bloc déduit de l'adresse" do
    expect_raises(Beryl::Adapter::Error, /ipv6_block/) { OvhFirewall.block("2001:db8::1") }
  end

  it "état IPv6 : interroge le bloc, pas un /32" do
    t = FakeOvhTransport.new
    stub_ip(t, "2001:db8::1", true, nil, "2001:db8::/64")
    s = OvhFirewall.state(build_fake_ovh_client(t), "2001:db8::1", ipv6_block: "2001:db8::/64")
    s.filters.first.enabled.should be_true
    t.requests.map(&.url.split("/ip/").last).should contain "2001:db8::%2F64/game"
  end

  it "état : mode pare-feu GAME actif, pare-feu réseau absent" do
    s = OvhFirewall.state(build_fake_ovh_client(transport_with(game_mode: true, edge: nil)), IP)
    s.filters.first.should eq Beryl::Adapter::FirewallFilter.new("mode pare-feu GAME", true, true)
    s.filters.last.present.should be_false
    Beryl::CLI::Firewall.status_text(s).should eq "mode pare-feu GAME actif, pare-feu réseau absent, absorption anti-DDoS au repos"
  end

  it "404 d'OVH : affiché tel quel, jamais lu comme « absent », rien à changer" do
    t = transport_with(game_mode: nil, edge: nil)
    t.stub("GET", /\/ip\/#{BLOCK}\/mitigation$/, status: 404, body: %({"message":"not found"}))
    s = OvhFirewall.state(build_fake_ovh_client(t), IP)
    s.filters.first.present.should be_false
    s.filters.first.error.to_s.should contain "HTTP 404"
    text = Beryl::CLI::Firewall.status_text(s)
    text.should contain "mode pare-feu GAME non lu — OVH API GET /ip/141.94.97.138%2F32/game → HTTP 404"
    text.should contain "pare-feu réseau absent"
    text.should contain "absorption anti-DDoS non lue — OVH API GET /ip/141.94.97.138%2F32/mitigation → HTTP 404"
    Beryl::CLI::Firewall.to_change(s, true).should be_empty
    Beryl::CLI::Firewall.to_change(s, false).should be_empty
  end

  it "off : coupe les seuls filtres présents et actifs" do
    t = transport_with(game_mode: true, edge: true)
    client = build_fake_ovh_client(t)
    s = OvhFirewall.state(client, IP)
    OvhFirewall.set(client, IP, s, false).should eq ["mode pare-feu GAME", "pare-feu réseau"]
    puts_of(t).should eq [
      %(141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":false}),
      %(141.94.97.138%2F32/firewall/141.94.97.138 {"enabled":false}),
    ]
  end

  it "off déjà fait : aucun appel PUT" do
    t = transport_with(game_mode: false, edge: false)
    client = build_fake_ovh_client(t)
    OvhFirewall.set(client, IP, OvhFirewall.state(client, IP), false).should be_empty
    puts_of(t).should be_empty
  end

  it "on : ne crée jamais un pare-feu réseau absent" do
    t = transport_with(game_mode: false, edge: nil)
    client = build_fake_ovh_client(t)
    OvhFirewall.set(client, IP, OvhFirewall.state(client, IP), true).should eq ["mode pare-feu GAME"]
    puts_of(t).should eq [%(141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":true})]
  end

  it "trace (--debug) : chaque requête, puis la réponse brute indentée" do
    t = transport_with(game_mode: false, edge: nil)
    client = build_fake_ovh_client(t)
    io = IO::Memory.new
    OvhFirewall.set(client, IP, OvhFirewall.state(client, IP, io), true, io)
    out = io.to_s
    out.should contain "→ GET /ip/141.94.97.138%2F32/game/141.94.97.138\n{\n  \"firewallModeEnabled\": false,"
    out.should contain "→ GET /ip/141.94.97.138%2F32/firewall\n[]\n"
    out.should contain "→ GET /ip/141.94.97.138%2F32/mitigation\n[]\n"
    out.should contain %(→ PUT /ip/141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":true}\nnull\n)
  end

  it "l'adaptateur trace s'il en a reçu l'ordre, et seulement alors" do
    a = Beryl::Adapter::Ovh.new
    a.client = build_fake_ovh_client(transport_with(game_mode: true, edge: nil))
    a.edge_firewall(IP).filters.first.enabled.should be_true
    io = IO::Memory.new
    a.trace = io
    a.edge_firewall(IP)
    io.to_s.should contain "→ GET /ip/141.94.97.138%2F32/game"
  end

  it "droits de la clé insuffisants : Forbidden" do
    t = FakeOvhTransport.new
    t.stub("GET", /\/ip\//, status: 403, body: %({"message":"This call has not been granted"}))
    a = Beryl::Adapter::Ovh.new
    a.client = build_fake_ovh_client(t)
    expect_raises(Beryl::Adapter::Forbidden, /droits/) { a.guard { a.edge_firewall(IP) } }
  end
end

describe Beryl::CLI::Firewall do
  it "portée : écarte en le disant un serveur sans inventory.ipv4" do
    Beryl::CLI::Firewall.run(CONFIG, ["nu"], fresh: fresh_ovh(fleet_transport)).should eq(Beryl::CLI::Firewall::EXIT_USAGE)
  end

  it "off, essai à blanc : lit l'état, ne change rien" do
    t = fleet_transport
    Beryl::CLI::Firewall.run(CONFIG, ["initech.example", "off"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Firewall::EXIT_OK)
    puts_of(t).should be_empty
  end

  it "off --apply : coupe le filtre présent sur chaque IP de la portée" do
    t = fleet_transport
    Beryl::CLI::Firewall.run(CONFIG, ["initech.example", "off", "--apply"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Firewall::EXIT_OK)
    puts_of(t).sort.should eq [
      %(203.0.113.10%2F32/game/203.0.113.10 {"firewallModeEnabled":false}),
      %(203.0.113.11%2F32/game/203.0.113.11 {"firewallModeEnabled":false}),
    ]
  end

  it "off --apply : coupe aussi le filtre du bloc IPv6, à part de l'IPv4" do
    t = fleet_transport(game_v6: true)
    Beryl::CLI::Firewall.run(CONFIG, ["initech.example", "off", "--apply"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Firewall::EXIT_OK)
    puts_of(t).sort.should eq [
      %(2001:db8:364:3e00::%2F56/game/2001:db8:364:3e00::1 {"firewallModeEnabled":false}),
      %(203.0.113.10%2F32/game/203.0.113.10 {"firewallModeEnabled":false}),
      %(203.0.113.11%2F32/game/203.0.113.11 {"firewallModeEnabled":false}),
    ]
  end

  it "erreur de l'API : signalée par serveur, code 7" do
    t = fleet_transport
    t.stub("GET", /\/ip\/203\.0\.113\.11%2F32\/game$/, status: 403, body: %({"message":"This call has not been granted"}))
    Beryl::CLI::Firewall.run(CONFIG, ["initech.example"], fresh: fresh_ovh(t)).should eq(Beryl::CLI::Firewall::EXIT_API_ERROR)
  end
end
