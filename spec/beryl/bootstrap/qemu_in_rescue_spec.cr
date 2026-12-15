require "../../spec_helper"

private def user_admin(keys = ["ssh-ed25519 AAAA test@laptop"])
  Beryl::Bootstrap::UserSpec.new(
    name: "admin",
    primary_group: "www",
    secondary_groups: ["wheel"],
    shell: "/bin/csh",
    ssh_keys: keys,
  )
end

private def make_bootstrap(**overrides) : Beryl::Bootstrap::QemuInRescue
  # Valeurs explicites pour les tests : en prod, ces trois champs
  # viennent de `Beryl::Bootstrap::MfsBSDRelease.latest` (détection
  # dynamique GitHub). Ici on fige pour isoler le comportement.
  defaults = {
    rescue_conn:     SSH::Connection.new(host: "srv.example.com"),
    disks:           ["/dev/sda"],
    hostname:        "srv.example.com",
    users:           [user_admin],
    freebsd_version: "14.2",
    mfsbsd_version:  "14.2",
    abi:             "FreeBSD:14:amd64",
  }
  Beryl::Bootstrap::QemuInRescue.new(**defaults.merge(overrides))
end

describe Beryl::Bootstrap::UserSpec do
  it "valide que les clés SSH ne sont pas vides" do
    u = Beryl::Bootstrap::UserSpec.new(
      name: "admin", primary_group: "www", secondary_groups: %w[wheel],
      shell: "/bin/csh", ssh_keys: [] of String,
    )
    expect_raises(ArgumentError, /ssh_keys vide/) { u.validate! }
  end

  it "rend un TSV compact name|g|G,G|shell|key1,key2" do
    u = Beryl::Bootstrap::UserSpec.new(
      name: "admin", primary_group: "www", secondary_groups: %w[wheel staff],
      shell: "/bin/csh", ssh_keys: ["ssh-ed25519 AAAA", "ssh-rsa BBBB"],
    )
    u.to_tsv.should eq("admin|www|wheel,staff|/bin/csh|ssh-ed25519 AAAA,ssh-rsa BBBB")
  end
end

describe Beryl::Bootstrap::DataPoolSpec do
  describe "#validate!" do
    it "refuse un name vide" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "", raid: 0, disks: ["/dev/sdb"], mountpoint: "/data")
      expect_raises(ArgumentError, /name vide/) { dp.validate! }
    end

    it "refuse disks vide" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "zdata", raid: 0, disks: [] of String, mountpoint: "/data")
      expect_raises(ArgumentError, /disks vide/) { dp.validate! }
    end

    it "refuse un mountpoint vide" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "zdata", raid: 0, disks: ["/dev/sdb"], mountpoint: "")
      expect_raises(ArgumentError, /mountpoint vide/) { dp.validate! }
    end

    it "délègue la validation RAID à Zpool (parité RAID 10 impaire)" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 10,
        disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde", "/dev/sdf"],
        mountpoint: "/data",
      )
      expect_raises(Beryl::Config::Zpool::InvalidDiskCount, /PAIR/) { dp.validate! }
    end

    it "délègue la validation RAID à Zpool (min disques insuffisants)" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 5, disks: ["/dev/sdb", "/dev/sdc"], mountpoint: "/data",
      )
      expect_raises(Beryl::Config::Zpool::InvalidDiskCount, /minimum 3/) { dp.validate! }
    end
  end

  describe "#vdev_spec" do
    it "raid 0 = devices en stripe implicite" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "z", raid: 0, disks: ["/dev/sdb", "/dev/sdc"], mountpoint: "/d")
      dp.vdev_spec(["vtbd2", "vtbd3"]).should eq("vtbd2 vtbd3")
    end

    it "raid 1 = mirror" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "z", raid: 1, disks: ["/dev/sdb", "/dev/sdc"], mountpoint: "/d")
      dp.vdev_spec(["vtbd2", "vtbd3"]).should eq("mirror vtbd2 vtbd3")
    end

    it "raid 5 = raidz" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "z", raid: 5, disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd"], mountpoint: "/d")
      dp.vdev_spec(["vtbd2", "vtbd3", "vtbd4"]).should eq("raidz vtbd2 vtbd3 vtbd4")
    end

    it "raid 10 = paires mirror consécutives" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "z", raid: 10,
        disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde"],
        mountpoint: "/d",
      )
      dp.vdev_spec(["vtbd2", "vtbd3", "vtbd4", "vtbd5"]).should eq("mirror vtbd2 vtbd3 mirror vtbd4 vtbd5")
    end

    it "lève si le nombre de devices ne correspond pas au nombre de disques" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(name: "z", raid: 1, disks: ["/dev/sdb", "/dev/sdc"], mountpoint: "/d")
      expect_raises(ArgumentError, /devices/) { dp.vdev_spec(["vtbd2"]) }
    end
  end
end

describe Beryl::Bootstrap::QemuInRescue do
  describe "#initialize" do
    it "refuse disks vide" do
      expect_raises(ArgumentError, /disks/) do
        Beryl::Bootstrap::QemuInRescue.new(
          rescue_conn: SSH::Connection.new(host: "x"),
          disks: [] of String, hostname: "srv", users: [user_admin],
          freebsd_version: "14.2", mfsbsd_version: "14.2", abi: "FreeBSD:14:amd64",
        )
      end
    end

    it "refuse users vide" do
      expect_raises(ArgumentError, /users/) do
        Beryl::Bootstrap::QemuInRescue.new(
          rescue_conn: SSH::Connection.new(host: "x"),
          disks: ["/dev/sda"], hostname: "srv", users: [] of Beryl::Bootstrap::UserSpec,
          freebsd_version: "14.2", mfsbsd_version: "14.2", abi: "FreeBSD:14:amd64",
        )
      end
    end

    it "refuse un hostname vide" do
      expect_raises(ArgumentError, /hostname/) do
        Beryl::Bootstrap::QemuInRescue.new(
          rescue_conn: SSH::Connection.new(host: "x"),
          disks: ["/dev/sda"], hostname: "", users: [user_admin],
          freebsd_version: "14.2", mfsbsd_version: "14.2", abi: "FreeBSD:14:amd64",
        )
      end
    end

    it "refuse une RAM QEMU insuffisante" do
      expect_raises(ArgumentError, /qemu_ram_mb/) do
        make_bootstrap(qemu_ram_mb: 512)
      end
    end

    it "refuse un raid inconnu" do
      expect_raises(ArgumentError, /raid invalide/) do
        make_bootstrap(raid: "raid42")
      end
    end

    it "accepte les valeurs ZFS valides (stripe/mirror/raidz*)" do
      %w[stripe mirror raidz raidz2 raidz3].each do |r|
        make_bootstrap(raid: r).raid.should eq(r)
      end
    end

    it "refuse un install_type invalide" do
      expect_raises(ArgumentError, /install_type invalide/) do
        make_bootstrap(install_type: "tar_manual")
      end
    end

    it "accepte install_type: distribution_sets (défaut)" do
      make_bootstrap.install_type.should eq("distribution_sets")
      make_bootstrap(install_type: "distribution_sets").install_type.should eq("distribution_sets")
    end

    it "accepte install_type: packages — pkgbase Phase 2 (parité : multi-disque, RAID, pools data, packages)" do
      make_bootstrap(install_type: "packages").install_type.should eq("packages")
      make_bootstrap(install_type: "packages", disks: ["/dev/sda", "/dev/sdb"], raid: "mirror")
        .install_type.should eq("packages")
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 0, disks: ["/dev/sdc", "/dev/sdd"], mountpoint: "/data")
      make_bootstrap(install_type: "packages", data_pools: [dp]).data_pools.size.should eq(1)
      # Packages additionnels : désormais ACCEPTÉS (installés au bootstrap, parité tarball).
      make_bootstrap(install_type: "packages", packages: ["sudo", "zsh"]).packages.should eq(["sudo", "zsh"])
    end

    it "pkgbase : RAID 10 du pool boot — 4 disques, miroirs de paires consécutives" do
      sh = make_bootstrap(
        install_type: "packages", raid: "mirror_stripe",
        disks: ["/dev/nvme0n1", "/dev/nvme2n1", "/dev/nvme1n1", "/dev/nvme3n1"],
      ).render_install_pkgbase
      sh.should contain(%(BOOT_RAID="mirror_stripe"))
      sh.should contain("/dev/vtbd1 /dev/vtbd2 /dev/vtbd3 /dev/vtbd4")
      sh.should contain("mirror_stripe) BOOT_VDEV=$(mirror_pairs ${ZFS_LABELS})")
    end

    it "RAID 10 du pool boot refusé avec bsdinstall (distribution_sets)" do
      expect_raises(ArgumentError, /install_type packages seulement/) do
        make_bootstrap(raid: "mirror_stripe", disks: ["/dev/sda", "/dev/sdb", "/dev/sdc", "/dev/sdd"])
      end
    end

    it "pkgbase : le dépôt suit la version à installer, pas mfsBSD (15.1 via mfsBSD 15.0)" do
      sh = make_bootstrap(install_type: "packages", freebsd_version: "15.1", mfsbsd_version: "15.0").render_install_pkgbase
      sh.should contain("/${ABI}/base_release_1")
      sh.should_not contain("base_release_0")
    end

    it "rend install-pkgbase.sh multi-disque + users + packages + root COUPÉ (placeholders substitués)" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 0, disks: ["/dev/sdc", "/dev/sdd"], mountpoint: "/data")
      sh = make_bootstrap(
        install_type: "packages", abi: "FreeBSD:15:amd64",
        disks: ["/dev/sda", "/dev/sdb"], raid: "mirror", data_pools: [dp],
        packages: ["sudo", "zsh", "curl", "git"], sudoers: ["%wheel ALL=(ALL) NOPASSWD:ALL"],
      ).render_install_pkgbase
      # Plus aucun placeholder résiduel.
      %w[__BOOT_DISKS__ __BOOT_RAID__ __USERS_TSV_B64__ __PACKAGES__ __SUDOERS_B64__ __DATA_POOLS_SCRIPT_B64__ __SYSTEM_DATASETS_SCRIPT_B64__ __ROOT_KEYS_B64__ __ABI__ __BASE_RELEASE__].each do |ph|
        sh.should_not contain(ph)
      end
      # Sans profil Option I : root reste COUPÉ (durcissement historique).
      sh.should contain("PermitRootLogin no")
      # Boot multi-disque mirror.
      sh.should contain("/dev/vtbd1 /dev/vtbd2")
      sh.should contain(%(BOOT_RAID="mirror"))
      # Packages installés au bootstrap.
      sh.should contain(%(PACKAGES="sudo zsh curl git"))
      # SÉCURITÉ : root SSH coupé d'emblée, aucun accès root.
      sh.should contain("PermitRootLogin no")
      sh.should_not contain("PermitRootLogin prohibit-password")
      # Le fix in vivo : clés du base, pas des ports.
      sh.should contain("/usr/share/keys/pkgbase-")
      # users TSV + data pools (base64) injectés, non vides.
      sh.should_not contain(%(USERS_TSV_B64=""))
      sh.should_not contain(%(DATA_POOLS_SCRIPT_B64=""))
    end

    it "le driver porte le type d'install et le chemin pkgbase" do
      sh = make_bootstrap(install_type: "packages").render_rescue_run_vm
      sh.should contain(%(INSTALL_TYPE="packages"))
      sh.should contain("install-pkgbase.sh")
    end

    it "pkgbase : le driver attend la fin de QEMU après poweroff avant de rendre la main" do
      sh = make_bootstrap(install_type: "packages").render_rescue_run_vm
      branch = sh[sh.index!(%(if [ "$INSTALL_TYPE" = "packages" ]))..]
      branch = branch[0, branch.index!("\nfi\n")]
      branch.index!("poweroff").should be < branch.index!("wait_qemu_end")
    end

    it "pkgbase serveur : aucune ligne ajoutée à loader.conf" do
      sh = make_bootstrap(install_type: "packages").render_install_pkgbase
      sh.should contain(%(LOADER_EXTRA_B64=""))
    end

    it "tarball sans profil Option I : root COUPÉ (clés root vides, drop-in posé)" do
      # NB : "prohibit-password" est TOUJOURS dans le texte (les deux branches du
      # `if` shell sont présentes ; seul $PERMIT_ROOT est résolu au RUN). La preuve
      # profil/non-profil est la VALEUR substituée de ROOT_KEYS_B64 (vide ici).
      sh = make_bootstrap.render_rescue_run_vm
      sh.should_not contain("__ROOT_KEYS_B64__")
      sh.should contain("PermitRootLogin $PERMIT_ROOT") # le drop-in sshd est posé
      sh.should contain(%(ROOT_KEYS_B64=''))            # clés root vides hors profil
    end

    it "injecte les datasets système C+ dans les DEUX templates (profil: standard)" do
      key = "deadbeef" * 8
      pool = Beryl::Config::Pool.new(
        name: "zroot", boot: true, raid: 0, disks: ["/dev/sda"], profile: "standard",
      )
      bs = make_bootstrap(
        system_datasets: pool.system_datasets,
        encryption_root: pool.encryption_root,
        system_datasets_key_hex: key,
      )
      # Placeholders substitués partout (un résidu casserait le script shell).
      bs.render_rescue_run_vm.should_not contain("__SYSTEM_DATASETS_SCRIPT_B64__")
      bs.render_rescue_run_vm.should_not contain("__ROOT_KEYS_B64__")
      bs.render_install_pkgbase.should_not contain("__SYSTEM_DATASETS_SCRIPT_B64__")
      bs.render_install_pkgbase.should_not contain("__ROOT_KEYS_B64__")
      # pkgbase : branche conditionnelle C+ (remplace le /home clair).
      bs.render_install_pkgbase.should contain("Datasets système chiffrés (profil C+)")
      # Porte de secours fail-safe (PARITÉ tarball + pkgbase) : root clé-seule
      # + clés dans /root clair, dans les DEUX templates.
      [bs.render_install_pkgbase, bs.render_rescue_run_vm].each do |sh|
        sh.should contain("forced-commands-only")
        sh.should_not contain("prohibit-password")
        sh.should contain("/mnt/root/.ssh/authorized_keys")
        sh.should_not contain(%(ROOT_KEYS_B64="")) # clés root injectées (non vide)
        sh.should_not contain(%(ROOT_KEYS_B64=''))
        # Commande imposée posée, clés publiques en clair pour admin.
        sh.should_not contain("__UNLOCK_GATE_B64__")
        sh.should contain("/mnt/usr/local/sbin/beryl-unlock")
        sh.should contain("AuthorizedKeysFile .ssh/authorized_keys /etc/ssh/authorized_keys/%u")
        sh.should contain("/mnt/etc/ssh/authorized_keys")
      end
      # Chaque clé root est restreinte à la commande imposée.
      # Fin de ligne finale : un ajout ultérieur (>>) ne se colle pas à la dernière clé.
      Base64.decode_string(bs.root_authorized_keys_b64).should end_with("\n")
      Base64.decode_string(bs.root_authorized_keys_b64).each_line do |l|
        l.should start_with(%(restrict,command="/usr/local/sbin/beryl-unlock" ssh-))
      end
      Base64.decode_string(bs.unlock_gate_b64).should contain("SSH_ORIGINAL_COMMAND")
    end

    it "clé d'hôte fournie : posée dans /mnt/etc/ssh et seule présentée (les deux templates)" do
      pair = Beryl::HostKey::Pair.new("-----BEGIN OPENSSH PRIVATE KEY-----\nxx\n", "ssh-ed25519 AAAA root@h")
      bs = make_bootstrap(host_key: pair)
      [bs.render_install_pkgbase, bs.render_rescue_run_vm].each do |sh|
        sh.should_not contain("__HOST_KEY_B64__")
        sh.should_not contain("__HOST_KEY_PUB_B64__")
        sh.should contain(Base64.strict_encode(pair.private_key))
        sh.should contain("/mnt/etc/ssh/ssh_host_ed25519_key")
        sh.should contain("HostKey /etc/ssh/ssh_host_ed25519_key")
      end
      # Sans clé : variables vides, sshd crée les siennes au boot.
      plain = make_bootstrap
      plain.render_install_pkgbase.should contain(%(HOST_KEY_B64=""))
      plain.render_rescue_run_vm.should contain(%(HOST_KEY_B64=''))
    end

    it "a des défauts raisonnables pour les paramètres non versionnés" do
      # freebsd_version / mfsbsd_version / abi n'ont plus de défaut :
      # résolus dynamiquement en prod via MfsBSDRelease.latest, ou
      # fournis explicitement par le caller (cf. make_bootstrap).
      bs = make_bootstrap
      bs.timezone.should eq("Europe/Paris")
      bs.pool_name.should eq("zroot")
      bs.swap_gb.should eq(4)
      bs.qemu_ram_mb.should eq(4096)
      bs.qemu_cpus.should eq(4)
      bs.installed_user.should eq("admin")
      bs.raid.should eq("stripe")
      bs.packages.should be_empty
      bs.sudoers.should be_empty
    end

    it "construit l'URL mfsBSD SE par défaut (GitHub releases)" do
      bs = make_bootstrap
      bs.iso_url.should contain("mfsbsd-se")
      bs.iso_url.should contain("14.2")
      bs.iso_url.should contain("github.com/mmatuska")
      bs.iso_url.should_not contain("__VERSION_MFS__")
    end

    it "accepte un iso_url explicite qui court-circuite le template" do
      custom = "https://mirror.example.com/mfsbsd.img"
      bs = make_bootstrap(iso_url: custom)
      bs.iso_url.should eq(custom)
      bs.iso_sha256.should be_nil
    end
  end

  describe ".download_command" do
    path = "/root/beryl-test/mfsbsd-se-15.1.iso"
    url = "https://github.com/papilip/mfsbsd-se/releases/download/mfsbsd-se-15.1/mfsbsd-se-15.1-RELEASE-amd64.iso"
    sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

    it "télécharge seulement sans empreinte (image officielle ou --iso-url)" do
      cmd = Beryl::Bootstrap::QemuInRescue.download_command(path, url, nil)
      cmd.should eq("{ test -s #{path} || curl -fLo #{path} #{url} || { rm -f #{path}; false; }; }")
    end

    it "vérifie l'empreinte de l'image maison, cache compris, et efface une image qui ne correspond pas" do
      cmd = Beryl::Bootstrap::QemuInRescue.download_command(path, url, sha)
      cmd.should start_with("{ test -s #{path} || curl -fLo #{path} #{url} || { rm -f #{path}; false; }; } && {")
      cmd.should contain("printf '%s  %s\\n' #{sha} #{path} | sha256sum -c --status -")
      cmd.should contain("rm -f #{path}")
      cmd.should contain("exit 1")
    end

    it "refuse une empreinte mal formée" do
      expect_raises(ArgumentError, /sha256/) do
        Beryl::Bootstrap::QemuInRescue.download_command(path, url, "pas-une-empreinte")
      end
    end
  end

  describe "#render_installerconfig" do
    it "remplace tous les placeholders du template" do
      cfg = make_bootstrap.render_installerconfig
      cfg.should_not contain("__HOSTNAME__")
      cfg.should_not contain("__ZFSBOOT_DISKS__")
      cfg.should_not contain("__ZFSBOOT_VDEV_TYPE__")
      cfg.should_not contain("__POOL_NAME__")
      cfg.should_not contain("__SWAP_GB__")
    end

    it "déclare les distributions tarballs (base.txz + kernel.txz)" do
      cfg = make_bootstrap.render_installerconfig
      cfg.should contain(%(DISTRIBUTIONS="kernel.txz base.txz"))
    end

    it "pose ZFSBOOT_DISKS = vtbd1 pour un seul disque" do
      cfg = make_bootstrap.render_installerconfig
      cfg.should contain(%(ZFSBOOT_DISKS="vtbd1"))
    end

    it "pose ZFSBOOT_DISKS = vtbd1 vtbd2 pour deux disques (RAID mirror/stripe)" do
      cfg = make_bootstrap(disks: ["/dev/sda", "/dev/sdb"], raid: "mirror").render_installerconfig
      cfg.should contain(%(ZFSBOOT_DISKS="vtbd1 vtbd2"))
      cfg.should contain(%(ZFSBOOT_VDEV_TYPE="mirror"))
    end

    it "est un préambule bsdinstall SEUL (pas de shebang actif → pas de chroot post-install)" do
      # Règle Initech ADR-013 : tout le post-install passe par le driver
      # shell hors chroot pour contourner le bug Capsicum.
      cfg = make_bootstrap.render_installerconfig
      cfg.lines.any? { |l| l.strip == "#!/bin/sh" }.should be_false
      cfg.should_not contain("pw useradd")
      cfg.should_not contain("pkg install")
      cfg.should_not contain("poweroff")
    end
  end

  describe "#render_rescue_run_vm" do
    it "substitue tous les placeholders du driver shell" do
      sh = make_bootstrap.render_rescue_run_vm
      sh.should_not match(/__[A-Z_]+__/)
    end

    it "embarque le user admin en TSV" do
      sh = make_bootstrap.render_rescue_run_vm
      sh.should contain("admin|www|wheel|/bin/csh|ssh-ed25519 AAAA test@laptop")
    end

    it "embarque les packages si fournis" do
      sh = make_bootstrap(packages: ["sudo", "zsh", "postgresql16-server"]).render_rescue_run_vm
      sh.should contain("sudo zsh postgresql16-server")
    end

    it "passe la commande pkg -r /mnt install (contournement Capsicum)" do
      sh = make_bootstrap(packages: ["sudo"]).render_rescue_run_vm
      sh.should contain("pkg -r /mnt install")
    end

    it "utilise systemd-run --unit=qemu-vm pour survivre à la fermeture ssh" do
      sh = make_bootstrap.render_rescue_run_vm
      sh.should contain("systemd-run --unit=qemu-vm")
    end

    it "embarque sudoers en base64 si fournis, rien sinon" do
      sh1 = make_bootstrap(sudoers: ["%wheel ALL=(ALL) NOPASSWD:ALL"]).render_rescue_run_vm
      sh1.should_not contain(%(SUDOERS_CONTENT='')) # should have encoded content
      sh1.should match(/SUDOERS_CONTENT='[A-Za-z0-9+\/=]+'/)
      sh2 = make_bootstrap.render_rescue_run_vm
      sh2.should contain(%(SUDOERS_CONTENT=''))
    end

    it "génère un -drive QEMU par disque cible" do
      sh = make_bootstrap(disks: ["/dev/sda", "/dev/sdb", "/dev/sdc"]).render_rescue_run_vm
      sh.should contain("/dev/sda")
      sh.should contain("/dev/sdb")
      sh.should contain("/dev/sdc")
    end

    it "DATA_POOLS_SCRIPT vide si aucun pool data" do
      sh = make_bootstrap.render_rescue_run_vm
      sh.should contain("DATA_POOLS_SCRIPT=''")
    end

    it "DATA_POOLS_SCRIPT base64 encodé si pool data présent" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 10,
        disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde"],
        mountpoint: "/data",
      )
      sh = make_bootstrap(data_pools: [dp]).render_rescue_run_vm
      sh.should match(/DATA_POOLS_SCRIPT='[A-Za-z0-9+\/=]+'/)
    end

    it "inclut les disques data dans les -drive QEMU" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 1,
        disks: ["/dev/sdb", "/dev/sdc"],
        mountpoint: "/data",
      )
      sh = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp]).render_rescue_run_vm
      sh.should contain("/dev/sda")
      sh.should contain("/dev/sdb")
      sh.should contain("/dev/sdc")
    end
  end

  describe "#data_pools_script" do
    it "vide si aucun pool data" do
      make_bootstrap.data_pools_script.should eq("")
    end

    it "partitionne les vtbd (après le boot) et crée le pool sur des labels gpt stables" do
      # boot = 1 disque → vtbd1, data = 2 disques → vtbd2 + vtbd3
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 1,
        disks: ["/dev/sdb", "/dev/sdc"],
        mountpoint: "/data",
      )
      script = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp]).data_pools_script
      # Partitionnement labellisé par nom de pool + index local (0,1).
      script.should contain("gpart add -t freebsd-zfs -a 1m -l zdata0 vtbd2")
      script.should contain("gpart add -t freebsd-zfs -a 1m -l zdata1 vtbd3")
      # Le pool repose sur les labels gpt, pas sur les disques entiers,
      # avec l'ashift (défaut 12 ici, le DataPoolSpec n'en fixant pas).
      script.should contain("zpool create -f -o ashift=12 -R /mnt -m /data zdata mirror /dev/gpt/zdata0 /dev/gpt/zdata1")
    end

    it "utilise l'ashift NATIF fourni au DataPoolSpec (ex. 9 pour du 512 B)" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 0,
        disks: ["/dev/sdb"], mountpoint: "/data", ashift: 9,
      )
      script = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp]).data_pools_script
      script.should contain("zpool create -f -o ashift=9 -R /mnt -m /data zdata /dev/gpt/zdata0")
    end

    it "enchaîne plusieurs pools data avec des vtbd contigus" do
      dp1 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 1,
        disks: ["/dev/sdc", "/dev/sdd"],
        mountpoint: "/data",
      )
      dp2 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zbackup", raid: 0,
        disks: ["/dev/sde"],
        mountpoint: "/backup",
      )
      # boot = sda+sdb → vtbd1+vtbd2, dp1 → vtbd3+vtbd4, dp2 → vtbd5
      script = make_bootstrap(
        disks: ["/dev/sda", "/dev/sdb"],
        raid: "mirror",
        data_pools: [dp1, dp2],
      ).data_pools_script
      # Les labels sont préfixés par le nom du pool + index LOCAL au pool
      # (zdata0/1, zbackup0), pas par l'index vtbd → uniques entre pools.
      script.should contain("gpart add -t freebsd-zfs -a 1m -l zdata0 vtbd3")
      script.should contain("gpart add -t freebsd-zfs -a 1m -l zdata1 vtbd4")
      script.should contain("gpart add -t freebsd-zfs -a 1m -l zbackup0 vtbd5")
      script.should contain("zpool create -f -o ashift=12 -R /mnt -m /data zdata mirror /dev/gpt/zdata0 /dev/gpt/zdata1")
      script.should contain("zpool create -f -o ashift=12 -R /mnt -m /backup zbackup /dev/gpt/zbackup0")
    end

    it "gère RAID 10 avec paires mirror contiguës" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 10,
        disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde"],
        mountpoint: "/data",
      )
      script = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp]).data_pools_script
      script.should contain("zpool create -f -o ashift=12 -R /mnt -m /data zdata mirror /dev/gpt/zdata0 /dev/gpt/zdata1 mirror /dev/gpt/zdata2 /dev/gpt/zdata3")
    end

    # Bug quantas (24 avril 2026) : sans `set cachefile`, le
    # `zpool export -a` final retirait le pool du cache du zroot et
    # le pool était orphelin au reboot bare-metal (présent sur disque
    # mais invisible à `zpool list`, récupérable uniquement via
    # `sudo zpool import`).
    it "ajoute `zpool set cachefile=/mnt/boot/zfs/zpool.cache` après chaque create pour survivre au reboot" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 1,
        disks: ["/dev/sdb", "/dev/sdc"],
        mountpoint: "/data",
      )
      script = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp]).data_pools_script
      script.should contain("zpool set cachefile=/mnt/boot/zfs/zpool.cache zdata")
    end

    it "ajoute le set cachefile pour CHAQUE pool data quand il y en a plusieurs" do
      dp1 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 1,
        disks: ["/dev/sdc", "/dev/sdd"], mountpoint: "/data",
      )
      dp2 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zbackup", raid: 0,
        disks: ["/dev/sde"], mountpoint: "/backup",
      )
      script = make_bootstrap(
        disks: ["/dev/sda", "/dev/sdb"],
        raid: "mirror",
        data_pools: [dp1, dp2],
      ).data_pools_script
      script.should contain("zpool set cachefile=/mnt/boot/zfs/zpool.cache zdata")
      script.should contain("zpool set cachefile=/mnt/boot/zfs/zpool.cache zbackup")
    end
  end

  describe "#system_datasets_script (profil C+)" do
    it "vide si pas de datasets système (pas de profil)" do
      make_bootstrap.system_datasets_script.should eq("")
    end

    it "crée l'encryptionroot (clé via stdin) + datasets chiffrés + zlog clair" do
      key = "deadbeef" * 8 # 64 chars hex
      pool = Beryl::Config::Pool.new(
        name: "zroot", boot: true, raid: 0, disks: ["/dev/sda"], profile: "standard",
      )
      script = make_bootstrap(
        system_datasets: pool.system_datasets,
        encryption_root: pool.encryption_root,
        system_datasets_key_hex: key,
      ).system_datasets_script
      # Encryptionroot non monté, clé JAMAIS en argv (base64 → $KEY → stdin).
      script.should contain("base64 -d")
      script.should contain(%(printf '%s' "$KEY" | zfs create -o encryption=on -o keyformat=hex -o keylocation=prompt -o canmount=off -o mountpoint=none zroot/encrypted))
      script.should_not contain(key) # la clé hex n'apparaît jamais en clair
      # Datasets chiffrés (enfants de l'encryptionroot) + clair zlog compressé.
      script.should contain("zfs create -o compression=lz4 -o mountpoint=/home zroot/encrypted/home")
      script.should contain("zfs create -o compression=zstd-3 -o mountpoint=/usr/local/etc zroot/encrypted/usrlocaletc")
      script.should contain("zfs create -o compression=zstd-3 -o mountpoint=/var/log zroot/zlog")
    end

    it "exige une clé 64-hex si des datasets système sont fournis" do
      pool = Beryl::Config::Pool.new(
        name: "zroot", boot: true, raid: 0, disks: ["/dev/sda"], profile: "standard",
      )
      expect_raises(ArgumentError, /64 chars hex/) do
        make_bootstrap(
          system_datasets: pool.system_datasets,
          encryption_root: pool.encryption_root,
          system_datasets_key_hex: "tooshort",
        )
      end
    end
  end

  describe "#initialize avec data_pools" do
    it "refuse un disque déclaré à la fois en boot et en data" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 0, disks: ["/dev/sda"], mountpoint: "/data",
      )
      expect_raises(ArgumentError, /plusieurs fois/) do
        make_bootstrap(disks: ["/dev/sda"], data_pools: [dp])
      end
    end

    it "refuse le même disque dans deux pools data" do
      dp1 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "z1", raid: 0, disks: ["/dev/sdb"], mountpoint: "/d1",
      )
      dp2 = Beryl::Bootstrap::DataPoolSpec.new(
        name: "z2", raid: 0, disks: ["/dev/sdb"], mountpoint: "/d2",
      )
      expect_raises(ArgumentError, /plusieurs fois/) do
        make_bootstrap(disks: ["/dev/sda"], data_pools: [dp1, dp2])
      end
    end

    it "accepte des pools data disjoints" do
      dp = Beryl::Bootstrap::DataPoolSpec.new(
        name: "zdata", raid: 10,
        disks: ["/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde"],
        mountpoint: "/data",
      )
      bs = make_bootstrap(disks: ["/dev/sda"], data_pools: [dp])
      bs.data_pools.size.should eq(1)
      bs.all_qemu_disks.should eq(["/dev/sda", "/dev/sdb", "/dev/sdc", "/dev/sdd", "/dev/sde"])
    end
  end
end
