require "../../spec_helper"
require "file_utils"
require "../../support/fake_ovh_transport"
require "../../../src/beryl/cli/vps_rescue"

# Configuration jetable : un VPS OVH (`kind: vps`) et sa clé locale
# (fichier privé factice + `.pub`), désignée par `identity_file`.
private def with_vps(&)
  root = File.join(Dir.tempdir, "beryl-vps-rescue-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  key = File.join(root, "id_vps")
  File.write(key, "factice")
  File.write("#{key}.pub", "ssh-ed25519 AAAA vps@initech.example\n")
  File.write(File.join(root, "initech", "initech.example.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "vpsbox.host.yml"), <<-YAML)
    freebsd:
    identity_file: #{key}
    kind: vps
    ovh:
      service_name: vps-0000.vps.ovh.ca
    provider: ovh
    rescue_ssh_host: 192.0.2.10
    YAML
  begin
    yield Beryl::Config::Root.load(root).resolve("vpsbox"), "#{key}.pub"
  ensure
    FileUtils.rm_rf(root)
  end
end

# Transport dont `GET /vps/{service}` déroule une suite d'états (le dernier
# se répète) : le faux transport commun renvoie toujours la même réponse.
private class StatesTransport < FakeOvhTransport
  def initialize(@states : Array(String))
  end

  def request(method, url, headers, body) : {Int32, String}
    # Le courriel de rescue n'existe qu'une fois le rescue demandé.
    if url.ends_with?("/email/history") && @states.first == "running"
      requests << Request.new(method: method, url: url, headers: headers, body: body)
      return {200, "[]"}
    end
    return super unless method == "GET" && URI.parse(url).path.ends_with?("/vps/vps-0000.vps.ovh.ca")
    requests << Request.new(method: method, url: url, headers: headers, body: body)
    state = @states.size > 1 ? @states.shift : @states.first
    {200, %({"state":"#{state}"})}
  end
end

# Courriel d'OVH et son secret.
private def stub_rescue_mail(transport : FakeOvhTransport) : Nil
  transport.stub("GET", /\/email\/history$/, status: 200, body: "[5]")
  transport.stub("GET", /\/email\/history\/5$/, status: 200, body: {
    "body"    => "https://www.ovh.com/secret?id=abcdef0123456789",
    "date"    => "2026-12-10T07:00:00+01:00",
    "subject" => "[vps-0000.vps.ovh.ca] Redémarrage en mode rescue [xx1-ovh]",
  }.to_json)
  transport.stub("POST", /\/secret\/retrieve$/, status: 200, body: %({"secret":"s3cr3t"}))
end

private class Recorder
  getter logs = [] of String
  getter passwords = [] of String
  getter pushed = [] of String
  property key_checks = [] of Bool

  def log : Beryl::CLI::VpsRescue::Logger
    ->(message : String) { @logs << message; nil }
  end

  def key_works : Beryl::CLI::VpsRescue::KeyCheck
    ->(_host : Beryl::Config::ResolvedHost) { @key_checks.shift? || false }
  end

  def key_pusher : Beryl::CLI::VpsRescue::KeyPusher
    ->(_host : Beryl::Config::ResolvedHost, pub : String, password : String) { @passwords << password; @pushed << pub; true }
  end
end

private def flow(host, transport, recorder, ssh_ok = true) : Beryl::CLI::VpsRescue
  Beryl::CLI::VpsRescue.new(
    host: host,
    provider: Beryl::Providers::Ovh.new(build_fake_ovh_client(transport)),
    log: recorder.log,
    ssh_waiter: ->(_h : String, _p : Int32, _t : Time::Span) { ssh_ok },
    key_works: recorder.key_works,
    key_pusher: recorder.key_pusher,
    sleeper: ->(_span : Time::Span) { nil },
  )
end

private def requests(transport : FakeOvhTransport) : Array(String)
  transport.requests.reject(&.url.includes?("auth/time")).map { |r| "#{r.method} #{URI.parse(r.url).path}" }
end

describe Beryl::CLI::VpsRescue do
  it "passe le VPS en rescue, redémarre, attend l'état « rescued » puis pose la clé" do
    with_vps do |host, pub|
      transport = StatesTransport.new(%w[running running rescued])
      transport.stub("PUT", /\/vps\/vps-0000\.vps\.ovh\.ca$/, status: 200, body: "null")
      transport.stub("GET", /\/vps\/vps-0000\.vps\.ovh\.ca\/tasks/, status: 200, body: "[]")
      transport.stub("POST", /\/reboot$/, status: 200, body: %({"id":42,"state":"todo"}))
      stub_rescue_mail(transport)
      recorder = Recorder.new
      recorder.key_checks = [false, true]

      flow(host, transport, recorder).run(wait: true, timeout: 1.second)

      put = transport.requests.find! { |r| r.method == "PUT" }
      JSON.parse(put.body)["netbootMode"].should eq("rescue")
      requests(transport).should contain("POST /1.0/vps/vps-0000.vps.ovh.ca/reboot")
      recorder.pushed.should eq([pub])
      recorder.passwords.should eq(["s3cr3t"])
      recorder.logs.join.should_not contain("s3cr3t")
      recorder.logs.last.should contain("clé posée")
    end
  end

  it "ne redémarre pas une seconde fois si OVH a déjà lancé le redémarrage" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[running rescued])
      stub_rescue_mail(transport)
      transport.stub("PUT", /\/vps\/vps-0000\.vps\.ovh\.ca$/, status: 200, body: "null")
      transport.stub("GET", /\/vps\/vps-0000\.vps\.ovh\.ca\/tasks/, status: 200, body: "[7]")
      recorder = Recorder.new
      recorder.key_checks = [true]

      flow(host, transport, recorder).run(wait: true, timeout: 1.second)

      requests(transport).none?(&.ends_with?("/reboot")).should be_true
      recorder.pushed.should be_empty
    end
  end

  it "déjà en rescue : ni changement de mode ni redémarrage, seulement la clé" do
    with_vps do |host, pub|
      transport = StatesTransport.new(%w[rescued])
      stub_rescue_mail(transport)
      recorder = Recorder.new
      recorder.key_checks = [false, true]

      flow(host, transport, recorder).run(wait: true, timeout: 1.second)

      requests(transport).none?(&.starts_with?("PUT")).should be_true
      requests(transport).none?(&.ends_with?("/reboot")).should be_true
      recorder.pushed.should eq([pub])
    end
  end

  it "échoue si la clé posée ne permet toujours pas d'entrer" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[rescued])
      stub_rescue_mail(transport)
      recorder = Recorder.new
      recorder.key_checks = [false, false]

      expect_raises(Beryl::CLI::VpsRescue::Failed, /toujours pas par clé/) do
        flow(host, transport, recorder).run(wait: true, timeout: 1.second)
      end
    end
  end

  it "échoue si le port SSH ne répond pas" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[rescued])
      recorder = Recorder.new

      expect_raises(Beryl::CLI::VpsRescue::Failed, /timeout SSH/) do
        flow(host, transport, recorder, ssh_ok: false).run(wait: true, timeout: 1.second)
      end
      recorder.pushed.should be_empty
    end
  end

  it "courriels illisibles par la clé d'API : échoue avant tout redémarrage" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[stopped])
      transport.stub("GET", /\/email\/history$/, status: 403, body: "{}")

      expect_raises(Beryl::CLI::VpsRescue::Failed, /regen-credentials/) do
        flow(host, transport, Recorder.new).run(wait: true, timeout: 1.second)
      end
      requests(transport).none?(&.starts_with?("PUT")).should be_true
    end
  end

  it "échoue si le courriel n'arrive pas avant le timeout" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[rescued])
      transport.stub("GET", /\/email\/history$/, status: 200, body: "[]")

      expect_raises(Beryl::CLI::VpsRescue::Failed, /pas de courriel/) do
        flow(host, transport, Recorder.new).run(wait: true, timeout: 50.milliseconds)
      end
    end
  end

  it "--no-wait : demande le rescue sans attendre ni poser la clé" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[running])
      transport.stub("PUT", /\/vps\/vps-0000\.vps\.ovh\.ca$/, status: 200, body: "null")
      transport.stub("GET", /\/vps\/vps-0000\.vps\.ovh\.ca\/tasks/, status: 200, body: "[]")
      transport.stub("POST", /\/reboot$/, status: 200, body: %({"id":42}))
      recorder = Recorder.new

      flow(host, transport, recorder).run(wait: false, timeout: 1.second)

      requests(transport).should contain("POST /1.0/vps/vps-0000.vps.ovh.ca/reboot")
      recorder.pushed.should be_empty
    end
  end

  it "essai à blanc : aucun appel à l'API" do
    with_vps do |host, _pub|
      transport = StatesTransport.new(%w[running])
      recorder = Recorder.new

      flow(host, transport, recorder).dry_run(wait: true, timeout: 1.second)

      requests(transport).should be_empty
      recorder.logs.first.should contain("netbootMode=rescue")
    end
  end
end

describe "Beryl::CLI::VpsRescue.public_key_candidates" do
  it "essaie la convention beryl `x.key` → `x.pub` avant `x.key.pub`" do
    Beryl::CLI::VpsRescue.public_key_candidates("/k/pne.example.key")
      .should eq(["/k/pne.example.pub", "/k/pne.example.key.pub"])
  end

  it "suffixe `.pub` pour une clé OpenSSH" do
    Beryl::CLI::VpsRescue.public_key_candidates("/k/id_ed25519").should eq(["/k/id_ed25519.pub"])
  end
end

describe "Beryl::CLI::VpsRescue.with_askpass" do
  it "répond le mot de passe tel quel, sans l'écrire dans le script, puis l'efface" do
    password = %q(a$b"c'd\e %s)
    script = Beryl::CLI::VpsRescue.with_askpass(password) do |env|
      path = env["SSH_ASKPASS"]
      output = IO::Memory.new
      Process.run(path, env: env, output: output)
      output.to_s.should eq("#{password}\n")
      File.read(path).should_not contain(password)
      path
    end
    File.exists?(script).should be_false
  end
end
