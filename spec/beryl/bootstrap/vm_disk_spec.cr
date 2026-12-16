require "../../spec_helper"
require "../../../src/beryl/bootstrap/vm_disk"

private KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAItest admin@laptop"

private def make_disk(**overrides) : Beryl::Bootstrap::VmDisk
  defaults = {
    path:          "/var/lib/freebsd-vm/disk.qcow2",
    size:          "100G",
    release:       "15.1",
    hostname:      "freebsd-vm",
    user:          "admin",
    key:           KEY,
    mfsbsd_url:    "https://example.org/mfsbsd-se-15.1-RELEASE-amd64.iso",
    mfsbsd_sha256: "ab" * 32,
    owner:         "freebsdvm:kvm",
    memory:        "4G",
    cpus:          "2",
  }
  Beryl::Bootstrap::VmDisk.new(**defaults.merge(overrides))
end

describe Beryl::Bootstrap::VmDisk do
  describe "#render_install" do
    it "installe sur un seul disque virtio, sans placeholder résiduel" do
      sh = make_disk.render_install
      sh.scan(/__[A-Z0-9_]+__/).map(&.[0]).should eq(["__XXX__"])
      sh.should contain(%(BOOT_DISKS="/dev/vtbd0"))
      sh.should contain(%(BOOT_RAID="stripe"))
      sh.should contain(%(BOOT_ASHIFT="12"))
      sh.should contain(%(SWAP_GB="1"))
      sh.should contain(%(ABI="FreeBSD:15:amd64"))
      sh.should contain("/${ABI}/base_release_1")
      sh.should contain(%(PACKAGES="sudo"))
    end

    it "pose le compte d'administration dans wheel, avec sa clé et sudo, root coupé" do
      sh = make_disk.render_install
      tsv = Base64.decode_string(sh.match!(/USERS_TSV_B64="([^"]*)"/)[1])
      tsv.should eq("admin|admin|wheel|/bin/sh|#{KEY}\n")
      sudoers = Base64.decode_string(sh.match!(/SUDOERS_B64="([^"]*)"/)[1])
      sudoers.should eq("admin ALL=(ALL) NOPASSWD: ALL\n")
      sh.should contain(%(ROOT_KEYS_B64=""))
      sh.should contain(%(SYSTEM_DATASETS_SCRIPT_B64=""))
      sh.should contain(%(DATA_POOLS_SCRIPT_B64=""))
    end

    it "met la console sur le port série" do
      sh = make_disk.render_install
      extra = Base64.decode_string(sh.match!(/LOADER_EXTRA_B64="([^"]*)"/)[1])
      extra.should contain(%(console="comconsole"))
    end

    it "suit la release demandée (14.3 → FreeBSD:14, base_release_3)" do
      sh = make_disk(release: "14.3").render_install
      sh.should contain(%(ABI="FreeBSD:14:amd64"))
      sh.should contain("/${ABI}/base_release_3")
    end
  end

  describe "#render_driver" do
    it "substitue tous les placeholders" do
      sh = make_disk.render_driver("/var/lib/freebsd-vm/disk.qcow2.install-pkgbase.sh")
      sh.scan(/__[A-Z0-9_]+__/).should be_empty
      sh.should contain(%(DISK="/var/lib/freebsd-vm/disk.qcow2"))
      sh.should contain(%(INSTALL_SCRIPT="/var/lib/freebsd-vm/disk.qcow2.install-pkgbase.sh"))
      sh.should contain(%(ISO_SHA256="#{"ab" * 32}"))
      sh.should contain(%(PORT="2224"))
    end

    it "vérifie l'empreinte de l'image avant de démarrer QEMU" do
      sh = make_disk.render_driver("/x")
      sh.index!("sha256sum -c").should be < sh.index!("qemu-system-x86_64 -name")
    end

    it "n'installe le disque qu'après la fin de QEMU" do
      sh = make_disk.render_driver("/x")
      sh.index!("while qemu_alive").should be < sh.index!(%(mv "${WORK}/disk.qcow2" "$DISK"))
    end
  end

  describe "hôte bhyve" do
    bhyve = {bridge: "bridge0", address: "10.100.0.2/24", gateway: "10.100.0.1", nameservers: "213.186.33.99 213.186.33.98"}

    it "pilote bhyve : placeholders substitués, mfsBSD en adresse fixe" do
      disk = make_disk(**bhyve.merge(path: "/vm/bsd1/disk.img", owner: "root:wheel"))
      disk.bhyve?.should be_true
      sh = disk.render_driver("/vm/bsd1/disk.img.install-pkgbase.sh")
      sh.scan(/__[A-Z0-9_]+__/).should be_empty
      sh.should contain(%(BRIDGE="bridge0"))
      sh.should contain(%(ADDRESS="10.100.0.2/24"))
      sh.should contain(%(VM="beryl-install"))
      sh.should contain(%("mfsbsd.ifconfig_vtnet0=inet ${ADDRESS}"))
      sh.index!(%(sha256 -q)).should be < sh.index!("bhyveload -m")
      sh.index!("while bhyve_alive").should be < sh.index!(%(mv "${WORK}/disk.img" "$DISK"))
    end

    it "fin d'installation : réseau fixe et DNS écrits dans l'invité" do
      sh = make_disk(**bhyve).render_install
      post = Base64.decode_string(sh.match!(/POST_INSTALL_B64="([^"]*)"/)[1])
      post.should contain(%(ifconfig_vtnet0="inet 10.100.0.2/24"))
      post.should contain(%(defaultrouter="10.100.0.1"))
      post.should contain("nameserver 213.186.33.99\nnameserver 213.186.33.98\n")
    end

    it "invité d'une fiche : ses comptes, paquets, sudo, fuseau et clé d'hôte" do
      guest = Beryl::Bootstrap::VmDisk::Guest.new(
        users: [Beryl::Bootstrap::UserSpec.new("admin", "www", ["wheel"], "/bin/sh", [KEY]),
                Beryl::Bootstrap::UserSpec.new("deploy", "www", [] of String, "/bin/sh", [KEY])],
        packages: ["curl", "sudo"],
        sudoers: ["%wheel ALL=(ALL) NOPASSWD:ALL"],
        timezone: "Europe/Paris",
        host_key: Beryl::HostKey::Pair.new("PRIVEE", "ssh-ed25519 PUBLIQUE"),
      )
      sh = make_disk(**bhyve.merge(guest: guest)).render_install
      decode = ->(name : String) { Base64.decode_string(sh.match!(/^#{name}="([^"]*)"/m)[1]) }
      decode.call("USERS_TSV_B64").should eq("admin|www|wheel|/bin/sh|#{KEY}\ndeploy|www||/bin/sh|#{KEY}\n")
      decode.call("SUDOERS_B64").should eq("%wheel ALL=(ALL) NOPASSWD:ALL\n")
      decode.call("HOST_KEY_B64").should eq("PRIVEE")
      decode.call("HOST_KEY_PUB_B64").should eq("ssh-ed25519 PUBLIQUE\n")
      sh.should contain(%(PACKAGES="curl sudo"))
      sh.should contain(%(TIMEZONE="Europe/Paris"))
    end

    it "QEMU : aucune fin d'installation" do
      make_disk.render_install.should contain(%(POST_INSTALL_B64=""))
    end

    it "refuse un réseau mal formé" do
      make_disk(**bhyve.merge(address: "10.100.0.2")).errors.should_not be_empty
      make_disk(**bhyve.merge(gateway: "x; reboot")).errors.should_not be_empty
      make_disk(**bhyve.merge(nameservers: "1.1.1.1;id")).errors.should_not be_empty
      make_disk(**bhyve.merge(bridge: "em0")).errors.should_not be_empty
      make_disk(**bhyve).errors.should be_empty
    end
  end

  describe "#errors" do
    it "accepte des paramètres valides" do
      make_disk.errors.should be_empty
    end

    it "refuse ce qui entrerait mal dans le pilote shell" do
      make_disk(release: "15").errors.should_not be_empty
      make_disk(key: "").errors.should_not be_empty
      make_disk(size: "100G; reboot").errors.should_not be_empty
      make_disk(memory: "4G\"").errors.should_not be_empty
      make_disk(cpus: "0").errors.should_not be_empty
      make_disk(owner: "freebsdvm").errors.should_not be_empty
      make_disk(path: "relatif/disk.qcow2").errors.should_not be_empty
      make_disk(hostname: "a b").errors.should_not be_empty
    end
  end
end
