require "../spec_helper"
require "../../src/beryl/vrack_zone"

private def peer(name : String, ip : String, bastion = false)
  Beryl::VrackZone::Peer.new(name, ip, bastion)
end

describe Beryl::VrackZone do
  describe ".local_data" do
    it "A + PTR par host, dans l'ordre reçu" do
      data = Beryl::VrackZone.local_data([peer("pkg", "192.168.42.1"), peer("zgra", "192.168.42.10", true)], "vrack.internal")
      data.should eq <<-DATA.rstrip
            local-data: "pkg.vrack.internal. IN A 192.168.42.1"
            local-data-ptr: "192.168.42.1 pkg.vrack.internal."
            local-data: "zgra.vrack.internal. IN A 192.168.42.10"
            local-data-ptr: "192.168.42.10 zgra.vrack.internal."
            local-data: "bastions.vrack.internal. IN A 192.168.42.10"
        DATA
    end

    it "nom de service `bastions` : un A par bastion, sans PTR" do
      data = Beryl::VrackZone.local_data([peer("pkg", "192.168.42.1"), peer("zgra", "192.168.42.10", true), peer("zrbx", "192.168.42.20", true)], "vrack.internal")
      data.lines.select(&.includes?("bastions.")).should eq [
        "    local-data: \"bastions.vrack.internal. IN A 192.168.42.10\"",
        "    local-data: \"bastions.vrack.internal. IN A 192.168.42.20\"",
      ]
    end

    it "aucun bastion : pas de nom de service" do
      Beryl::VrackZone.local_data([peer("pkg", "192.168.42.1")], "vrack.internal").should_not contain("bastions.")
    end

    it "aucun host : vide" do
      Beryl::VrackZone.local_data([] of Beryl::VrackZone::Peer, "vrack.internal").should eq ""
    end
  end

  describe ".stub_addrs" do
    it "les bastions seulement" do
      Beryl::VrackZone.stub_addrs([peer("pkg", "192.168.42.1"), peer("zgra", "192.168.42.10", true), peer("zrbx", "192.168.42.20", true)])
        .should eq "    stub-addr: 192.168.42.10\n    stub-addr: 192.168.42.20"
    end
  end

  describe ".reverse_zone" do
    it "réseaux découpés à l'octet" do
      Beryl::VrackZone.reverse_zone("192.168.42.0/24").should eq "42.168.192.in-addr.arpa"
      Beryl::VrackZone.reverse_zone("10.20.0.0/16").should eq "20.10.in-addr.arpa"
      Beryl::VrackZone.reverse_zone("10.0.0.0/8").should eq "10.in-addr.arpa"
    end

    it "autre masque ou absent : nil" do
      Beryl::VrackZone.reverse_zone("192.168.42.0/25").should be_nil
      Beryl::VrackZone.reverse_zone(nil).should be_nil
    end
  end
end

private def aliased(name : String, ip : String, aliases : Array(String), bastion = false)
  Beryl::VrackZone::Peer.new(name, ip, bastion, aliases)
end

describe "Beryl::VrackZone (alias de service)" do
  it "local_data : alias en A seul (pas de PTR), après les hosts, avant `bastions`" do
    data = Beryl::VrackZone.local_data([aliased("bob", "192.168.42.1", ["pkg"]), peer("zgra", "192.168.42.10", true)], "vrack.internal")
    data.should eq <<-DATA.rstrip
          local-data: "bob.vrack.internal. IN A 192.168.42.1"
          local-data-ptr: "192.168.42.1 bob.vrack.internal."
          local-data: "zgra.vrack.internal. IN A 192.168.42.10"
          local-data-ptr: "192.168.42.10 zgra.vrack.internal."
          local-data: "pkg.vrack.internal. IN A 192.168.42.1"
          local-data: "bastions.vrack.internal. IN A 192.168.42.10"
      DATA
  end

  it "local_data : alias égal au nom du host ignoré (déclaré avant un renommage)" do
    data = Beryl::VrackZone.local_data([aliased("pkg", "192.168.42.1", ["pkg"])], "vrack.internal")
    data.lines.count(&.includes?("pkg.vrack.internal. IN A")).should eq 1
  end

  it "check_aliases! : accepte des alias distincts, et l'alias égal à son propre nom" do
    Beryl::VrackZone.check_aliases!([aliased("bob", "192.168.42.1", ["pkg", "gems"]), aliased("pkg2", "192.168.42.2", ["pkg2"])])
  end

  it "check_aliases! : refuse le nom d'un autre host, un alias en double, `bastions`, un format invalide — tout d'un coup" do
    peers = [
      aliased("bob", "192.168.42.1", ["zgra", "pkg", "bastions", "Pkg.x"]),
      aliased("zgra", "192.168.42.10", ["pkg"], true),
    ]
    ex = expect_raises(Beryl::VrackZone::InvalidAlias) { Beryl::VrackZone.check_aliases!(peers) }
    msg = ex.message.not_nil!
    msg.should contain("bob : alias vRack « zgra » déjà pris par zgra")
    msg.should contain("zgra : alias vRack « pkg » déjà pris par bob")
    msg.should contain("bob : alias vRack « bastions » réservé")
    msg.should contain("bob : alias vRack « Pkg.x » invalide")
  end
end
