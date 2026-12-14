require "file_utils"
require "../../spec_helper"
require "../../../src/beryl/cli/apply"

private alias Req = Beryl::CLI::Apply::RecipeRequest

private def req(name : String, args = {} of String => String) : Req
  Req.new(name, args)
end

describe "Beryl::CLI::Apply.adhoc_requests" do
  declared = [
    req("monit"),
    req("zfs-scrub", {"scrub_schedule" => "0 3 * * 3"}),
    req("oh-my-zsh", {"user" => "admin"}),
    req("oh-my-zsh", {"user" => "deploy"}),
  ]

  it "reprend les arguments déclarés dans le host.yml" do
    Beryl::CLI::Apply.adhoc_requests("zfs-scrub", declared, [] of String, restrict: true)
      .should eq([req("zfs-scrub", {"scrub_schedule" => "0 3 * * 3"})])
  end

  it "garde chaque jeu d'arguments d'une recette déclarée plusieurs fois" do
    Beryl::CLI::Apply.adhoc_requests("oh-my-zsh", declared, [] of String, restrict: true).try(&.size).should eq(2)
  end

  it "applique sans argument une recette tirée par une déclarée" do
    Beryl::CLI::Apply.adhoc_requests("acme", declared, ["acme", "monit"], restrict: true)
      .should eq([req("acme")])
  end

  it "saute une recette non déclarée sur un domaine ou une société" do
    Beryl::CLI::Apply.adhoc_requests("nginx-lite", declared, ["monit"], restrict: true).should be_nil
  end

  it "applique une recette non déclarée sur un serveur nommé" do
    Beryl::CLI::Apply.adhoc_requests("rotate-key", declared, [] of String, restrict: false)
      .should eq([req("rotate-key")])
  end
end

describe "Beryl::CLI::Apply.adhoc_selection" do
  declared = [req("monit"), req("zfs-scrub", {"scrub_schedule" => "0 3 * * 3"})]

  it "joue TOUTES les recettes nommées, pas seulement la première" do
    requests, skipped = Beryl::CLI::Apply.adhoc_selection(["monit", "zfs-scrub", "rotate-key"], declared, [] of String, restrict: false)
    requests.map(&.name).should eq(["monit", "zfs-scrub", "rotate-key"])
    skipped.should be_empty
  end

  it "sépare les recettes non déclarées sur un domaine ou une société" do
    requests, skipped = Beryl::CLI::Apply.adhoc_selection(["nginx-lite", "zfs-scrub"], declared, [] of String, restrict: true)
    requests.should eq([req("zfs-scrub", {"scrub_schedule" => "0 3 * * 3"})])
    skipped.should eq(["nginx-lite"])
  end

  it "une recette nommée deux fois n'est jouée qu'une fois" do
    requests, _ = Beryl::CLI::Apply.adhoc_selection(["monit", "monit"], declared, [] of String, restrict: true)
    requests.size.should eq(1)
  end
end

describe "Beryl::CLI::Apply.split_hostname_phase" do
  it "`hostname` seul : aucune recette, la phase du nom d'hôte" do
    Beryl::CLI::Apply.split_hostname_phase(["hostname"]).should eq({[] of String, true})
  end

  it "`hostname` parmi des recettes : retiré de la liste, phase demandée" do
    Beryl::CLI::Apply.split_hostname_phase(["monit", "hostname", "zfs-scrub"]).should eq({["monit", "zfs-scrub"], true})
  end

  it "sans `hostname` : liste inchangée, phase non demandée" do
    Beryl::CLI::Apply.split_hostname_phase(["monit"]).should eq({["monit"], false})
  end
end

private def recipe(name : String, requires_args = {} of String => Hash(String, String)) : Beryl::Apply::Recipe
  Beryl::Apply::Recipe.new(name, "", requires_args.keys, {} of String => YAML::Any, {} of String => YAML::Any,
    [] of Beryl::Apply::Step, "<spec>", requires_args: requires_args)
end

describe "Beryl::CLI::Apply.imposed_by_declared" do
  # loulou : nginx-lite-aloli (déclarée) impose le paquet maison à nginx-lite.
  full = [
    recipe("nginx-lite"),
    recipe("nginx-lite-aloli", {"nginx-lite" => {"package" => "nginx-lite-aloli"}}),
    recipe("static-site-https", {"nginx-lite" => {} of String => String}),
  ]

  it "une dépendance tirée par une recette nommée reçoit les arguments imposés par une déclarée non nommée" do
    args = Beryl::CLI::Apply.imposed_by_declared(full, {"static-site-https" => [{"http2" => "http2 on;"}]},
      ["nginx-lite", "static-site-https"])
    args["nginx-lite"].should eq([{"package" => "nginx-lite-aloli"}])
    args["static-site-https"].should eq([{"http2" => "http2 on;"}])
  end

  it "rien pour une recette qui n'est pas jouée" do
    args = Beryl::CLI::Apply.imposed_by_declared(full, {} of String => Array(Hash(String, String)), ["static-site-https"])
    args.has_key?("nginx-lite").should be_false
  end
end

describe "Beryl::CLI::Apply.recipe_arguments" do
  declared = [
    req("monit", {"smarthost" => "relay.example.net"}),
    req("vuln-fix-alert"),
    req("periodic-quiet"),
  ]

  it "une dépendance déclarée reprend ses arguments du host.yml" do
    args = Beryl::CLI::Apply.recipe_arguments([req("periodic-quiet")], declared,
      ["monit", "vuln-fix-alert", "periodic-quiet"])
    args["monit"].should eq([{"smarthost" => "relay.example.net"}])
    args["periodic-quiet"].should eq([{} of String => String])
  end

  it "une dépendance non déclarée reste sans argument" do
    args = Beryl::CLI::Apply.recipe_arguments([req("periodic-quiet")], [req("periodic-quiet")],
      ["monit", "periodic-quiet"])
    args.has_key?("monit").should be_false
  end
end

describe "Beryl::CLI::Apply.unused_adhoc" do
  # Recettes privées minimales de la société, dans une copie du jeu d'essai
  # (hidden déclare vrack-interface ; bast ne déclare rien).
  it "recette déclarée nulle part ou inconnue : signalée (sync refuse avant de lancer)" do
    dir = File.tempname("beryl-unused-adhoc")
    FileUtils.cp_r(File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config", "ssh-host-override")), dir)
    recipes = File.join(dir, "initech", "recipes")
    Dir.mkdir_p(recipes)
    %w[vrack-interface autre].each do |name|
      File.write(File.join(recipes, "#{name}.recipe.yml"), "recipe: #{name}\ndescription: essai\nsystems: [freebsd]\nsteps: []\n")
    end
    root = Beryl::Config::Root.load(dir)
    hosts = %w[hidden bast].map { |n| root.resolve("#{n}.initech.example") }
    wanted = %w[vrack-interface autre tpyo]
    # Portée domaine/société : seules les recettes déclarées passent.
    Beryl::CLI::Apply.unused_adhoc(dir, hosts, wanted) { true }.should eq(%w[autre tpyo])
    # Serveurs nommés : toute recette existante passe, l'inconnue jamais.
    Beryl::CLI::Apply.unused_adhoc(dir, hosts, wanted) { false }.should eq(%w[tpyo])
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
