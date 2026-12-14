require "../../spec_helper"
require "file_utils"
require "../../support/fake_scaleway_transport"
require "../../../src/beryl/cli/scaleway_reinstall"

# `beryl scaleway-reinstall` et les verbes d'installation de l'adaptateur
# Scaleway, sur un faux transport.

private UUID = "11111111-2222-3333-4444-555555555555"
private KEY  = "ssh-ed25519 LOCALKEY admin@initech.example"

private def scw_server_json(status : String = "ready") : String
  %({"id":"#{UUID}","status":"#{status}","name":"srv1","offer_name":"EM-A115X","zone":"fr-par-2",) +
    %("install":{"status":"to_install","ssh_key_ids":[]},) +
    %("ips":[{"id":"ip-1","address":"192.0.2.30","version":"IPv4"}]})
end

# Scaleway factice : serveur, images de la zone, deux clés de projet (dont
# la clé locale si `with_local`), installation acceptée.
private def scw_transport(with_local : Bool = true) : FakeScalewayTransport
  t = FakeScalewayTransport.new
  t.stub("GET", /\/servers\/#{UUID}$/, 200, scw_server_json)
  t.stub("GET", /\/zones\/fr-par-2\/os$/, 200,
    %({"os":[{"id":"os-d12","name":"Debian","version":"12 (Bookworm)"},{"id":"os-d13","name":"Debian","version":"13"},) +
    %({"id":"os-u24","name":"Ubuntu","version":"24.04 LTS"}]}))
  local = with_local ? %(,{"id":"k-2","name":"admin","public_key":"#{KEY}"}) : ""
  t.stub("GET", /\/ssh-keys/, 200, %({"ssh_keys":[{"id":"k-1","name":"ops","public_key":"ssh-ed25519 OPSKEY ops"}#{local}]}))
  t.stub("POST", /\/servers\/#{UUID}\/install$/, 200, scw_server_json("installing"))
  t
end

private def scw_fresh(t : FakeScalewayTransport, project : Bool = true) : Beryl::CLI::AdapterScope::Fresh
  ->(_registered : Beryl::Adapter::Abstract) do
    a = Beryl::Adapter::Scaleway.new
    a.client = project ? build_fake_scaleway_client(t) : ScalewayApi::Client.new(secret_key: "x", transport: t)
    a.as(Beryl::Adapter::Abstract)
  end
end

# Configuration jetable : `srv1` (Scaleway, avec sa clé locale), `garde`
# (protégé).
private def with_scw_config(&)
  root = File.join(Dir.tempdir, "beryl-scw-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "id_admin.pub"), "#{KEY}\n")
  File.write(File.join(root, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - #{KEY}\n")
  scw = "provider: scaleway\nidentity_file: #{File.join(root, "id_admin")}\nscaleway:\n  server_id: #{UUID}\n  zone: fr-par-2\n"
  File.write(File.join(dom, "srv1.host.yml"), scw)
  File.write(File.join(dom, "garde.host.yml"), scw + "protected: true\n")
  begin
    yield root
  ensure
    FileUtils.rm_rf(root)
  end
end

private def posts(t : FakeScalewayTransport) : Array(FakeScalewayTransport::Request)
  t.requests.select(&.method.==("POST"))
end

describe Beryl::Adapter::Scaleway do
  ref = Beryl::Adapter::ServerRef.new("scaleway", UUID, "fr-par-2")

  it "nom court d'une image : nom et version en minuscules" do
    Beryl::Adapter::Scaleway.image_slug("Debian", "12 (Bookworm)").should eq "debian_12_bookworm"
    Beryl::Adapter::Scaleway.image_slug("Ubuntu", "24.04 LTS").should eq "ubuntu_24.04_lts"
    Beryl::Adapter::Scaleway.image_slug("Rocky", nil).should eq "rocky"
  end

  it "images de la zone ; installation avec TOUTES les clés du projet" do
    t = scw_transport
    a = scw_fresh(t).call(Beryl::Adapter::Scaleway.new).as(Beryl::Adapter::Scaleway)
    a.os_images(ref).should eq ["debian_12_bookworm", "debian_13", "ubuntu_24.04_lts"]
    task = a.os_install!(ref, Beryl::Adapter::OsInstall.new("debian_13", "srv1", KEY))
    task.context.should eq "ready"
    body = JSON.parse(posts(t).first.body)
    body["os_id"].should eq "os-d13"
    body["hostname"].should eq "srv1"
    body["ssh_key_ids"].as_a.map(&.as_s).should eq ["k-1", "k-2"]
    a.os_install_progress(ref).should eq [{"installation Scaleway", "to_install"}]
  end

  it "refus : image inconnue, disques demandés, clé locale hors projet, pas de projet" do
    t = scw_transport(with_local: false)
    a = scw_fresh(t).call(Beryl::Adapter::Scaleway.new).as(Beryl::Adapter::Scaleway)
    expect_raises(Beryl::Adapter::Refused, "inconnue") { a.os_install!(ref, Beryl::Adapter::OsInstall.new("debian_99", "srv1", "")) }
    expect_raises(Beryl::Adapter::Refused, "admin@initech.example") { a.os_install_plan(ref, Beryl::Adapter::OsInstall.new("debian_13", "srv1", KEY)) }
    pool = Beryl::Config::Pool.new(name: "zroot", boot: true, raid: 1, disks: ["/dev/sda", "/dev/sdb"])
    expect_raises(Beryl::Adapter::Refused, "disques") { a.os_install_plan(ref, Beryl::Adapter::OsInstall.new("debian_13", "srv1", "", [pool])) }
    b = scw_fresh(t, project: false).call(Beryl::Adapter::Scaleway.new).as(Beryl::Adapter::Scaleway)
    expect_raises(Beryl::Adapter::Refused, "SCW_DEFAULT_PROJECT_ID") { b.os_install_plan(ref, Beryl::Adapter::OsInstall.new("debian_13", "srv1", "")) }
    posts(t).should be_empty
  end
end

describe Beryl::CLI::ScalewayReinstall do
  it "image : la plus récente du préfixe, sinon Debian, sinon Ubuntu" do
    images = ["debian_12_bookworm", "debian_13", "ubuntu_24.04_lts"]
    Beryl::CLI::ScalewayReinstall.pick_image(images, nil).should eq "debian_13"
    Beryl::CLI::ScalewayReinstall.pick_image(images, "Ubuntu").should eq "ubuntu_24.04_lts"
    Beryl::CLI::ScalewayReinstall.pick_image(["ubuntu_22.04"], nil).should eq "ubuntu_22.04"
    Beryl::CLI::ScalewayReinstall.pick_image(images, "rocky").should be_nil
  end

  it "essai à blanc : plan, rien n'est envoyé" do
    t = scw_transport
    with_scw_config do |root|
      Beryl::CLI::ScalewayReinstall.run(root, ["srv1"], fresh: scw_fresh(t)).should eq Beryl::CLI::ScalewayReinstall::EXIT_OK
    end
    posts(t).should be_empty
  end

  it "--apply sans REINSTALL : abandon ; avec : installation lancée" do
    t = scw_transport
    with_scw_config do |root|
      Beryl::CLI::ScalewayReinstall.run(root, ["srv1", "--apply"], IO::Memory.new("non\n"), scw_fresh(t)).should eq Beryl::CLI::ScalewayReinstall::EXIT_ABORTED
      posts(t).should be_empty
      Beryl::CLI::ScalewayReinstall.run(root, ["srv1", "--apply"], IO::Memory.new("REINSTALL\n"), scw_fresh(t)).should eq Beryl::CLI::ScalewayReinstall::EXIT_OK
    end
    JSON.parse(posts(t).first.body)["os_id"].should eq "os-d13"
  end

  it "<société>/<UUID> sans fiche : zone et IP lues chez Scaleway" do
    t = scw_transport
    with_scw_config do |root|
      File.delete(File.join(root, "initech", "initech.example", "srv1.host.yml"))
      File.delete(File.join(root, "initech", "initech.example", "garde.host.yml"))
      Beryl::CLI::ScalewayReinstall.run(root, ["initech/#{UUID}", "--apply", "--os-prefix=ubuntu"], IO::Memory.new("REINSTALL\n"), scw_fresh(t)).should eq Beryl::CLI::ScalewayReinstall::EXIT_OK
    end
    JSON.parse(posts(t).first.body)["os_id"].should eq "os-u24"
  end

  it "jamais un serveur protégé" do
    t = scw_transport
    with_scw_config do |root|
      Beryl::CLI::ScalewayReinstall.run(root, ["garde", "--apply"], IO::Memory.new("REINSTALL\n"), scw_fresh(t)).should eq Beryl::CLI::ScalewayReinstall::EXIT_USAGE
    end
    posts(t).should be_empty
  end
end
