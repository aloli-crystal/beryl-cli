require "../../spec_helper"
require "../../../src/beryl/config"
require "../../../src/beryl/vrack_zone"

# Racine où vivent les fixtures : `spec/fixtures/config/<cas>/`.
# Chaque cas est une arborescence ~/.config/beryl/ complète :
#   <cas>/<société>/<domaine>.yml
#   <cas>/<société>/<domaine>/<host>.yml
#
# Note Philippe 23 avril 2026 : migration ADR-014 vers
# multi-société.  Tous les fixtures sont désormais sous
# `<cas>/<société>/<domaine>.yml`.
private FIXTURES_ROOT = File.expand_path(
  File.join(__DIR__, "..", "..", "fixtures", "config"),
)

private def fixture(name : String) : String
  File.join(FIXTURES_ROOT, name)
end

describe Beryl::Config::Root do
  describe ".load" do
    it "charge une arborescence minimale (une société avec un domaine)" do
      cfg = Beryl::Config::Root.load(fixture("minimal-domain"))
      cfg.account_names.should eq(["initech"])
      initech = cfg.account?("initech").not_nil!
      initech.domain_names.should eq(["initech.example"])
      initech.domain?("initech.example").not_nil!.ssh_keys.should eq(["ssh-ed25519 AAAA philippe@initech-fr.example"])
    end

    it "ignore _default.yml (à la racine) et .env.yml comme sociétés" do
      cfg = Beryl::Config::Root.load(fixture("with-defaults-and-env"))
      cfg.account_names.should eq(["initech"])
      cfg.defaults[YAML::Any.new("freebsd")].as_h[YAML::Any.new("timezone")].as_s.should eq("Europe/Paris")
      cfg.env_file.for_account_provider("initech", "ovh")["OVH_APPLICATION_KEY"].should eq("xxx")
    end

    it "charge des hosts directs dans un domaine" do
      initech = Beryl::Config::Root.load(fixture("direct-hosts")).account?("initech").not_nil!
      domain = initech.domain?("initech.example").not_nil!
      domain.direct_hosts.size.should eq(1)
      domain.direct_hosts["loulou"].name.should eq("loulou")
    end

    it "refuse un dossier à point dans un domaine (un sous-domaine se range à côté, pas dedans)" do
      expect_raises(Exception, /un nom à point est un domaine/) do
        Beryl::Config::Root.load(fixture("group-with-dot"))
      end
    end

    it "refuse l'ancienne déclaration <groupe>.group.yml (→ <groupe>/_defaults.yml)" do
      expect_raises(Exception, /web\/_defaults.yml/) do
        Beryl::Config::Root.load(fixture("legacy-group-yml"))
      end
    end

    it "charge des groupes : un dossier sous le domaine, réglages dans _defaults.yml" do
      initech = Beryl::Config::Root.load(fixture("with-group")).account?("initech").not_nil!
      domain = initech.domain?("initech.example").not_nil!
      domain.direct_hosts.should be_empty
      domain.groups.size.should eq(1)
      web = domain.groups["web"]
      web.hosts.size.should eq(2)
      web.hosts.keys.sort.should eq(["rails01", "rails02"])
      web.raw[YAML::Any.new("freebsd")].should_not be_nil
      web.source_path.not_nil!.should end_with("web/_defaults.yml")
    end

    it "charge un groupe sans _defaults.yml (réglages vides)" do
      initech = Beryl::Config::Root.load(fixture("group-dir-without-yml")).account?("initech").not_nil!
      domain = initech.domain?("initech.example").not_nil!
      api = domain.groups["api"]
      api.raw.should be_empty
      api.source_path.should be_nil
      api.hosts.size.should eq(1)
    end

    it "supporte plusieurs sociétés en parallèle" do
      cfg = Beryl::Config::Root.load(fixture("multi-domains"))
      cfg.account_names.should eq(["initech", "popi"])
      cfg.account?("initech").not_nil!.domain_names.should eq(["initech.example"])
      cfg.account?("popi").not_nil!.domain_names.should eq(["popi.fr"])
    end

    it "renvoie une Root vide si la racine n'existe pas" do
      cfg = Beryl::Config::Root.load(File.join(FIXTURES_ROOT, "NON-EXISTENT"))
      cfg.account_names.should be_empty
    end
  end

  describe "#resolve" do
    it "résout un FQDN par suffix match" do
      cfg = Beryl::Config::Root.load(fixture("direct-hosts"))
      rh = cfg.resolve("loulou.initech.example")
      rh.short_name.should eq("loulou")
      rh.account.name.should eq("initech")
      rh.domain.name.should eq("initech.example")
      rh.group.should be_nil
      rh.fqdn.should eq("loulou.initech.example")
      rh.virtual.should be_false
    end

    it "résout un nom court via recherche globale" do
      rh = Beryl::Config::Root.load(fixture("direct-hosts")).resolve("loulou")
      rh.fqdn.should eq("loulou.initech.example")
      rh.account.name.should eq("initech")
    end

    it "résout via provider-name (ovh.service_name)" do
      rh = Beryl::Config::Root.load(fixture("provider-name-search")).resolve("ns3156789.ip-51-83-6.eu")
      rh.fqdn.should eq("loulou.initech.example")
      rh.ovh_service_name.should eq("ns3156789.ip-51-83-6.eu")
    end

    it "lève AmbiguousHost si le nom court existe dans plusieurs sociétés" do
      expect_raises(Beryl::Config::Root::AmbiguousHost, /plusieurs sociétés/) do
        Beryl::Config::Root.load(fixture("ambiguous-name")).resolve("loulou")
      end
    end

    it "--account=X + --domain=Y court-circuite l'ambiguïté" do
      rh = Beryl::Config::Root.load(fixture("ambiguous-name")).resolve(
        "loulou", account_hint: "initech", domain_hint: "initech.example")
      rh.account.name.should eq("initech")
      rh.domain.name.should eq("initech.example")
    end

    it "--domain=X sans fichier crée un host virtuel (nom court)" do
      rh = Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
        "rails99",
        domain_hint: "initech.example",
      )
      rh.virtual.should be_true
      rh.fqdn.should eq("rails99.initech.example")
      rh.account.name.should eq("initech")
    end

    it "--domain=X + FQDN externe (nom hébergeur) : fqdn reste tel quel" do
      rh = Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
        "ns3156789.ip-51-83-6.eu",
        domain_hint: "initech.example",
      )
      rh.virtual.should be_true
      rh.fqdn.should eq("ns3156789.ip-51-83-6.eu")
      rh.ssh_host.should eq("ns3156789.ip-51-83-6.eu")
    end

    it "lève HostNotFound si rien ne matche" do
      expect_raises(Beryl::Config::Root::HostNotFound, /hôte inconnu/) do
        Beryl::Config::Root.load(fixture("minimal-domain")).resolve("pas-de-nom")
      end
    end

    it "lève UnknownDomain si --domain=X cible un domaine inexistant" do
      expect_raises(Beryl::Config::Root::UnknownDomain, /domaine inconnu/) do
        Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
          "serveur", domain_hint: "pas-domaine.com")
      end
    end

    it "lève UnknownAccount si --account=X cible une société inexistante" do
      expect_raises(Beryl::Config::Root::UnknownAccount, /société inconnue/) do
        Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
          "serveur", account_hint: "inexistant", domain_hint: "initech.example")
      end
    end
  end
end

describe Beryl::Config::ResolvedHost do
  it "expose ssh_host (FQDN OVH si provider=ovh+service_name, sinon FQDN)" do
    rh = Beryl::Config::Root.load(fixture("provider-name-search")).resolve("loulou")
    rh.ssh_host.should eq("ns3156789.ip-51-83-6.eu")
    rh.ssh_host_is_provider_name?.should be_true
  end

  it "ssh_host == fqdn quand pas de provider service_name" do
    rh = Beryl::Config::Root.load(fixture("direct-hosts")).resolve("loulou")
    rh.ssh_host.should eq("loulou.initech.example")
    rh.ssh_host_is_provider_name?.should be_false
  end

  it "respecte `ssh_host:` explicite du YAML (override prime sur tout)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("clientvm")
    rh.ssh_host.should eq("127.0.0.1")
    rh.ssh_host_explicit?.should be_true
    rh.ssh_host_is_provider_name?.should be_false
    rh.connection.host.should eq("127.0.0.1")
    rh.connection.port.should eq(2223)
    rh.connection.user.should eq("root")
  end

  it "bastion: true → le host EST un bastion (pas de routage dérivé)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("bast")
    rh.bastion?.should be_true
    rh.bastion_name.should be_nil
    rh.proxy_jump.should be_nil
  end

  it "bastion: <nom> → dérive ssh_host (IP vRack) + proxy_jump (user@nom.domaine)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("hidden")
    rh.bastion?.should be_false
    rh.bastion_name.should eq("bast")
    rh.ssh_host.should eq("192.168.42.99")                         # = vrack_ip
    rh.proxy_jump("admin").should eq("admin@bast.initech.example") # user de connexion
    rh.proxy_jump.should eq("admin@bast.initech.example")          # défaut = host.user (admin)
  end

  it "vrack.aliases : liste nettoyée et sans doublon ; absent → vide ; transmis aux pairs de la zone" do
    root = Beryl::Config::Root.load(fixture("ssh-host-override"))
    rh = root.resolve("netapp")
    rh.vrack_aliases.should eq(["files", "stock"])
    root.resolve("bast").vrack_aliases.should be_empty
    Beryl::VrackZone.peers([rh], "pn-1049829").first.aliases.should eq(["files", "stock"])
  end

  it "vrack: ip (liste) + proxy_jump → host caché, ssh_host = 1ʳᵉ IP vRack" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netapp")
    rh.vrack_name.should eq("pn-1049829")
    rh.vrack_ips.should eq(["192.168.42.31", "192.168.42.131"])
    rh.vrack_ip.should eq("192.168.42.31")
    rh.hidden?.should be_true
    rh.proxy_jump.should eq("admin@zsbg.initech.example") # chaîne complète, user inclus
    rh.ssh_host.should eq("192.168.42.31")                # 1ʳᵉ IP vRack (caché)
  end

  it "rescue_ssh_host : host caché OVH → IP publique (service_name), PAS l'IP vRack" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("rescuehidden")
    rh.hidden?.should be_true
    rh.ssh_host.should eq("192.168.42.50")             # prod : 1ʳᵉ IP vRack
    rh.rescue_ssh_host.should eq("ns9999.ip-1-2-3.eu") # rescue : service OVH public
  end

  it "transport direct : host caché joint par son IP publique, sans ProxyJump" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("rescuehidden")
    rh.connection.options["ProxyJump"]?.should_not be_nil # défaut : par le bastion
    Beryl.transport_mode = :direct
    rh.ssh_host.should eq("ns9999.ip-1-2-3.eu")
    conn = rh.connection
    conn.host.should eq("ns9999.ip-1-2-3.eu")
    conn.options["ProxyJump"]?.should be_nil
  ensure
    Beryl.transport_mode = :public
  end

  it "transport direct : host NON caché inchangé" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netbast")
    before = rh.ssh_host
    Beryl.transport_mode = :direct
    rh.ssh_host.should eq(before)
  ensure
    Beryl.transport_mode = :public
  end

  it "rescue_ssh_host : host NON caché → identique à ssh_host (aucun changement)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netbast")
    rh.hidden?.should be_false
    rh.rescue_ssh_host.should eq(rh.ssh_host)
  end

  it "connect_user : premier user sudo-capable de freebsd.users (auto)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("connectuser")
    rh.connect_user.should eq("admin")
    rh.connection.user.should eq("admin") # la connexion de PROD suit connect_user
  end

  it "connect_user : override explicite freebsd.user prime sur l'auto-pick" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("explicituser")
    rh.connect_user.should eq("opsguy")
    rh.connection.user.should eq("opsguy")
  end

  it "connect_users : cascade des users sudo-capables + root, override seul si explicite" do
    root = Beryl::Config::Root.load(fixture("ssh-host-override"))
    root.resolve("connectuser").connect_users.should eq(["admin", "deploy", "root"])
    root.resolve("explicituser").connect_users.should eq(["opsguy"])
    Beryl::Config::Root.load(fixture("direct-hosts")).resolve("loulou").connect_users.should eq(["root"])
  end

  it "reboot_group : lu du host.yml, nil si absent" do
    root = Beryl::Config::Root.load(fixture("installed-flag"))
    root.resolve("explicit").reboot_group.should eq("bastions")
    root.resolve("ready").reboot_group.should be_nil
  end

  it "installed? : faux seulement si `installed: false` (absent = installé)" do
    root = Beryl::Config::Root.load(fixture("installed-flag"))
    root.resolve("pending").installed?.should be_false
    root.resolve("ready").installed?.should be_true
    root.resolve("explicit").installed?.should be_true
  end

  it "connect_user : root par défaut si aucun user sudo-capable déclaré" do
    rh = Beryl::Config::Root.load(fixture("direct-hosts")).resolve("loulou")
    rh.connect_user.should eq("root")
  end

  it "rescue_connection : root + IP publique (jamais le vRack) pour un host caché" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("rescuehidden")
    conn = rh.rescue_connection
    conn.user.should eq("root")
    conn.host.should eq("ns9999.ip-1-2-3.eu") # PUBLIC, pas 192.168.42.x
    # la connexion de PROD, elle, reste sur le vRack (inchangée)
    rh.connection.host.should eq("192.168.42.50")
  end

  it "inventory: + bloc hardware: lus pour `beryl info`" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("infohw")
    rh.inventory.commercial_range.should eq("Advance-2")
    rh.inventory.rack.should eq("16RA09")
    rh.inventory.ipv4.should eq("1.2.3.4")
    rh.inventory.price.should eq(Beryl::Adapter::Price.new(89.99, "EUR", 1)) # prix structuré
    hw = rh.hardware.not_nil!
    hw.cpu.should eq("AMD EPYC 4344P")
    hw.cores.should eq(8)
    hw.threads.should eq(16)
    hw.ram_gb.should eq(64)
    hw.raid.should eq("9361-4i")
    hw.disks.should eq(["2 x 960 GB SSD", "4 x 7680 GB SSD"])
  end

  it "inventaire à l'ancien emplacement : signalé pour le serveur en cours, une fois" do
    none = Set(String).new
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web01", "web01", none).should be_true
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web02", "web01", none).should be_false
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web01", "web01", Set{"web01"}).should be_false
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web01", "web01", Set{"web02"}).should be_true
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web02", nil, none).should be_true
    Beryl::Config::ResolvedHost.warn_legacy_inventory?("web02", nil, Set{"web01"}).should be_false
  end

  it "kind : dedicated par défaut (champ absent)" do
    rh = Beryl::Config::Root.load(fixture("machine-kind")).resolve("netbast")
    rh.kind.should eq("dedicated")
    rh.vps?.should be_false
  end

  it "kind: vps → vps? vrai" do
    rh = Beryl::Config::Root.load(fixture("machine-kind")).resolve("vpsbox")
    rh.kind.should eq("vps")
    rh.vps?.should be_true
  end

  it "sans kind: un service OVH nommé comme un VPS est un VPS, même sans fiche" do
    root = File.join(Dir.tempdir, "beryl-vps-kind-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(File.join(root, "initech", "initech.example"))
    File.write(File.join(root, "initech", "initech.example.domain.yml"), "provider: ovh\n")
    begin
      config = Beryl::Config::Root.load(root)
      config.resolve("vps-3f2780d2.vps.ovh.ca", account_hint: "initech").vps?.should be_true
      config.resolve("ns3156789.ip-51-83-6.eu", account_hint: "initech").vps?.should be_false
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "kind inconnu → UnknownMachineKind (message cite les valeurs admises)" do
    rh = Beryl::Config::Root.load(fixture("machine-kind")).resolve("badkind")
    ex = expect_raises(Beryl::Config::ResolvedHost::UnknownMachineKind) { rh.kind }
    ex.message.not_nil!.should contain("dedicated | vm | vps")
  end

  it "role / notes : lus depuis le host.yml" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("infohw")
    rh.role.should eq("apps-crystal")
    rh.notes.should eq("Applications marteen.\nDisque à surveiller.")
  end

  describe "#inventory" do
    it "lit le bloc `inventory:` au format neutre" do
      inv = Beryl::Config::Root.load(fixture("inventory")).resolve("neuf").inventory
      inv.commercial_range.should eq("Advance-2")
      inv.datacenter.should eq("gra3")
      inv.ipv4.should eq("203.0.113.10")
      inv.ipv6.should eq("2001:db8:364:3e00::1")
      inv.ipv6_block.should eq("2001:db8:364:3e00::/56")
      inv.ipv6_gateway.should eq("2001:db8:364:3eff:ff:ff:ff:ff")
      inv.price.should eq(Beryl::Adapter::Price.new(960.0, "EUR", 12))
      inv.rack.should eq("1234") # entier YAML
    end

    it "`inventory:` prime ; repli champ par champ sur l'ancien `ovh.*`" do
      inv = Beryl::Config::Root.load(fixture("inventory")).resolve("mixte").inventory
      inv.ipv4.should eq("203.0.113.11")
      inv.commercial_range.should eq("Rise-1")
      inv.rack.should eq("16RA09")
      inv.price.should eq(Beryl::Adapter::Price.new(45.5, "EUR", 1)) # `price_eur` en chaîne
    end

    it "fiche sans inventaire : tout à nil, rien d'inventé" do
      inv = Beryl::Config::Root.load(fixture("inventory")).resolve("nu").inventory
      inv.should eq(Beryl::Adapter::Inventory.new)
    end
  end

  describe Beryl::Adapter::Price do
    it "affiche le montant, la devise et la période" do
      Beryl::Adapter::Price.new(89.99, "EUR", 1).to_s.should eq("89.99 €")
      Beryl::Adapter::Price.new(79.0, "USD", 1).to_s.should eq("79.00 USD")
      Beryl::Adapter::Price.new(960.0, "EUR", 12).to_s.should eq("960.00 € / 12 mois")
      Beryl::Adapter::Price.new(5.0, nil, 1).to_s.should eq("5.00")
    end

    it "ramène le montant au mois" do
      Beryl::Adapter::Price.new(960.0, "EUR", 12).monthly.should eq(80.0)
      Beryl::Adapter::Price.new(89.99, "EUR", 1).monthly.should eq(89.99)
    end
  end

  it "role / notes : nil quand absents" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netbast")
    rh.role.should be_nil
    rh.notes.should be_nil
  end

  it "hardware = nil si le host n'a pas été scanné (pas de bloc hardware:)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netbast")
    rh.hardware.should be_nil
    rh.inventory.commercial_range.should be_nil
  end

  it "vrack.bastion: true → bastion public (non caché, ssh_host = fqdn)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("netbast")
    rh.bastion?.should be_true
    rh.hidden?.should be_false
    rh.vrack_name.should eq("pn-1049829")
    rh.vrack_ips.should eq(["192.168.42.3"]) # scalaire normalisé en liste
    rh.ssh_host.should eq("netbast.initech.example")
    rh.ssh_host_is_provider_name?.should be_false
  end

  # Sans IP, le host est écarté de la zone vRack (`VrackZone.peers`) ; avant
  # 0.7.18, le gabarit y entrait tel quel et cassait unbound sur les bastions.
  it "vrack-interface en gabarit ({{ vrack_ip }}) → aucune IP vRack" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("outsider")
    rh.vrack_ips.should be_empty
    rh.vrack_ip.should be_nil
    rh.hidden?.should be_false
  end

  it "passe `proxy_jump:` à ssh via un ProxyCommand vers le bastion vRack" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("clientvm")
    rh.proxy_jump.should eq("deploy@bastion.example.net")
    # Le shard ssh (>= 0.2.4) convertit `ProxyJump` en `ProxyCommand` explicite
    # (pour transporter la clé `-i` jusqu'au bastion sous `-F /dev/null`).
    joined = rh.connection.ssh_args("true").join(" ")
    joined.should_not contain("ProxyJump=")
    joined.should contain("ProxyCommand=")
    joined.should contain("-W %h:%p deploy@bastion.example.net")
  end

  it "`proxy_command:` → ProxyCommand tel quel + keepalive (rebond `nc -w`)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("relayvm")
    args = rh.connection.ssh_args("true")
    args.should contain("ProxyCommand=ssh relay.example.net nc -w 15 -s 10.255.255.1 %h %p")
    args.should contain("ServerAliveInterval=5")
  end

  it "sans `proxy_command:`, keepalive aussi (connexion coupée → échec en 30 s)" do
    rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("clientvm")
    args = rh.connection.ssh_args("true")
    args.should contain("ServerAliveInterval=5")
    args.should contain("ServerAliveCountMax=6")
  end

  it "expose les accesseurs freebsd (hostname, disks, timezone)" do
    rh = Beryl::Config::Root.load(fixture("with-defaults-and-env")).resolve(
      "quelconque", domain_hint: "initech.example")
    rh.freebsd_string("timezone").should eq("Europe/Paris") # depuis _default
  end

  it "connection.host == ssh_host" do
    rh = Beryl::Config::Root.load(fixture("provider-name-search")).resolve("loulou")
    rh.connection.host.should eq("ns3156789.ip-51-83-6.eu")
    rh.connection.port.should eq(22)
    rh.connection.user.should eq("root")
  end

  describe "#account" do
    it "porte la société payeuse résolue" do
      rh = Beryl::Config::Root.load(fixture("direct-hosts")).resolve("loulou")
      rh.account.name.should eq("initech")
      rh.account_name.should eq("initech")
    end
  end

  describe "#credentials_for(provider)" do
    it "récupère les credentials du couple (société, provider) depuis .env.yml" do
      rh = Beryl::Config::Root.load(fixture("with-defaults-and-env")).resolve(
        "serveur", domain_hint: "initech.example")
      creds = rh.credentials_for("ovh")
      creds["OVH_APPLICATION_KEY"].should eq("xxx")
    end

    it "retourne un hash vide si le provider n'a pas de credentials" do
      rh = Beryl::Config::Root.load(fixture("with-defaults-and-env")).resolve(
        "serveur", domain_hint: "initech.example")
      rh.credentials_for("scaleway").should be_empty
    end
  end

  describe "#provider" do
    it "hérite `provider:` du domaine même pour un host virtuel" do
      rh = Beryl::Config::Root.load(fixture("multi-provider-domain")).resolve(
        "ns3156789.ip-51-83-6.eu", domain_hint: "initech.example")
      rh.virtual.should be_true
      rh.provider.should eq("ovh")
    end

    it "retourne nil si aucun niveau ne déclare provider:" do
      rh = Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
        "serveur-neuf", domain_hint: "initech.example")
      rh.provider.should be_nil
    end
  end

  describe "#ovh_service_name (fallback virtual host)" do
    it "lit ovh.service_name explicite si présent (host déclaré)" do
      rh = Beryl::Config::Root.load(fixture("provider-name-search")).resolve("loulou")
      rh.ovh_service_name.should eq("ns3156789.ip-51-83-6.eu")
    end

    it "fallback sur short_name pour un virtual host OVH avec FQDN" do
      rh = Beryl::Config::Root.load(fixture("multi-provider-domain")).resolve(
        "ns3156789.ip-51-83-6.eu", domain_hint: "initech.example")
      rh.virtual.should be_true
      rh.ovh_service_name.should eq("ns3156789.ip-51-83-6.eu")
    end

    it "pas de fallback pour un virtual avec short_name sans point" do
      rh = Beryl::Config::Root.load(fixture("multi-provider-domain")).resolve(
        "rails99", domain_hint: "initech.example")
      rh.virtual.should be_true
      rh.ovh_service_name.should be_nil
    end
  end

  describe "#present_provider_blocks" do
    it "liste les blocs providers présents dans le merged (ovh + scaleway)" do
      rh = Beryl::Config::Root.load(fixture("multi-provider-domain")).resolve(
        "serveur-neuf", domain_hint: "initech.example")
      rh.present_provider_blocks.sort.should eq(%w[ovh scaleway])
    end

    it "vide si aucun bloc provider dans la config mergée" do
      rh = Beryl::Config::Root.load(fixture("with-defaults-and-env")).resolve(
        "loulou.initech.example")
      rh.present_provider_blocks.should be_empty
    end
  end

  describe "#os" do
    it "retourne 'freebsd' par défaut si le YAML ne déclare rien" do
      rh = Beryl::Config::Root.load(fixture("minimal-domain")).resolve(
        "serveur", domain_hint: "initech.example")
      rh.os.should eq("freebsd")
    end
  end

  describe "#ssh_key_diagnostic" do
    it "alerte si un host OVH n'a pas de `ovh.ssh_key_name` (clé non résolue)" do
      rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("infohw")
      diag = rh.ssh_key_diagnostic
      diag.should_not be_nil
      diag.not_nil!.should contain("ovh.ssh_key_name")
      diag.not_nil!.should contain("RACINE") # pointe le piège du mauvais niveau
    end

    it "ne dit rien pour un host non-OVH (absence de clé légitime)" do
      rh = Beryl::Config::Root.load(fixture("ssh-host-override")).resolve("clientvm")
      rh.ssh_key_diagnostic.should be_nil
    end
  end
end

describe "Beryl::Config::ResolvedHost#connect_users (sans dépendre de l'ordre de la liste)" do
  it "essaie les users sudo par ordre alphabétique, root en dernier ; `user:` l'emporte" do
    dir = File.join(Dir.tempdir, "beryl-connect-#{Random::Secure.hex(6)}")
    path = File.join(dir, "acme", "example.net", "web.host.yml")
    Dir.mkdir_p(File.dirname(path))
    users = "freebsd:\n  users:\n    - name: zed\n      secondary_groups: [wheel]\n    - name: adm\n      secondary_groups: [wheel]\n    - name: deploy\n"
    File.write(path, "provider: local\n#{users}")
    host = Beryl::Config::Root.load(dir).resolve("web")
    host.connect_users.should eq(["adm", "zed", "root"])
    host.connect_user.should eq("adm")

    File.write(path, "provider: local\nuser: zed\n#{users}")
    Beryl::Config::Root.load(dir).resolve("web").connect_users.should eq(["zed"])
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

describe "Beryl::Config::ResolvedHost#fqdn (nom posé par le bootstrap)" do
  it "se déduit du fichier et du domaine ; `freebsd.hostname` est signalé obsolète" do
    dir = File.join(Dir.tempdir, "beryl-fqdn-#{Random::Secure.hex(6)}")
    path = File.join(dir, "acme", "example.net", "prod", "ah.host.yml")
    Dir.mkdir_p(File.dirname(path))
    File.write(path, "provider: local\n")
    host = Beryl::Config::Root.load(dir).resolve("ah")
    host.fqdn.should eq("ah.example.net")
    host.freebsd_hostname_obsolete?.should be_false

    File.write(path, "provider: local\nfreebsd:\n  hostname: autre\n")
    host = Beryl::Config::Root.load(dir).resolve("ah")
    host.fqdn.should eq("ah.example.net")
    host.freebsd_hostname_obsolete?.should be_true
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end

describe "Beryl::Config::ResolvedHost#vrack_transport (aucun défaut)" do
  it "sans vRack : nil ; vRack sans transport : refus ; port WireGuard obligatoire" do
    dir = File.join(Dir.tempdir, "beryl-transport-#{Random::Secure.hex(6)}")
    path = File.join(dir, "acme", "example.net", "ah.host.yml")
    Dir.mkdir_p(File.dirname(path))
    File.write(path, "provider: local\n")
    Beryl::Config::Root.load(dir).resolve("ah").vrack_transport.should be_nil

    File.write(path, "provider: local\nvrack:\n  ip: 192.168.42.2\n")
    expect_raises(Beryl::Config::ResolvedHost::InvalidVrackTransport, /vrack.transport` manquant/) do
      Beryl::Config::Root.load(dir).resolve("ah").vrack_transport
    end

    File.write(path, "provider: local\nvrack:\n  ip: 192.168.42.2\n  transport: wireguard\n")
    host = Beryl::Config::Root.load(dir).resolve("ah")
    host.vrack_wireguard?.should be_true
    expect_raises(Beryl::Config::ResolvedHost::InvalidVrackTransport, /valeur proposée : 51820/) do
      host.vrack_wireguard_port
    end

    File.write(path, "provider: local\nvrack:\n  ip: 192.168.42.2\n  transport: wireguard\n  wireguard_port: 51821\n")
    Beryl::Config::Root.load(dir).resolve("ah").vrack_wireguard_port.should eq("51821")
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
