require "../../spec_helper"
require "../../../src/beryl/cli/scan"
require "../../support/rescue_connection"

private FIXTURES = File.expand_path(File.join(__DIR__, "..", "..", "fixtures", "config"))

private def sample_disk(name = "sda", size = 1_000_000_000_000_i64)
  Beryl::CLI::Scan::Disk.new(
    name: name, size_bytes: size, model: "Samsung SSD",
    is_ssd: true, transport: "sata",
  )
end

private def model_disk(name : String, model : String, size = 960_197_124_096_i64, ssd = true)
  Beryl::CLI::Scan::Disk.new(name: name, size_bytes: size, model: model, is_ssd: ssd, transport: "nvme")
end

# Disques d'un ADV-3, dans l'ordre de `lsblk` (relevé sur be le 23 oct. 2026).
private def adv3_disks
  [
    model_disk("nvme0n1", "MTFDKCC960TGP-1BK1DABYY"),
    model_disk("nvme1n1", "MTFDKCC960TGP-1BK1DABYY"),
    model_disk("nvme2n1", "SAMSUNG MZQL2960HCJR-00A07"),
    model_disk("nvme3n1", "SAMSUNG MZQL2960HCJR-00A07"),
  ]
end

private def single_zroot(disks, raid = 0)
  [Beryl::CLI::Scan::PoolSpec.zroot(disks, raid)]
end

describe Beryl::CLI::Scan do
  describe ".render_yaml" do
    it "écrit `provider:` hérité du domaine (cas standard)" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "loulou", single_zroot([sample_disk]))
      yaml.should contain("provider: ovh")
    end

    it "VPS à un seul disque : aucun nom de disque dans la fiche" do
      with_command_config("kind: vps\nprovider: ovh\novh:\n  service_name: vps-1.vps.ovh.net\n") do |root|
        host = Beryl::Config::Root.load(root).resolve("srv1", account_hint: "initech")
        pool = YAML.parse(Beryl::CLI::Scan.render_yaml(host, "srv1", single_zroot([sample_disk]), auto_disk: true))["freebsd"]["zfs"]["zroot"]
        pool["disks"]?.should be_nil
        pool["raid"].as_i.should eq(0)
      end
    end

    it "écrit inventory.commercial_range + bloc hardware: depuis l'inventaire de l'hébergeur" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      hw = Beryl::HardwareSpec.new(cpu: "AMD EPYC 4344P", cores: 8, threads: 16,
        ram_gb: 64, disks: ["2 x 960 GB SSD", "4 x 7680 GB SSD"], raid: "9361-4i")
      yaml = Beryl::CLI::Scan.render_yaml(host, "loulou", single_zroot([sample_disk]),
        ref: Beryl::Adapter::ServerRef.new("ovh", "ns1.eu"),
        inventory: Beryl::Adapter::Inventory.new(commercial_range: "Advance-2", hardware: hw))
      YAML.parse(yaml)["inventory"]["commercial_range"].as_s.should eq("Advance-2")
      YAML.parse(yaml)["ovh"].as_h.keys.map(&.as_s).should eq(["service_name"])
      yaml.should contain("hardware:")
      yaml.should contain("cpu: AMD EPYC 4344P")
      yaml.should contain("ram_gb: 64")
      yaml.should contain("raid: 9361-4i")
      yaml.should contain("- 2 x 960 GB SSD")
    end

    it "surcharge via provider_override (ex: --provider=scaleway)" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "loulou", single_zroot([sample_disk]), provider_override: "scaleway")
      yaml.should contain("provider: scaleway")
      yaml.should_not contain("provider: ovh")
    end

    it "n'écrit pas `provider:` si aucun niveau n'en déclare et pas d'override" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "with-defaults-and-env"))
      host = root.resolve("serveur-neuf", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "serveur-neuf", single_zroot([sample_disk]))
      yaml.should_not contain("provider:")
    end

    it "override CLI fonctionne même si pas de provider mergé" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "with-defaults-and-env"))
      host = root.resolve("serveur-neuf", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "serveur-neuf", single_zroot([sample_disk]), provider_override: "hetzner")
      yaml.should contain("provider: hetzner")
    end

    it "multi-pool : zroot (boot) + zdata (data, mountpoint /data) avec leurs disques et RAID respectifs" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      pools = [
        Beryl::CLI::Scan::PoolSpec.zroot([sample_disk("nvme0n1")], 0),
        Beryl::CLI::Scan::PoolSpec.data("data",
          [sample_disk("sda"), sample_disk("sdb"), sample_disk("sdc"), sample_disk("sdd")], 10),
      ]
      yaml = Beryl::CLI::Scan.render_yaml(host, "quantas", pools)

      # zroot en premier, avec boot: true, pas de mountpoint
      yaml.should contain("zroot:")
      yaml.should contain("boot: true")
      yaml.should contain("/dev/nvme0n1")

      # zdata en second, sans boot, avec mountpoint /data, RAID 10, 4 disques
      yaml.should contain("zdata:")
      yaml.should contain("mountpoint: /data")
      yaml.should contain("raid: 10")
      yaml.should contain("/dev/sda")
      yaml.should contain("/dev/sdb")
      yaml.should contain("/dev/sdc")
      yaml.should contain("/dev/sdd")

      # `boot: true` ne doit apparaître QUE pour zroot (exactement un pool système)
      yaml.scan("boot: true").size.should eq(1)
    end

    it "zroot n'a PAS de mountpoint dans le YAML (le root-fs est géré par l'installeur)" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "loulou", single_zroot([sample_disk]))
      yaml.should_not contain("mountpoint:")
    end

    it "single pool zroot : raid passé dans le PoolSpec est préservé" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "loulou", single_zroot([sample_disk("sda"), sample_disk("sdb")], 1))
      yaml.should contain("zroot:")
      yaml.should contain("boot: true")
      yaml.should contain("raid: 1")
      yaml.should_not contain("zdata:")
    end

    it "n'écrit pas `hostname:` : le nom se déduit du fichier de la fiche" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      yaml = Beryl::CLI::Scan.render_yaml(host, "no", single_zroot([sample_disk]))
      yaml.should_not contain("hostname:")
      YAML.parse(yaml)["freebsd"]["zfs"]["zroot"]["boot"].raw.should be_true
    end

    it "la fusion retire l'ancien `freebsd.hostname` et garde les autres clés freebsd" do
      root = Beryl::Config::Root.load(File.join(FIXTURES, "multi-provider-domain"))
      host = root.resolve("loulou", domain_hint: "initech.example")
      scan_yaml = Beryl::CLI::Scan.render_yaml(host, "no", single_zroot([sample_disk]))
      merged = Beryl::CLI::Scan.merge_scan_into("freebsd:\n  hostname: false\n  users: [admin]\n", scan_yaml)
      fb = YAML.parse(merged)["freebsd"]
      fb["hostname"]?.should be_nil
      fb["users"].as_a.size.should eq(1)
    end
  end

  describe ".quote_bare_yes_no" do
    it "fusion d'une valeur `y` : `\"y\"`, pas `y` nu" do
      merged = Beryl::CLI::Scan.merge_scan_into("note: x\n", %(freebsd:\n  pool: "y"\n))
      merged.should contain(%(pool: "y"))
      YAML.parse(merged)["freebsd"]["pool"].raw.should eq("y")
    end

    it "cite clés et éléments de liste ; laisse les blocs littéraux et les autres valeurs" do
      yaml = "a: y\nl:\n- n\n- - Y\nm:\n  k: N\n  ok: yo\nt: |\n  a: y\n  - n\nu: n\n"
      quoted = Beryl::CLI::Scan.quote_bare_yes_no(yaml)
      quoted.should eq(%(a: "y"\nl:\n- "n"\n- - "Y"\nm:\n  k: "N"\n  ok: yo\nt: |\n  a: y\n  - n\nu: "n"\n))
      YAML.parse(quoted).should eq(YAML.parse(yaml))
    end
  end

  describe ".yaml_scalar" do
    it "laisse nues les chaînes qui se relisent telles quelles" do
      Beryl::CLI::Scan.yaml_scalar("loulou").should eq("loulou")
      Beryl::CLI::Scan.yaml_scalar("ns1.ip-1-2-3.eu").should eq("ns1.ip-1-2-3.eu")
      Beryl::CLI::Scan.yaml_scalar("/dev/nda0").should eq("/dev/nda0")
      Beryl::CLI::Scan.yaml_scalar("AMD EPYC 4344P").should eq("AMD EPYC 4344P")
    end

    it "cite les mots réservés YAML 1.1, les nombres et les caractères spéciaux" do
      %w[no yes on off y n N Yes true false null ~ 123 1.5 #x].each do |word|
        quoted = Beryl::CLI::Scan.yaml_scalar(word)
        quoted.should_not eq(word)
        YAML.parse("k: #{quoted}")["k"].raw.should eq(word)
      end
      ["a: b", "x # y", ""].each do |word|
        YAML.parse("k: #{Beryl::CLI::Scan.yaml_scalar(word)}")["k"].raw.should eq(word)
      end
    end
  end

  describe ".resolve_host_ipv4" do
    it "renvoie l'IP telle quelle si déjà une IPv4 (pas de DNS)" do
      Beryl::CLI::Scan.resolve_host_ipv4("51.210.0.22").should eq("51.210.0.22")
    end
  end

  describe ".merge_scan_into" do
    it "rafraîchit les champs scan et préserve les ajouts de l'opérateur" do
      existing = <<-YAML
        provider: ovh
        ovh:
          service_name: ns-old.eu
        proxy_jump: admin@zsbg.popi.net
        apply_recipes:
          - sshd-vrack-only: {}
        freebsd:
          hostname: bi
          users: [admin, deploy]
          zfs:
            zroot:
              boot: true
              raid: 0
              disks: [/dev/nvme0n1]
        YAML
      scan_yaml = <<-YAML
        provider: ovh
        ovh:
          service_name: ns-new.eu
        freebsd:
          hostname: bi
          zfs:
            zroot:
              boot: true
              raid: 1
              disks:
                - /dev/nvme0n1
                - /dev/nvme1n1
        YAML
      merged = Beryl::CLI::Scan.merge_scan_into(existing, scan_yaml)
      parsed = YAML.parse(merged)
      # préservés
      parsed["apply_recipes"].as_a.size.should eq(1)
      parsed["proxy_jump"].as_s.should eq("admin@zsbg.popi.net")
      parsed["freebsd"]["users"].as_a.size.should eq(2)
      # rafraîchis par scan
      parsed["ovh"]["service_name"].as_s.should eq("ns-new.eu")
      parsed["freebsd"]["zfs"]["zroot"]["raid"].as_i.should eq(1)
      parsed["freebsd"]["zfs"]["zroot"]["disks"].as_a.size.should eq(2)
    end

    it "garde le chiffrement, le profil et le point de montage des pools" do
      existing = <<-YAML
        freebsd:
          zfs:
            zroot:
              boot: true
              disks: [/dev/sda]
              encryption:
                mode: ssh_unlock
              profile: standard
              raid: 0
            zdata:
              disks: [/dev/sdb, /dev/sdc]
              encryption:
                mode: tang
              mountpoint: /srv/data
              raid: 1
            zold:
              disks: [/dev/sdd]
              mountpoint: /old
              raid: 0
        YAML
      scan_yaml = <<-YAML
        freebsd:
          zfs:
            zroot:
              boot: true
              raid: 0
            zdata:
              disks: [/dev/sdd, /dev/sde, /dev/sdf]
              mountpoint: /data
              raid: 5
        YAML
      zfs = YAML.parse(Beryl::CLI::Scan.merge_scan_into(existing, scan_yaml))["freebsd"]["zfs"]
      zfs["zroot"]["encryption"]["mode"].as_s.should eq("ssh_unlock")
      zfs["zroot"]["profile"].as_s.should eq("standard")
      zfs["zroot"]["disks"]?.should be_nil
      zfs["zdata"]["encryption"]["mode"].as_s.should eq("tang")
      zfs["zdata"]["mountpoint"].as_s.should eq("/srv/data")
      zfs["zdata"]["raid"].as_i.should eq(5)
      zfs["zdata"]["disks"].as_a.size.should eq(3)
      zfs["zold"]?.should be_nil

      pools = [Beryl::CLI::Scan::PoolSpec.zroot([sample_disk], 0), Beryl::CLI::Scan::PoolSpec.data("data", [sample_disk], 0)]
      Beryl::CLI::Scan.dropped_pools(existing, pools).should eq(["zold"])
      Beryl::CLI::Scan.dropped_pools("provider: ovh\nfreebsd:\n", pools).should be_empty
    end

    it "fiche à l'ancien format : la gamme rafraîchie prime, prix, baie et IP rangés dans inventory:" do
      existing = <<-YAML
        provider: ovh
        ovh:
          service_name: ns3139679.ip-51-77-217.eu
          commercial_name: KS-C
          rack: GRA0327A07A
          ipv4: 51.77.217.2
          ipv6: "2001:41d0:306:3dc7::1"
          price_eur: 136.69
        YAML
      scan_yaml = <<-YAML
        provider: ovh
        ovh:
          service_name: ns3139679.ip-51-77-217.eu
        inventory:
          commercial_range: KS-C | Intel Xeon E5-1650v2
        YAML
      # Écrit par `Fmt.write`, qui range l'inventaire.
      merged = Beryl::Config::InventoryMigration.migrate(Beryl::CLI::Scan.merge_scan_into(existing, scan_yaml))
      parsed = YAML.parse(merged)
      parsed["ovh"].as_h.keys.map(&.as_s).should eq(["service_name"])
      inv = parsed["inventory"]
      inv["commercial_range"].as_s.should eq("KS-C | Intel Xeon E5-1650v2") # rafraîchi
      inv["rack"].as_s.should eq("GRA0327A07A")
      inv["ipv4"].as_s.should eq("51.77.217.2")
      inv["ipv6"].as_s.should eq("2001:41d0:306:3dc7::1")
      inv["price"]["amount"].as_f.should eq(136.69)
      inv["price"]["currency"].as_s.should eq("EUR")
    end

    it "fusionne le bloc inventory : garde prix, baie et IP posés par --discover" do
      existing = <<-YAML
        provider: ovh
        ovh:
          service_name: ns1.eu
        inventory:
          commercial_range: KS-C
          ipv4: 51.77.217.2
          price:
            amount: 136.69
            currency: EUR
            period_months: 12
          rack: GRA0327A07A
        YAML
      scan_yaml = "provider: ovh\novh:\n  service_name: ns1.eu\ninventory:\n  commercial_range: KS-C | Xeon\n"
      inv = YAML.parse(Beryl::CLI::Scan.merge_scan_into(existing, scan_yaml))["inventory"]
      inv["commercial_range"].as_s.should eq("KS-C | Xeon")
      inv["price"]["period_months"].as_i.should eq(12)
      inv["rack"].as_s.should eq("GRA0327A07A")
    end
  end

  describe ".on_system_disks" do
    it "refuse le disque du rescue, ses partitions et ses liens, pas les autres" do
      conn = RescueConnection.new("sdb1 part\nsdb disk\n")
      paths = ["/dev/sda", "/dev/sdb", "/dev/sdb1", "/dev/disk/by-id/rescue"]
      Beryl::CLI::Scan.on_system_disks(conn, paths).should eq(["/dev/sdb", "/dev/sdb1", "/dev/disk/by-id/rescue"])
    end

    it "rescue en mémoire : rien à refuser" do
      Beryl::CLI::Scan.on_system_disks(RescueConnection.new(""), ["/dev/sda", "/dev/sdb"]).should be_empty
    end
  end

  describe "disque du système en cours (rescue)" do
    disks = [sample_disk("sda", 3_000_000_000_i64), sample_disk("sdb", 80_000_000_000_i64)]

    it ".parse_system_disks : les disques entiers, pas les partitions ni les md" do
      Beryl::CLI::Scan.parse_system_disks("sda1 part\nsda disk\n").should eq(Set{"sda"})
      Beryl::CLI::Scan.parse_system_disks("md1 raid1\nsda1 part\nsda disk\nsdb1 part\nsdb disk\n").should eq(Set{"sda", "sdb"})
      Beryl::CLI::Scan.parse_system_disks("").should be_empty
    end

    it ".installable_disks : écarte le disque du rescue, garde l'ordre des autres" do
      Beryl::CLI::Scan.installable_disks(disks, Set{"sda"}).map(&.name).should eq(["sdb"])
      Beryl::CLI::Scan.installable_disks(disks, Set(String).new).should eq(disks)
    end

    it ".installable_disks : tout garder s'il ne resterait rien" do
      Beryl::CLI::Scan.installable_disks(disks, Set{"sda", "sdb"}).should eq(disks)
    end

    it ".disks_table et .system_disks_note le signalent" do
      lines = Beryl::CLI::Scan.disks_table(disks, Set{"sda"}).lines
      lines[0].should contain("système en cours")
      lines[1].should_not contain("système en cours")
      Beryl::CLI::Scan.system_disks_note(disks, Set{"sda"}).to_s.should contain("sda : disque du système en cours")
      Beryl::CLI::Scan.system_disks_note(disks, Set{"sda", "sdb"}).to_s.should contain("seul(s) disque(s)")
      Beryl::CLI::Scan.system_disks_note(disks, Set(String).new).should be_nil
    end

    it "SYSTEM_DISKS_COMMAND : script sh valide" do
      Process.run("sh", ["-n", "-c", Beryl::CLI::Scan::SYSTEM_DISKS_COMMAND]).success?.should be_true
    end
  end

  describe ".disk_choice_hint" do
    it "cite les vrais noms de disques" do
      candidates = %w[nvme0n1 nvme1n1 nvme2n1].map { |n| sample_disk(n) }
      Beryl::CLI::Scan.disk_choice_hint(candidates).should eq("1,2 | nvme0n1,nvme1n1 | all")
    end

    it "propose en exemple une paire de deux modèles (ADV-3)" do
      Beryl::CLI::Scan.disk_choice_hint(adv3_disks).should eq("1,3 | nvme0n1,nvme2n1 | all")
    end
  end

  describe ".raid10_order" do
    it "alterne les modèles : chaque paire consécutive (un miroir) réunit deux modèles" do
      Beryl::CLI::Scan.raid10_order(adv3_disks).map(&.name).should eq(%w[nvme0n1 nvme2n1 nvme1n1 nvme3n1])
    end

    it "un seul modèle : ordre de détection gardé" do
      disks = %w[nvme0n1 nvme1n1 nvme2n1 nvme3n1].map { |n| model_disk(n, "MICRON") }
      Beryl::CLI::Scan.raid10_order(disks).map(&.name).should eq(%w[nvme0n1 nvme1n1 nvme2n1 nvme3n1])
    end

    it "modèles déséquilibrés : un seul miroir d'un modèle, le plus tard possible" do
      disks = [model_disk("a", "M"), model_disk("b", "M"), model_disk("c", "M"), model_disk("d", "S")]
      Beryl::CLI::Scan.raid10_order(disks).map(&.name).should eq(%w[a d b c])
    end
  end

  describe ".mirror_warnings" do
    it "RAID 1 de deux disques du même modèle alors qu'un autre modèle existe : avertit" do
      pool = adv3_disks[0, 2]
      w = Beryl::CLI::Scan.mirror_warnings("zroot", pool, 1, adv3_disks)
      w.size.should eq 1
      w.first.should contain "nvme0n1 + nvme1n1"
    end

    it "miroir de deux modèles : rien" do
      pool = [adv3_disks[0], adv3_disks[2]]
      Beryl::CLI::Scan.mirror_warnings("zroot", pool, 1, adv3_disks).should be_empty
    end

    it "serveur d'un seul modèle (ah, so) : rien, aucune alternative" do
      disks = %w[nvme0n1 nvme1n1 nvme2n1 nvme3n1].map { |n| model_disk(n, "MICRON") }
      Beryl::CLI::Scan.mirror_warnings("zroot", disks, 10, disks).should be_empty
    end

    it "un autre modèle d'une autre taille ou d'un autre type n'est pas une alternative" do
      hdd = [model_disk("sda", "HGST", 6_000_000_000_000_i64, ssd: false), model_disk("sdb", "HGST", 6_000_000_000_000_i64, ssd: false)]
      nvme = [model_disk("nvme0n1", "SAMSUNG"), model_disk("nvme1n1", "MICRON")]
      Beryl::CLI::Scan.mirror_warnings("zdata", hdd, 1, hdd + nvme).should be_empty
    end

    it "stripe ou raidz : pas concernés" do
      Beryl::CLI::Scan.mirror_warnings("zroot", adv3_disks[0, 2], 0, adv3_disks).should be_empty
    end
  end

  describe ".mix_models" do
    it "réordonne un pool RAID 10 et laisse les autres tels quels" do
      pools = [Beryl::CLI::Scan::PoolSpec.zroot(adv3_disks, 10)]
      Beryl::CLI::Scan.mix_models(pools, adv3_disks).first.disks.map(&.name).should eq(%w[nvme0n1 nvme2n1 nvme1n1 nvme3n1])
      pools = [Beryl::CLI::Scan::PoolSpec.zroot(adv3_disks, 6)]
      Beryl::CLI::Scan.mix_models(pools, adv3_disks).first.disks.map(&.name).should eq(%w[nvme0n1 nvme1n1 nvme2n1 nvme3n1])
    end
  end

  describe ".parse_pool_spec" do
    it "parse `data:sda,sdb,sdc,sdd:10` → pool zdata, mountpoint /data, non-boot" do
      candidates = %w[sda sdb sdc sdd sde].map { |n| sample_disk(n) }
      pool = Beryl::CLI::Scan.parse_pool_spec("data:sda,sdb,sdc,sdd:10", candidates)
      pool.name.should eq("zdata")
      pool.mountpoint.should eq("/data")
      pool.raid.should eq(10)
      pool.boot.should be_false
      pool.disks.map(&.name).should eq(["sda", "sdb", "sdc", "sdd"])
    end

    it "accepte `all` pour prendre tous les disques restants" do
      candidates = [sample_disk("sda"), sample_disk("sdb"), sample_disk("sdc")]
      pool = Beryl::CLI::Scan.parse_pool_spec("data:all:5", candidates)
      pool.disks.map(&.name).should eq(["sda", "sdb", "sdc"])
    end

    it "refuse un RAID impossible avec le nombre de disques choisis" do
      candidates = [sample_disk("sda"), sample_disk("sdb")]
      expect_raises(ArgumentError, /RAID 10 impossible avec 2 disque/) do
        Beryl::CLI::Scan.parse_pool_spec("data:sda,sdb:10", candidates)
      end
    end

    it "refuse un format sans 2 `:` (SHORTNAME:DISKS:RAID requis)" do
      expect_raises(ArgumentError, /SHORTNAME:DISKS:RAID/) do
        Beryl::CLI::Scan.parse_pool_spec("data:sda", [sample_disk])
      end
    end

    it "refuse un RAID inconnu (ex: 42)" do
      expect_raises(ArgumentError, /RAID invalide : "42" — possibles avec 1 disque\(s\) : 0=stripe/) do
        Beryl::CLI::Scan.parse_pool_spec("data:sda:42", [sample_disk])
      end
    end

    it "refuse un RAID non-numérique (ex: abc)" do
      expect_raises(ArgumentError, /RAID invalide : "abc"/) do
        Beryl::CLI::Scan.parse_pool_spec("data:sda:abc", [sample_disk])
      end
    end

    it "refuse un disque qui n'est pas dans les candidates, en listant ceux disponibles" do
      ex = expect_raises(ArgumentError, /disque inconnu : sdz/) do
        Beryl::CLI::Scan.parse_pool_spec("data:sdz:0", [sample_disk("sda"), sample_disk("sdb")])
      end
      ex.message.to_s.should contain("disques disponibles : sda, sdb")
    end

    it "refuse un nom de pool vide" do
      expect_raises(ArgumentError, /nom de pool vide/) do
        Beryl::CLI::Scan.parse_pool_spec(":sda:0", [sample_disk])
      end
    end

    it "refuse un nom avec des caractères invalides (majuscules, espaces, tirets, majuscules, préfixe z)" do
      ["Data", "da ta", "my-data", "1data", "data!"].each do |bad|
        expect_raises(ArgumentError, /nom invalide/) do
          Beryl::CLI::Scan.parse_pool_spec("#{bad}:sda:0", [sample_disk])
        end
      end
    end

    it "refuse `root` (réservé au pool boot zroot)" do
      expect_raises(ArgumentError, /`root` est réservé/) do
        Beryl::CLI::Scan.parse_pool_spec("root:sda:0", [sample_disk])
      end
    end

    it "refuse les dossiers système FreeBSD (via validate_pool_name!)" do
      %w[etc usr var bin boot tmp home lib sbin].each do |reserved|
        expect_raises(ArgumentError, /nom réservé/) do
          Beryl::CLI::Scan.parse_pool_spec("#{reserved}:sda:0", [sample_disk])
        end
      end
    end
  end

  describe "PoolSpec.data" do
    it "construit un pool data avec préfixe z et mountpoint /" do
      pool = Beryl::CLI::Scan::PoolSpec.data("data", [sample_disk("sda")], 0)
      pool.name.should eq("zdata")
      pool.mountpoint.should eq("/data")
      pool.boot.should be_false
    end

    it "préserve le nom court tel quel (cache → zcache, /cache)" do
      pool = Beryl::CLI::Scan::PoolSpec.data("cache", [sample_disk], 0)
      pool.name.should eq("zcache")
      pool.mountpoint.should eq("/cache")
    end
  end

  describe "PoolSpec.zroot" do
    it "nom fixe `zroot`, boot: true, mountpoint nil (géré par l'installeur)" do
      pool = Beryl::CLI::Scan::PoolSpec.zroot([sample_disk], 0)
      pool.name.should eq("zroot")
      pool.boot.should be_true
      pool.mountpoint.should be_nil
    end
  end

  describe ".validate_pool_name!" do
    it "accepte les noms courts conventionnels (sans préfixe z)" do
      %w[data cache backup logs archive01 my_data save web].each do |ok|
        # doit passer sans raise
        Beryl::CLI::Scan.validate_pool_name!(ok)
      end
    end

    it "refuse majuscules, espaces, tirets, et début par un chiffre" do
      ["Data", "my data", "my-data", "1data", "data!", " ", "", "DATA"].each do |bad|
        expect_raises(ArgumentError, /nom invalide/) do
          Beryl::CLI::Scan.validate_pool_name!(bad)
        end
      end
    end

    # Sécurité critique : un pool data dont le nom court correspond
    # à un dossier FreeBSD de premier niveau écraserait l'OS au
    # montage. Refus ferme.
    it "refuse les noms qui écraseraient un dossier système FreeBSD" do
      # Liste tirée d'un `ls -l /` sur FreeBSD 15.
      %w[bin boot dev etc home lib libexec media mnt net
        proc rescue sbin sys tmp usr var zroot].each do |reserved|
        ex = expect_raises(ArgumentError, /nom réservé/) do
          Beryl::CLI::Scan.validate_pool_name!(reserved)
        end
        ex.message.to_s.should contain("/#{reserved}")
        ex.message.to_s.should contain("casserait l'OS")
      end
    end
  end

  describe ".validate_raid_for!" do
    it "accepte un niveau réalisable avec ce nombre de disques" do
      Beryl::CLI::Scan.validate_raid_for!("1", 2).should eq(1)
      Beryl::CLI::Scan.validate_raid_for!("10", 4).should eq(10)
    end

    it "refuse un niveau impossible en citant les niveaux possibles" do
      ex = expect_raises(ArgumentError) { Beryl::CLI::Scan.validate_raid_for!("6", 2) }
      ex.message.not_nil!.should contain("RAID 6 impossible avec 2 disque(s) — possibles : 0=stripe, 1=mirror")
      expect_raises(ArgumentError) { Beryl::CLI::Scan.validate_raid_for!("10", 5) }
    end

    it "réponse illisible ou niveau inconnu : ne cite que les niveaux possibles" do
      ex = expect_raises(ArgumentError) { Beryl::CLI::Scan.validate_raid_for!("o", 2) }
      ex.message.not_nil!.should eq(%(RAID invalide : "o" — possibles avec 2 disque(s) : 0=stripe, 1=mirror))
      ex = expect_raises(ArgumentError) { Beryl::CLI::Scan.validate_raid_for!("42", 3) }
      ex.message.not_nil!.should contain("possibles avec 3 disque(s) : 0=stripe, 1=mirror, 5=raidz")
      ex.message.not_nil!.should_not contain("10")
    end
  end

  describe ".default_raid" do
    it "miroir sur deux disques, RAID 10 sur un nombre pair à partir de 4, stripe sinon" do
      Beryl::CLI::Scan.default_raid(1).should eq 0
      Beryl::CLI::Scan.default_raid(2).should eq 1
      Beryl::CLI::Scan.default_raid(3).should eq 0
      Beryl::CLI::Scan.default_raid(4).should eq 10
      Beryl::CLI::Scan.default_raid(5).should eq 0
      Beryl::CLI::Scan.default_raid(8).should eq 10
    end

    it "le défaut fait toujours partie des niveaux possibles" do
      (1..12).each { |n| Beryl::Config::Zpool.possible_levels(n).should contain(Beryl::CLI::Scan.default_raid(n)) }
    end
  end

  describe ".stripe_warning" do
    it "avertit pour un zroot en stripe sur plusieurs disques" do
      w = Beryl::CLI::Scan.stripe_warning("zroot", 4, 0).not_nil!
      w.should contain("AUCUNE redondance")
      w.should contain("possibles ici : 1=mirror, 5=raidz, 6=raidz2, 10=mirror_stripe.")
    end

    it "propose seulement les niveaux possibles pour le nombre de disques" do
      Beryl::CLI::Scan.stripe_warning("zroot", 2, 0).not_nil!.should contain("possibles ici : 1=mirror.")
      Beryl::CLI::Scan.stripe_warning("zroot", 3, 0).not_nil!.should contain("possibles ici : 1=mirror, 5=raidz.")
      Beryl::CLI::Scan.stripe_warning("zroot", 5, 0).not_nil!.should contain("possibles ici : 1=mirror, 5=raidz, 6=raidz2, 7=raidz3.")
    end

    it "se tait pour un seul disque, un niveau redondant ou un pool de données" do
      Beryl::CLI::Scan.stripe_warning("zroot", 1, 0).should be_nil
      Beryl::CLI::Scan.stripe_warning("zroot", 4, 6).should be_nil
      Beryl::CLI::Scan.stripe_warning("zcache", 4, 0).should be_nil
    end
  end

  describe ".validate_raid!" do
    it "accepte les niveaux supportés" do
      [0, 1, 5, 6, 7, 10].each do |n|
        Beryl::CLI::Scan.validate_raid!(n.to_s).should eq(n)
      end
    end

    it "refuse une valeur non-numérique avec message explicite" do
      ex = expect_raises(ArgumentError, /RAID invalide/) do
        Beryl::CLI::Scan.validate_raid!("abc")
      end
      ex.message.to_s.should contain("0, 1, 5, 6, 7, 10")
    end

    it "refuse un niveau RAID inconnu (ex: 2, 42)" do
      [2, 3, 4, 8, 42].each do |n|
        expect_raises(ArgumentError, /RAID #{n} non supporté/) do
          Beryl::CLI::Scan.validate_raid!(n.to_s)
        end
      end
    end

    it "accepte des espaces autour (strip)" do
      Beryl::CLI::Scan.validate_raid!("  1 ").should eq(1)
    end
  end

  describe ".disk_inventory_warning" do
    # Cas in vivo ns3207652 : 2 NVMe + 2 HDD déclarés par OVH, mais un NVMe
    # mort n'est pas énuméré → l'OS ne voit qu'1 NVMe + 2 HDD.
    it "alerte quand l'OS voit moins de disques que l'inventaire provider" do
      inv = Beryl::DiskInventory.new(flash: 2, spinning: 2, total: 4)
      detected = [
        Beryl::CLI::Scan::Disk.new(name: "nvme0n1", size_bytes: 512_000_000_000_i64, model: "Samsung", is_ssd: true, transport: "nvme"),
        Beryl::CLI::Scan::Disk.new(name: "sda", size_bytes: 6_000_000_000_000_i64, model: "HGST", is_ssd: false, transport: "sata"),
        Beryl::CLI::Scan::Disk.new(name: "sdb", size_bytes: 6_000_000_000_000_i64, model: "HGST", is_ssd: false, transport: "sata"),
      ]
      msg = Beryl::CLI::Scan.disk_inventory_warning(inv, detected)
      msg.should_not be_nil
      msg.not_nil!.should contain("déclare 4")
      msg.not_nil!.should contain("n'en voit que 3")
      msg.not_nil!.should contain("DÉFAILLANT")
    end

    it "ne dit rien quand l'OS voit tous les disques déclarés" do
      inv = Beryl::DiskInventory.new(flash: 2, spinning: 2, total: 4)
      detected = [
        Beryl::CLI::Scan::Disk.new(name: "nvme0n1", size_bytes: 512_000_000_000_i64, model: "x", is_ssd: true, transport: "nvme"),
        Beryl::CLI::Scan::Disk.new(name: "nvme1n1", size_bytes: 512_000_000_000_i64, model: "x", is_ssd: true, transport: "nvme"),
        Beryl::CLI::Scan::Disk.new(name: "sda", size_bytes: 6_000_000_000_000_i64, model: "x", is_ssd: false, transport: "sata"),
        Beryl::CLI::Scan::Disk.new(name: "sdb", size_bytes: 6_000_000_000_000_i64, model: "x", is_ssd: false, transport: "sata"),
      ]
      Beryl::CLI::Scan.disk_inventory_warning(inv, detected).should be_nil
    end

    it "ne dit rien si l'OS voit autant ou plus de disques que déclaré" do
      inv = Beryl::DiskInventory.new(flash: 1, spinning: 0, total: 1)
      Beryl::CLI::Scan.disk_inventory_warning(inv, [sample_disk("nvme0n1")]).should be_nil
    end

    # INFRA-3 : 4x960 SSD derrière un MegaRAID → 1 volume logique sda.
    it "explique (sans alarmer) quand un contrôleur RAID matériel masque les disques" do
      inv = Beryl::DiskInventory.new(flash: 4, spinning: 0, total: 4)
      detected = [
        Beryl::CLI::Scan::Disk.new(name: "sda", size_bytes: 1_920_000_000_000_i64, model: "AVAGO MR9363-4i", is_ssd: false, transport: ""),
      ]
      msg = Beryl::CLI::Scan.disk_inventory_warning(inv, detected)
      msg.should_not be_nil
      msg.not_nil!.should contain("RAID matériel")
      msg.not_nil!.should_not contain("DÉFAILLANT")
    end
  end

  describe "Disk#hardware_raid?" do
    it "faux pour le disque virtuel d'un VPS (« QEMU HARDDISK »)" do
      model_disk("sda", "QEMU QEMU HARDDISK").hardware_raid?.should be_false
    end

    it "vrai pour les volumes logiques d'une carte (expressions entières)" do
      ["HPE LOGICAL VOLUME", "DELL PERC H730", "Virtual Disk"].each do |model|
        model_disk("sda", model).hardware_raid?.should be_true
      end
    end

    it "reconnaît un volume de contrôleur RAID matériel (MegaRAID)" do
      Beryl::CLI::Scan::Disk.new(name: "sda", size_bytes: 1_920_000_000_000_i64, model: "AVAGO MR9363-4i", is_ssd: false, transport: "").hardware_raid?.should be_true
    end
    it "ne confond pas un SSD/NVMe normal" do
      Beryl::CLI::Scan::Disk.new(name: "nvme0n1", size_bytes: 512_000_000_000_i64, model: "Samsung MZVL2512HCJQ", is_ssd: true, transport: "nvme").hardware_raid?.should be_false
    end
  end

  describe ".resolve_disk_selection" do
    it "accepte `all` (casse ignorée) et retourne tous les disques" do
      disks = [sample_disk("sda"), sample_disk("sdb")]
      Beryl::CLI::Scan.resolve_disk_selection(disks, "all").size.should eq(2)
      Beryl::CLI::Scan.resolve_disk_selection(disks, "ALL").size.should eq(2)
    end

    it "résout par index 1-based" do
      disks = [sample_disk("sda"), sample_disk("sdb"), sample_disk("sdc")]
      result = Beryl::CLI::Scan.resolve_disk_selection(disks, "1,3")
      result.map(&.name).should eq(["sda", "sdc"])
    end

    it "résout par nom" do
      disks = [sample_disk("sda"), sample_disk("sdb")]
      result = Beryl::CLI::Scan.resolve_disk_selection(disks, "sdb")
      result.map(&.name).should eq(["sdb"])
    end

    it "index hors bornes : message avec la plage valide" do
      disks = [sample_disk("sda"), sample_disk("sdb"), sample_disk("sdc")]
      ex = expect_raises(ArgumentError, /index disque invalide : 42/) do
        Beryl::CLI::Scan.resolve_disk_selection(disks, "42")
      end
      ex.message.to_s.should contain("attendu : 1 à 3")
    end

    it "index 0 refusé (les indexes sont 1-based dans le prompt)" do
      disks = [sample_disk("sda")]
      expect_raises(ArgumentError, /index disque invalide : 0/) do
        Beryl::CLI::Scan.resolve_disk_selection(disks, "0")
      end
    end

    it "nom inconnu : message avec la liste des disponibles" do
      disks = [sample_disk("sda"), sample_disk("sdb")]
      ex = expect_raises(ArgumentError, /disque inconnu : sdz/) do
        Beryl::CLI::Scan.resolve_disk_selection(disks, "sdz")
      end
      ex.message.to_s.should contain("disques disponibles : sda, sdb")
    end

    it "doublon dans la sélection (index et nom pointent vers le même) : refusé" do
      disks = [sample_disk("sda"), sample_disk("sdb")]
      expect_raises(ArgumentError, /doublon/) do
        Beryl::CLI::Scan.resolve_disk_selection(disks, "1,sda")
      end
    end

    it "doublon direct (ex: 1,1) : refusé" do
      disks = [sample_disk("sda"), sample_disk("sdb")]
      expect_raises(ArgumentError, /doublon/) do
        Beryl::CLI::Scan.resolve_disk_selection(disks, "1,1")
      end
    end

    it "mix index + nom dans la même sélection" do
      disks = [sample_disk("sda"), sample_disk("sdb"), sample_disk("sdc")]
      result = Beryl::CLI::Scan.resolve_disk_selection(disks, "1,sdc")
      result.map(&.name).should eq(["sda", "sdc"])
    end

    it "réponse vide = Aborted (l'opérateur refuse explicitement)" do
      expect_raises(Beryl::CLI::Scan::Aborted) do
        Beryl::CLI::Scan.resolve_disk_selection([sample_disk], "")
      end
    end

    it "tous les tokens en whitespace = Aborted (après strip : résultat vide)" do
      # `,, ,` → après strip et reject(empty), il reste 0 tokens → Aborted
      expect_raises(Beryl::CLI::Scan::Aborted) do
        Beryl::CLI::Scan.resolve_disk_selection([sample_disk], ",, ,")
      end
    end
  end

  describe ".resolve_write_target" do
    # Règle ADR-014 : le chemin d'un host YAML est
    # `<config_root>/<société>/<domaine>/<host>.yml`. Le segment
    # société est obligatoire (sinon on perd la multi-société).
    it "construit <config_root>/<société>/<domaine>/<host>.yml en mode auto" do
      result = Beryl::CLI::Scan.resolve_write_target(
        explicit: nil, auto: true,
        config_root: "/tmp/.config/beryl", account_name: "initech",
        domain_name: "initech.example", short: "loulou",
      )
      result.should eq("/tmp/.config/beryl/initech/initech.example/loulou.host.yml")
    end

    it "serveur rangé dans un groupe : sa fiche réécrite sur place, pas doublée" do
      result = Beryl::CLI::Scan.resolve_write_target(
        explicit: nil, auto: true,
        config_root: "/tmp/.config/beryl", account_name: "initech",
        domain_name: "initech.example", short: "loulou",
        existing: "/tmp/.config/beryl/initech/initech.example/web/loulou.host.yml",
      )
      result.should eq("/tmp/.config/beryl/initech/initech.example/web/loulou.host.yml")
    end

    it "nom court changé (--hostname) : nouvelle fiche à la racine du domaine" do
      result = Beryl::CLI::Scan.resolve_write_target(
        explicit: nil, auto: true,
        config_root: "/tmp/.config/beryl", account_name: "initech",
        domain_name: "initech.example", short: "lou",
        existing: "/tmp/.config/beryl/initech/initech.example/web/loulou.host.yml",
      )
      result.should eq("/tmp/.config/beryl/initech/initech.example/lou.host.yml")
    end

    it "retourne le chemin explicite quand fourni (write_path gagne)" do
      result = Beryl::CLI::Scan.resolve_write_target(
        explicit: "/custom/path.yml", auto: true,
        config_root: "/tmp/.config/beryl", account_name: "initech",
        domain_name: "initech.example", short: "loulou",
      )
      result.should eq("/custom/path.yml")
    end

    it "retourne nil quand ni --write ni --write-to ne sont passés" do
      result = Beryl::CLI::Scan.resolve_write_target(
        explicit: nil, auto: false,
        config_root: "/tmp/.config/beryl", account_name: "initech",
        domain_name: "initech.example", short: "loulou",
      )
      result.should be_nil
    end
  end

  describe ".rerun_with_write" do
    # Le mode suggestion affiche le YAML à l'écran et propose la commande
    # à relancer pour que beryl écrive lui-même le fichier. Standard
    # Initech : toute interaction qui suggère un état suivant doit
    # proposer la commande précise à copier-coller.
    it "ajoute --apply quand il n'est pas déjà dans les args" do
      args = ["initech/ns3156789.ip-51-83-6.eu", "--hostname=loulou", "--raid=0"]
      result = Beryl::CLI::Scan.rerun_with_write(args, "loulou")
      result.should contain("--apply")
      result.should contain("initech/ns3156789.ip-51-83-6.eu")
      result.should contain("--hostname=loulou")
      result.should contain("--raid=0")
    end

    it "n'ajoute pas --hostname si déjà présent (forme longue)" do
      args = ["host", "--hostname=loulou"]
      Beryl::CLI::Scan.rerun_with_write(args, "loulou").should_not contain("--hostname=loulou --hostname=loulou")
    end

    it "n'ajoute pas --hostname si déjà présent (forme courte -H)" do
      args = ["host", "-H", "loulou"]
      result = Beryl::CLI::Scan.rerun_with_write(args, "loulou")
      # La forme courte d'origine reste, pas de conversion vers --hostname
      result.scan("--hostname=").size.should eq(0)
    end

    it "ajoute --hostname=<short> quand absent (évite le re-prompt)" do
      args = ["host", "--raid=0"]
      Beryl::CLI::Scan.rerun_with_write(args, "loulou").should contain("--hostname=loulou")
    end

    it "ne duplique pas --apply si déjà passé" do
      args = ["host", "--apply"]
      result = Beryl::CLI::Scan.rerun_with_write(args, "loulou")
      result.scan("--apply").size.should eq(1)
    end
  end

  describe ".discover_short_name" do
    it "utilise le displayName OVH tel quel quand il est déjà un slug" do
      Beryl::CLI::Scan.discover_short_name("adi", "ns3256068.ip-79-137-99.eu").should eq("adi")
    end

    it "slugifie un displayName avec espaces/majuscules" do
      Beryl::CLI::Scan.discover_short_name("Web Server 01", "ns1.ip-1-2-3.eu").should eq("web-server-01")
    end

    it "retombe sur new-<ns> quand le displayName est absent" do
      Beryl::CLI::Scan.discover_short_name(nil, "ns3256068.ip-79-137-99.eu").should eq("new-ns3256068")
    end

    it "retombe sur new-<ns> quand le displayName est vide" do
      Beryl::CLI::Scan.discover_short_name("   ", "ns42.ip-9-9-9.eu").should eq("new-ns42")
    end

    it "réduit un displayName FQDN du domaine cible à son nom court" do
      Beryl::CLI::Scan.discover_short_name("tika.initech.example", "ns1.ip-1-2-3.eu", "initech.example").should eq("tika")
      Beryl::CLI::Scan.discover_short_name("Tika.Initech.example.", "ns1.ip-1-2-3.eu", "initech.example").should eq("tika")
    end

    it "garde un FQDN d'un autre domaine en entier (slugifié)" do
      Beryl::CLI::Scan.discover_short_name("qwert.yuiop.ovh", "ns1.ip-1-2-3.eu", "initech.example").should eq("qwert-yuiop-ovh")
    end
  end

  describe "AccountUtils.host_ref" do
    existing = [
      {account: "globex", domain: "globex.example", short: "tika"},
      {account: "initech", domain: "initech-org.example", short: "fiona"},
    ]

    it "nom court seul quand il est unique" do
      Beryl::CLI::AccountUtils.host_ref("loulou", "initech", "initech.example", existing).should eq("loulou")
    end

    it "société/nom quand une autre société a le même nom" do
      Beryl::CLI::AccountUtils.host_ref("tika", "initech", "initech.example", existing).should eq("initech/tika")
    end

    it "société/domaine/nom quand un autre domaine de la société a le même nom" do
      Beryl::CLI::AccountUtils.host_ref("fiona", "initech", "initech.example", existing).should eq("initech/initech.example/fiona")
    end
  end

  describe ".discover_next_steps" do
    it "cite les noms des hosts : rescue PUIS scan --apply" do
      out = Beryl::CLI::Scan.discover_next_steps("initech", ["tika", "initech/loulou"], false)
      out.should contain("beryl rescue tika --apply && beryl scan tika --apply")
      out.should contain("beryl rescue initech/loulou --apply && beryl scan initech/loulou --apply")
      out.should contain("REDÉMARRAGE")
      out.should_not contain("<host>")
      out.should_not contain("--discover")
    end

    it "en dry-run, indique d'abord comment écrire les squelettes" do
      out = Beryl::CLI::Scan.discover_next_steps("initech", ["tika"], true)
      out.lines.first.should eq("Pour écrire ces squelettes : beryl scan --discover initech --apply")
    end

    it "ne dit rien quand il n'y a aucun host" do
      Beryl::CLI::Scan.discover_next_steps("initech", [] of String, true).should eq("")
    end
  end
end
