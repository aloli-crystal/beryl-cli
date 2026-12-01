require "../spec_helper"
require "../../src/beryl/i18n"

describe Beryl::I18n do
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
