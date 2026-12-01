require "../spec_helper"
require "../../src/beryl/i18n"

private ENTRIES = {
  "a.plain"       => "Bonjour %{who}.",
  "a.files.one"   => "%{count} fichier",
  "a.files.other" => "%{count} fichiers",
}

private def render(key : String, lang : String = "fr", **params)
  strings = {} of String => String
  params.each { |k, v| strings[k.to_s] = v.to_s }
  Beryl::I18n.render(ENTRIES, key, lang, strings)
end

describe Beryl::I18n do
  describe ".t" do
    it "rend le texte de fr.yml, paramètres interpolés" do
      Beryl::I18n.t("dns.unknown_subcommand", sub: "ah", list: "alias, host")
        .should eq "beryl dns : sous-commande inconnue « ah » (alias, host)."
    end

    it "clé absente partout : [clé], jamais d'exception" do
      Beryl::I18n.t("nulle.part").should eq "[nulle.part]"
    end
  end

  describe ".render" do
    it "interpole les paramètres connus, laisse les autres" do
      render("a.plain", who: "Philippe").should eq "Bonjour Philippe."
      render("a.plain").should eq "Bonjour %{who}."
    end

    it "pluriel : 0 et 1 au singulier en français, 1 seul en anglais" do
      render("a.files", count: 0).should eq "0 fichier"
      render("a.files", count: 1).should eq "1 fichier"
      render("a.files", count: 2).should eq "2 fichiers"
      render("a.files", "en", count: 0).should eq "0 fichiers"
    end

    it "clé absente du catalogue : nil (repli décidé par t)" do
      render("a.absente").should be_nil
    end
  end

  describe ".message_language" do
    it "français tant que l'anglais n'est pas proposé, quelle que soit la locale" do
      Beryl::I18n.message_language("fr_FR.UTF-8").should eq "fr"
      Beryl::I18n.message_language("en_US.UTF-8").should eq "fr"
      Beryl::I18n.message_language("").should eq "fr"
    end
  end

  describe ".flatten" do
    it "aplatit en clés à points" do
      Beryl::I18n.flatten(YAML.parse("b:\n  c: x\n  d:\n    one: y\n")).should eq(
        {"b.c" => "x", "b.d.one" => "y"})
    end
  end

  describe ".date" do
    it "écrit une date ISO au format de la langue" do
      Beryl::I18n.date("2026-12-18", "fr_FR.UTF-8").should eq "18/12/2026"
      Beryl::I18n.date("2026-12-18", "en_US.UTF-8").should eq "12/18/2026"
      Beryl::I18n.date("2026-12-18", "en_GB.UTF-8").should eq "18/12/2026"
      Beryl::I18n.date("2026-12-18", "de_DE.UTF-8").should eq "18.12.2026"
    end

    it "garde le format ISO pour une locale inconnue, C ou absente" do
      Beryl::I18n.date("2026-12-18", "C").should eq "2026-12-18"
      Beryl::I18n.date("2026-12-18", "").should eq "2026-12-18"
      Beryl::I18n.date("2026-12-18", "ja_JP.UTF-8").should eq "2026-12-18"
    end

    it "rend « ? » sans date et le texte tel quel s'il n'est pas une date" do
      Beryl::I18n.date(nil, "fr_FR").should eq "?"
      Beryl::I18n.date("bientôt", "fr_FR").should eq "bientôt"
    end
  end
end
