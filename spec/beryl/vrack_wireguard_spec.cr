require "../spec_helper"
require "../../src/beryl/vrack_wireguard"

private def member(name : String, ip : String, public_ip : String? = "203.0.113.1", key : String? = "clé-#{name}=", port = "51820")
  Beryl::VrackWireguard::Member.new(name, ip, public_ip, key, port)
end

describe Beryl::VrackWireguard do
  describe ".peers_conf" do
    it "un bloc [Peer] par AUTRE membre, adresse en /32, IP publique et port" do
      members = [member("han", "10.42.0.2", "203.0.113.2"), member("too", "10.42.0.1", "203.0.113.1", port: "51821")]
      Beryl::VrackWireguard.peers_conf(members, "han").should eq <<-CONF
        # too
        [Peer]
        PublicKey = clé-too=
        AllowedIPs = 10.42.0.1/32
        Endpoint = 203.0.113.1:51821
        PersistentKeepalive = 25
        CONF
    end

    it "blocs séparés par une ligne vide" do
      members = [member("a", "10.42.0.1"), member("b", "10.42.0.2"), member("c", "10.42.0.3")]
      Beryl::VrackWireguard.peers_conf(members, "a").split("\n\n").size.should eq 2
    end

    it "pair sans clé publique ou sans IP publique : absent" do
      members = [member("a", "10.42.0.1"), member("b", "10.42.0.2", key: nil), member("c", "10.42.0.3", public_ip: nil)]
      Beryl::VrackWireguard.peers_conf(members, "a").should eq ""
    end
  end

  describe ".peer_ips" do
    it "liste pf des IP publiques des autres membres" do
      members = [member("a", "10.42.0.1", "203.0.113.1"), member("b", "10.42.0.2", "203.0.113.2"), member("c", "10.42.0.3", "203.0.113.3")]
      Beryl::VrackWireguard.peer_ips(members, "a").should eq "{ 203.0.113.2 203.0.113.3 }"
    end

    it "aucun autre membre : adresse qui ne laisse rien passer" do
      Beryl::VrackWireguard.peer_ips([member("a", "10.42.0.1")], "a").should eq Beryl::VrackWireguard::NO_PEER
    end
  end

  describe ".missing_keys" do
    it "les autres membres sans clé publique" do
      members = [member("a", "10.42.0.1", key: nil), member("b", "10.42.0.2", key: nil), member("c", "10.42.0.3")]
      Beryl::VrackWireguard.missing_keys(members, "a").should eq ["b"]
    end
  end

  describe ".prefix_length" do
    it "longueur du préfixe CIDR" do
      Beryl::VrackWireguard.prefix_length("10.42.0.0/24").should eq "24"
    end

    it "absent ou invalide : nil" do
      Beryl::VrackWireguard.prefix_length(nil).should be_nil
      Beryl::VrackWireguard.prefix_length("10.42.0.0").should be_nil
      Beryl::VrackWireguard.prefix_length("10.42.0.0/40").should be_nil
    end
  end
end
