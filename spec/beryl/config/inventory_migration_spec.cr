require "../../spec_helper"

private def migrate(text : String) : String
  Beryl::Config::InventoryMigration.migrate(text)
end

describe Beryl::Config::InventoryMigration do
  it "range l'inventaire de l'hébergeur dans inventory:, commentaires gardés" do
    text = "provider: ovh\n# compte principal\novh:\n  service_name: ns1.eu # nom OVH\n  commercial_name: Advance-2\n  ipv4: 1.2.3.4 # publique\nrole: web\n"
    migrate(text).should eq(
      "provider: ovh\n# compte principal\novh:\n  service_name: ns1.eu # nom OVH\nrole: web\n\ninventory:\n  commercial_range: Advance-2\n  ipv4: 1.2.3.4 # publique\n"
    )
  end

  it "price_eur devient un prix structuré, mensuel en euros" do
    out = YAML.parse(migrate("ovh:\n  service_name: ns1.eu\n  price_eur: \"45.5\"\n"))
    out["inventory"]["price"]["amount"].as_f.should eq(45.5)
    out["inventory"]["price"]["currency"].as_s.should eq("EUR")
    out["inventory"]["price"]["period_months"].as_i.should eq(1)
  end

  it "une valeur déjà dans inventory: prime ; l'ancienne ligne est seulement retirée" do
    text = "ovh:\n  service_name: ns1.eu\n  ipv4: 198.51.100.1\n  rack: 16RA09\ninventory:\n  ipv4: 203.0.113.1\n"
    migrate(text).should eq("ovh:\n  service_name: ns1.eu\ninventory:\n  ipv4: 203.0.113.1\n  rack: 16RA09\n")
  end

  it "retire un bloc d'hébergeur vidé par la migration" do
    migrate("provider: scaleway\nscaleway:\n  ipv4: 1.2.3.4\nrole: x\n").should eq("provider: scaleway\nrole: x\n\ninventory:\n  ipv4: 1.2.3.4\n")
  end

  it "ne touche ni une fiche déjà migrée, ni les autres blocs (vrack, hardware)" do
    text = "ovh:\n  service_name: ns1.eu\nvrack:\n  ip: 192.168.42.2\n  rack: x\ninventory:\n  ipv4: 1.2.3.4\n"
    migrate(text).should eq(text)
    Beryl::Config::InventoryMigration.legacy?(text).should be_false
    Beryl::Config::InventoryMigration.legacy?("ovh:\n  ipv4: 1.2.3.4\n").should be_true
  end
end
