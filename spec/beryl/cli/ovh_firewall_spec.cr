require "../../spec_helper"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/ovh_firewall"

private IP    = "141.94.97.138"
private BLOCK = "141.94.97.138%2F32"

# IP sous protection GAME (mode pare-feu `game_mode`) ; pare-feu réseau créé
# (`edge`, actif ou non) ou absent (`edge` nil : liste vide).
private def transport_with(game_mode : Bool?, edge : Bool?) : FakeOvhTransport
  t = FakeOvhTransport.new
  if game_mode.nil?
    t.stub("GET", /\/ip\/#{BLOCK}\/game$/, status: 404, body: %({"message":"not found"}))
  else
    t.stub("GET", /\/ip\/#{BLOCK}\/game$/, status: 200, body: %(["#{IP}"]))
    t.stub("GET", /\/ip\/#{BLOCK}\/game\/#{Regex.escape(IP)}$/, status: 200, body: %({"firewallModeEnabled":#{game_mode},"ipOnGame":"#{IP}"}))
  end
  if edge.nil?
    t.stub("GET", /\/ip\/#{BLOCK}\/firewall$/, status: 200, body: "[]")
  else
    t.stub("GET", /\/ip\/#{BLOCK}\/firewall$/, status: 200, body: %(["#{IP}"]))
    t.stub("GET", /\/ip\/#{BLOCK}\/firewall\/#{Regex.escape(IP)}$/, status: 200, body: %({"enabled":#{edge},"ipOnFirewall":"#{IP}"}))
  end
  t.stub("GET", /\/ip\/#{BLOCK}\/mitigation$/, status: 200, body: "[]")
  t.stub("PUT", /\/ip\/#{BLOCK}\/(game|firewall)\/#{Regex.escape(IP)}$/, status: 200, body: "null")
  t
end

private def puts_of(t : FakeOvhTransport) : Array(String)
  t.requests.select(&.method.==("PUT")).map { |r| "#{r.url.split("/ip/").last} #{r.body}" }
end

describe Beryl::CLI::OvhFirewall do
  it "chemins : bloc /32 encodé, puis l'IP" do
    Beryl::CLI::OvhFirewall.game_path(IP).should eq "/ip/141.94.97.138%2F32/game/141.94.97.138"
    Beryl::CLI::OvhFirewall.edge_path(IP).should eq "/ip/141.94.97.138%2F32/firewall/141.94.97.138"
  end

  it "état : mode pare-feu GAME actif, pare-feu réseau absent" do
    t = transport_with(game_mode: true, edge: nil)
    s = Beryl::CLI::OvhFirewall.state(build_fake_ovh_client(t), IP)
    s.game.should eq Beryl::CLI::OvhFirewall::Filter.new(true, true)
    s.edge.present.should be_false
    Beryl::CLI::OvhFirewall.status_text(s).should eq "mode pare-feu GAME actif, pare-feu réseau absent, absorption anti-DDoS au repos"
  end

  it "404 d'OVH : affiché tel quel, jamais lu comme « absent », rien à changer" do
    t = transport_with(game_mode: nil, edge: nil)
    t.stub("GET", /\/ip\/#{BLOCK}\/mitigation$/, status: 404, body: %({"message":"not found"}))
    s = Beryl::CLI::OvhFirewall.state(build_fake_ovh_client(t), IP)
    s.game.present.should be_false
    s.game.error.to_s.should contain "HTTP 404"
    s.mitigation_error.to_s.should contain "HTTP 404"
    text = Beryl::CLI::OvhFirewall.status_text(s)
    text.should contain "mode pare-feu GAME non lu — OVH API GET /ip/141.94.97.138%2F32/game → HTTP 404"
    text.should contain "pare-feu réseau absent"
    text.should contain "absorption anti-DDoS non lue — OVH API GET /ip/141.94.97.138%2F32/mitigation → HTTP 404"
    Beryl::CLI::OvhFirewall.to_change(s, true).should be_empty
    Beryl::CLI::OvhFirewall.to_change(s, false).should be_empty
  end

  it "off : coupe les seuls filtres présents et actifs" do
    t = transport_with(game_mode: true, edge: true)
    client = build_fake_ovh_client(t)
    s = Beryl::CLI::OvhFirewall.state(client, IP)
    Beryl::CLI::OvhFirewall.set(client, IP, s, false).should eq ["mode pare-feu GAME", "pare-feu réseau"]
    puts_of(t).should eq [
      %(141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":false}),
      %(141.94.97.138%2F32/firewall/141.94.97.138 {"enabled":false}),
    ]
  end

  it "off déjà fait : aucun appel PUT" do
    t = transport_with(game_mode: false, edge: false)
    client = build_fake_ovh_client(t)
    s = Beryl::CLI::OvhFirewall.state(client, IP)
    Beryl::CLI::OvhFirewall.set(client, IP, s, false).should be_empty
    puts_of(t).should be_empty
  end

  it "on : ne crée jamais un pare-feu réseau absent" do
    t = transport_with(game_mode: false, edge: nil)
    client = build_fake_ovh_client(t)
    s = Beryl::CLI::OvhFirewall.state(client, IP)
    Beryl::CLI::OvhFirewall.set(client, IP, s, true).should eq ["mode pare-feu GAME"]
    puts_of(t).should eq [%(141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":true})]
  end

  it "--debug : chaque requête, puis la réponse brute indentée ou l'erreur d'OVH" do
    t = transport_with(game_mode: false, edge: nil)
    client = build_fake_ovh_client(t)
    io = IO::Memory.new
    Beryl::CLI::OvhFirewall.trace = io
    begin
      s = Beryl::CLI::OvhFirewall.state(client, IP)
      Beryl::CLI::OvhFirewall.set(client, IP, s, true)
    ensure
      Beryl::CLI::OvhFirewall.trace = nil
    end
    out = io.to_s
    out.should contain "→ GET /ip/141.94.97.138%2F32/game/141.94.97.138\n{\n  \"firewallModeEnabled\": false,"
    out.should contain "→ GET /ip/141.94.97.138%2F32/firewall\n[]\n"
    out.should contain "→ GET /ip/141.94.97.138%2F32/mitigation\n[]\n"
    out.should contain %(→ PUT /ip/141.94.97.138%2F32/game/141.94.97.138 {"firewallModeEnabled":true}\nnull\n)
  end

  it "sans --debug : aucune trace" do
    t = transport_with(game_mode: true, edge: nil)
    Beryl::CLI::OvhFirewall.state(build_fake_ovh_client(t), IP).game.enabled.should be_true
  end
end
