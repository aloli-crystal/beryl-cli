require "../../spec_helper"
require "option_parser"
require "../../../src/beryl/cli/scope"

private FAN_FIXTURE = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "scope-groups"))

# Lance `fan_out` en capturant les arguments de chaque rejeu.
private def fan(args : Array(String), positional : Array(String)) : {Int32?, Array(Array(String))}
  calls = [] of Array(String)
  code = Beryl::CLI::Scope.fan_out("test", FAN_FIXTURE, args, positional) { |a| calls << a; 0 }
  {code, calls}
end

describe Beryl::CLI::Scope do
  describe ".join_list" do
    it "recolle `ah, be, ga` coupé par le shell" do
      Beryl::CLI::Scope.join_list(["ah,", "be,", "ga", "--x"]).should eq(["ah,be,ga", "--x"])
      Beryl::CLI::Scope.join_list(["ah", ",be"]).should eq(["ah,be"])
      Beryl::CLI::Scope.join_list(["loulou", "recette"]).should eq(["loulou", "recette"])
      Beryl::CLI::Scope.join_list([] of String).should be_empty
    end

    it "recolle aussi la liste qui suit la portée" do
      Beryl::CLI::Scope.join_list(["a,", "b", "x,", "y"]).should eq(["a,b", "x,y"])
    end
  end

  describe ".args" do
    it "portée puis UNE liste d'éléments, chacune à virgules" do
      Beryl::CLI::Scope.args("t", ["a,", "b", "x,y"], "paquets").should eq({"a,b", ["x", "y"]})
      Beryl::CLI::Scope.args("t", ["a"], "paquets").should eq({"a", [] of String})
      Beryl::CLI::Scope.args("t", [] of String).should eq({nil, [] of String})
    end

    it "argument en trop (virgule oubliée) : refus, jamais ignoré" do
      Beryl::CLI::Scope.args("t", ["a", "b", "x"], "paquets").should be_nil
      Beryl::CLI::Scope.args("t", ["a", "b"]).should be_nil
    end
  end

  describe ".hosts" do
    it "chaque élément doit donner au moins un serveur retenu" do
      root = Beryl::Config::Root.load(FAN_FIXTURE)
      Beryl::CLI::Scope.hosts("t", root, "db01,web") { true }.try(&.map(&.short_name).sort).should eq(%w[db01 rails01 rails02])
      Beryl::CLI::Scope.hosts("t", root, "db01,inconnu") { true }.should be_nil
      Beryl::CLI::Scope.hosts("t", root, "db01,web") { |h| h.short_name != "db01" }.should be_nil
    end
  end

  describe ".without_scope" do
    it "retire les morceaux de la portée, garde les options" do
      Beryl::CLI::Scope.without_scope(["ah,", "--apply", "be"], 2, ["ah,", "be"]).should eq(["--apply"])
    end
  end

  describe ".fan_out" do
    it "un seul serveur : nil, la commande suit son cours" do
      fan(["db01"], ["db01"])[0].should be_nil
    end

    it "un groupe : rejouée pour chaque serveur, options gardées" do
      code, calls = fan(["web", "--apply"], ["web"])
      code.should eq 0
      calls.size.should eq 2
      calls.each { |c| c.first.should eq "--apply" }
      calls.map(&.last.split('/').last).should eq(%w[rails01 rails02])
    end

    it "une liste avec espaces : recollée puis rejouée" do
      code, calls = fan(["rails02,", "db01"], ["rails02,", "db01"])
      code.should eq 0
      calls.map(&.last.split('/').last).should eq(%w[rails02 db01])
    end

    it "élément inconnu dans une liste : erreur, rien n'est lancé" do
      code, calls = fan(["db01,zgar"], ["db01,zgar"])
      code.should eq 1
      calls.should be_empty
    end

    it "garde les options déjà analysées : la copie prise AVANT `parse` les contient" do
      args = ["web", "--apply"]
      positional = [] of String
      all_args = args.dup
      OptionParser.new { |op| op.on("--apply", "") { }; op.unknown_args { |r, _| positional = r } }.parse(args)
      args.should eq(["web"]) # parse a retiré --apply : c'est pourquoi on passe la copie
      calls = [] of Array(String)
      Beryl::CLI::Scope.fan_out("test", FAN_FIXTURE, all_args, positional) { |x| calls << x; 0 }
      calls.all?(&.includes?("--apply")).should be_true
    end

    it "fresh_only (wipe, bootstrap) : groupe de serveurs neufs accepté" do
      calls = [] of Array(String)
      code = Beryl::CLI::Scope.fan_out("wipe", FAN_FIXTURE, ["neufs"], ["neufs"], fresh_only: true) { |x| calls << x; 0 }
      code.should eq 0
      calls.map(&.last.split('/').last).should eq(%w[new01 new02])
    end

    it "fresh_only : un serveur installé dans la portée → tout est refusé" do
      calls = [] of Array(String)
      code = Beryl::CLI::Scope.fan_out("wipe", FAN_FIXTURE, ["neufs,db01"], ["neufs,db01"], fresh_only: true) { |x| calls << x; 0 }
      code.should eq 1
      calls.should be_empty
      Beryl::CLI::Scope.fan_out("wipe", FAN_FIXTURE, ["web"], ["web"], fresh_only: true) { |_| 0 }.should eq 1
    end

    it "fresh_only : le refus nomme la ligne à ajouter et la fiche de chaque serveur installé" do
      root = Beryl::Config::Root.load(FAN_FIXTURE)
      installed = Beryl::CLI::Info.scoped_hosts(root, "web").select(&.installed?)
      hint = Beryl::CLI::Scope.fresh_only_hint("wipe", installed)
      hint.should contain "`installed: false`"
      installed.each { |h| hint.should contain h.node.source_path }
      hint.should contain File.join(File.dirname(installed.first.node.source_path), "_defaults.yml")
    end

    it "fresh_only : un serveur installé nommé seul reste possible" do
      Beryl::CLI::Scope.fan_out("wipe", FAN_FIXTURE, ["db01"], ["db01"], fresh_only: true) { |_| 0 }.should be_nil
    end

    it "code du premier échec" do
      calls = 0
      code = Beryl::CLI::Scope.fan_out("test", FAN_FIXTURE, ["web"], ["web"]) { |_| calls += 1; calls == 2 ? 5 : 0 }
      code.should eq 5
    end

    it "avertissements d'un serveur repris au résumé, sans faire échouer" do
      calls = 0
      code = Beryl::CLI::Scope.fan_out("test", FAN_FIXTURE, ["web"], ["web"]) do |_|
        calls += 1
        Beryl::CLI::Scope.warn("reverse IPv6") if calls == 2
        0
      end
      code.should eq 0
    end
  end

  describe ".fanning?" do
    it "vrai pendant le rejeu d'une portée, faux ensuite" do
      seen = [] of Bool
      Beryl::CLI::Scope.fan_out("test", FAN_FIXTURE, ["web"], ["web"]) { |_| seen << Beryl::CLI::Scope.fanning?; 0 }
      seen.should eq [true, true]
      Beryl::CLI::Scope.fanning?.should be_false
    end
  end

  describe ".warnings_line" do
    it "serveur court puis ses avertissements" do
      line = Beryl::CLI::Scope.warnings_line({"quimeo/quimeo.net/no" => ["reverse IPv6", "reverse IPv4"]})
      line.should eq "no (reverse IPv6 ; reverse IPv4)"
    end
  end
end
