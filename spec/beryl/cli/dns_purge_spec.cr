require "../../spec_helper"
require "../../../src/beryl/cli/dns_purge"

private alias P = Beryl::CLI::DnsPurge

private def rec(id : Int64, sub : String, type : String, target : String, zone : String = "initech.example") : P::Rec
  P::Rec.new(id: id, zone: zone, sub: sub, type: type, target: target)
end

private TARGETS = P::Targets.new(
  ips: {"141.94.96.82" => "adi", "2001:41d0:403:4752::1" => "adi"},
  names: {"adi.initech.example" => "adi", "ns31430756.ip-141-94-96.eu" => "adi"},
)

describe Beryl::CLI::DnsPurge do
  it "A et AAAA vers les IP d'un serveur rendu, IPv6 en forme longue comprise" do
    records = [
      rec(1, "adi", "A", "141.94.96.82"),
      rec(2, "adi", "AAAA", "2001:41d0:0403:4752:0000:0000:0000:0001"),
      rec(3, "ah", "A", "51.75.1.2"),
    ]
    P.select_doomed(records, TARGETS).map(&.[0].id).should eq [1_i64, 2_i64]
  end

  it "CNAME vers le serveur, ou vers un nom supprimé (absolu ou relatif à la zone)" do
    records = [
      rec(1, "client-a", "A", "141.94.96.82"),
      rec(2, "www.client-a", "CNAME", "client-a"),
      rec(3, "perfone", "CNAME", "adi.initech.example."),
      rec(4, "ovh", "CNAME", "ns31430756.ip-141-94-96.eu."),
      rec(5, "garde", "CNAME", "ah.initech.example."),
    ]
    P.select_doomed(records, TARGETS).map(&.[0].id).should eq [1_i64, 2_i64, 3_i64, 4_i64]
  end

  it "une autre zone (autre TLD) : CNAME relatif complété par CETTE zone" do
    r = rec(1, "www", "CNAME", "adi", zone: "initech.test")
    P.cname_target(r).should eq "adi.initech.test"
    P.select_doomed([r], TARGETS).should be_empty
  end

  it "--name : supprime le nom quelle que soit sa cible, et un CNAME vers lui" do
    named = P::Targets.new(ips: TARGETS.ips, names: TARGETS.names, named: ["amersport"])
    records = [
      rec(1, "amersport", "CNAME", "amersports.initech.example.", zone: "initech.test"),
      rec(2, "www.amersport", "CNAME", "amersport.initech.test.", zone: "initech.test"),
      rec(3, "amersports", "CNAME", "ga.initech.example.", zone: "initech.test"),
    ]
    P.select_doomed(records, named).map { |r, why| {r.id, why} }.should eq [{1_i64, "nommé par --name"}, {2_i64, "nom de amersport.initech.test"}]
  end

  it "--name : un nom complet ne vise que sa zone" do
    named = P::Targets.new(ips: TARGETS.ips, names: TARGETS.names, named: ["amersport.initech.test"])
    P.select_doomed([rec(1, "amersport", "CNAME", "x.", zone: "initech.example")], named).should be_empty
    P.select_doomed([rec(1, "amersport", "CNAME", "x.", zone: "initech.test")], named).size.should eq 1
  end

  it "raison affichée : le serveur désigné" do
    P.select_doomed([rec(1, "adi", "A", "141.94.96.82")], TARGETS).first[1].should eq "IP de adi"
  end
end
