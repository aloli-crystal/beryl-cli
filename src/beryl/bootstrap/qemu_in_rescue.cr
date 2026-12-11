require "base64"
require "uri"
require "api-ovh/ovh_api"
require "ssh"
require "../config/zpool"
require "../unlock_gate"
require "../host_key"

module Beryl::Bootstrap
  # Spécification d'un utilisateur à créer sur le FreeBSD installé.
  # Les valeurs sont explicites : aucun défaut ne s'applique silencieusement
  # (principe « no silent defaults »).
  record UserSpec,
    name : String,
    primary_group : String,
    secondary_groups : Array(String),
    shell : String,
    ssh_keys : Array(String) do
    def to_tsv : String
      # Format attendu par rescue-run-vm.sh : name|g|G,G,G|shell|key1,key2
      [
        name,
        primary_group,
        secondary_groups.join(","),
        shell,
        ssh_keys.join(","),
      ].join("|")
    end

    def validate! : Nil
      raise ArgumentError.new("user name vide") if name.empty?
      raise ArgumentError.new("#{name} : primary_group vide") if primary_group.empty?
      raise ArgumentError.new("#{name} : shell vide") if shell.empty?
      if ssh_keys.empty?
        raise ArgumentError.new("#{name} : ssh_keys vide (Beryl interdit les défauts silencieux) — " \
                                "déclarez `ssh_keys:` à la RACINE (<société>/_defaults.yml ou " \
                                "<société>/<domaine>/_defaults.yml, injecté dans chaque user), PAS sous `freebsd:`")
      end
    end
  end

  # Spécification d'un pool ZFS data à créer après bsdinstall (hors
  # chroot, depuis mfsBSD qui a déjà remonté zroot sur /mnt).
  #
  # `disks` contient les chemins host (`/dev/sda`, `/dev/sdb`…) tels
  # que déclarés par l'utilisateur dans `freebsd.zfs.<nom>.disks`. Le
  # mapping vers les vtbd* QEMU est calculé par `QemuInRescue` à partir
  # de l'ordre global des disques (boot en premier, data ensuite).
  #
  # `raid` est la valeur numérique (0, 1, 5, 6, 7, 10) comme partout
  # ailleurs dans beryl. Contrairement au pool boot (où 10 n'est pas
  # câblé côté bsdinstall), tous les niveaux RAID sont supportés ici
  # via un `zpool create` natif.
  #
  # `encryption_key_hex` : si non-nil, le pool est créé avec ZFS native
  # encryption (`-O encryption=on -O keyformat=hex -O keylocation=prompt`).
  # La chaîne est 64 chars hex. Au moment du `zpool create`, la clé est
  # poussée sur stdin du processus distant (jamais en argument shell),
  # puis le pool est exporté avant le reboot bare-metal — la clé ne
  # persiste pas sur le serveur. L'opérateur la rechargera avec
  # `beryl unlock` après chaque reboot.
  record DataPoolSpec,
    name : String,
    raid : Int32,
    disks : Array(String),
    mountpoint : String,
    encryption_key_hex : String? = nil,
    # ashift ZFS du pool = log2(taille de bloc physique des disques),
    # détecté côté rescue par beryl (`blockdev --getpbsz`). Défaut 12 (4 K,
    # sûr) si non fourni. JAMAIS arbitraire en prod : bootstrap.cr passe la
    # valeur de CES disques, plancher 12 (HDD 4K → 12, NVMe 512 → 12, 8K → 13).
    ashift : Int32 = 12 do
    def validate! : Nil
      raise ArgumentError.new("pool data : name vide") if name.empty?
      raise ArgumentError.new("pool data #{name} : disks vide") if disks.empty?
      raise ArgumentError.new("pool data #{name} : mountpoint vide") if mountpoint.empty?
      # Contraintes RAID (min disques, parité RAID 10…)
      Beryl::Config::Zpool.validate!(raid, disks.size)
      if k = encryption_key_hex
        unless k.size == 64 && k.each_char.all? { |c| c.in?('0'..'9') || c.in?('a'..'f') || c.in?('A'..'F') }
          raise ArgumentError.new("pool data #{name} : encryption_key_hex doit être 64 chars hex (reçu : #{k.size})")
        end
      end
    end

    def encrypted? : Bool
      !encryption_key_hex.nil?
    end

    # Rend le fragment `vdev` d'un `zpool create` à partir de la liste
    # de devices (ex: ["vtbd2", "vtbd3"]).
    #   0  → "vtbd2 vtbd3"              (stripe implicite)
    #   1  → "mirror vtbd2 vtbd3"
    #   5  → "raidz vtbd2 vtbd3 vtbd4"
    #   6  → "raidz2 vtbd2 vtbd3 vtbd4 vtbd5"
    #   7  → "raidz3 vtbd2 vtbd3 vtbd4 vtbd5 vtbd6"
    #   10 → "mirror vtbd2 vtbd3 mirror vtbd4 vtbd5" (paires)
    def vdev_spec(devices : Array(String)) : String
      raise ArgumentError.new("vdev_spec : #{devices.size} devices pour #{disks.size} disques") if devices.size != disks.size
      case raid
      when 0
        devices.join(" ")
      when 1
        "mirror #{devices.join(" ")}"
      when 5
        "raidz #{devices.join(" ")}"
      when 6
        "raidz2 #{devices.join(" ")}"
      when 7
        "raidz3 #{devices.join(" ")}"
      when 10
        # Paires consécutives en mirror.
        pairs = [] of String
        i = 0
        while i < devices.size
          pairs << "mirror #{devices[i]} #{devices[i + 1]}"
          i += 2
        end
        pairs.join(" ")
      else
        raise ArgumentError.new("raid #{raid} non supporté pour un pool data")
      end
    end
  end

  # Bootstrap complet FreeBSD via mfsBSD-in-QEMU + post-install no-chroot.
  #
  # Flux validé manuellement sur loulou le 21 avril 2026 :
  #
  # . SSH rescue Linux → apt install qemu-system-x86 ovmf sshpass curl
  # . Download mfsBSD SE (cache)
  # . NOGO si BSD déjà sur le disque cible
  # . Upload `rescue-run-vm.sh` via scp (évite Process.run stdin-pipe)
  # . Exécute le driver shell sur le rescue (UN seul ssh outer, zéro nested
  #   côté Crystal → zéro hang macOS). Le driver :
  # .. systemd-run QEMU UEFI (survit à la fermeture ssh)
  # .. attend SSH mfsBSD
  # .. pré-fetch txz + bsdinstall PRÉAMBULE SEUL (pas de post-install chroot)
  # .. remonte ZFS + post-install HORS chroot ciblant /mnt (contourne Capsicum)
  # .. unmount + poweroff
  # . OVH API `boot_from_disk` + wait SSH FreeBSD (admin user)
  #
  # Voir ADR-013 pour la justification détaillée du pattern no-chroot.
  class QemuInRescue
    # Template URL GitHub releases (source officielle actuelle mfsBSD).
    # L'endpoint `/releases/latest/download/<asset>` redirige toujours
    # vers la release la plus récente — pas besoin de tag à maintenir.
    DEFAULT_MFSBSD_URL_TEMPLATE =
      "https://github.com/mmatuska/mfsbsd/releases/latest/download/mfsbsd-se-__VERSION_MFS__-RELEASE-amd64.iso"

    WORK_DIR     = "/root/beryl-test"
    INSTALLERCFG = "#{WORK_DIR}/installerconfig"
    QEMU_SERIAL  = "#{WORK_DIR}/qemu-serial.log"

    OVMF_CODE_SOURCE = "/usr/share/OVMF/OVMF_CODE_4M.fd"
    OVMF_VARS_SOURCE = "/usr/share/OVMF/OVMF_VARS_4M.fd"
    OVMF_VARS_PATH   = "#{WORK_DIR}/vars.fd"

    VM_INSTALLERCFG  = "/tmp/installerconfig"
    VM_BSDINSTALL_LG = "/tmp/bsdinstall.log"

    VM_SSH_HOST          = "127.0.0.1"
    VM_SSH_PORT          = 2223
    MFSBSD_ROOT_PASSWORD = "mfsroot"

    SSH_WAIT_TIMEOUT    = 30.minutes
    SSH_POLL_INTERVAL   = 15.seconds
    VM_BOOT_TIMEOUT     = 3.minutes
    REBOOT_GRACE_PERIOD = 30.seconds
    QEMU_MAX_RUNTIME    = 45.minutes

    TEMPLATE_INSTALLERCONFIG = {{ read_file("#{__DIR__}/templates/installerconfig.sh") }}
    TEMPLATE_RESCUE_RUN_VM   = {{ read_file("#{__DIR__}/templates/rescue-run-vm.sh") }}
    # Script d'install pkgbase autonome (validé in vivo, boot FreeBSD 15).
    # Utilisé quand `install_type: packages` au lieu de bsdinstall+tarballs.
    TEMPLATE_INSTALL_PKGBASE = {{ read_file("#{__DIR__}/templates/install-pkgbase.sh") }}
    # Le rescue répond encore « Permission denied » au 1er essai (il n'est pas
    # encore tombé) : au-delà de ce délai, un refus fait vérifier si le serveur
    # n'est pas tout simplement REVENU au rescue.
    RESCUE_SUSPECT_AFTER = 2.minutes

    RESCUE_RUN_VM_PATH   = "#{WORK_DIR}/rescue-run-vm.sh"
    INSTALL_PKGBASE_PATH = "#{WORK_DIR}/install-pkgbase.sh"
    # Matche tous les mfsBSD-SE quelle que soit leur version / extension
    # (.iso côté GitHub, .img côté ancien vx.sk).
    QEMU_PATTERN = "qemu-system-x86_64.*mfsbsd-se-"

    getter rescue_conn : SSH::Connection
    getter disks : Array(String)
    getter raid : String
    getter hostname : String
    getter freebsd_version : String
    getter mfsbsd_version : String
    getter timezone : String
    getter mfsbsd_url : String
    getter iso_sha256 : String?
    getter pool_name : String
    getter swap_gb : Int32
    getter abi : String
    getter qemu_ram_mb : Int32
    getter qemu_cpus : Int32
    getter installed_user : String
    getter installed_port : Int32
    getter ovh_client : OvhApi::Client?
    getter ovh_service_name : String?
    getter? ovh_vps : Bool
    getter dedibox_client : DediboxApi::Client?
    getter dedibox_server_id : Int32?
    getter users : Array(UserSpec)
    getter packages : Array(String)
    getter sudoers : Array(String)
    getter install_type : String
    getter data_pools : Array(DataPoolSpec)
    getter system_datasets : Array(Beryl::Config::SystemDataset)
    # Nom à suggérer dans le hint `beryl follow-install <name>`
    # (typiquement FQDN ou `<société>/<host>`). nil → fallback « <host> ».
    getter follow_hint_host_name : String?

    def initialize(
      @rescue_conn : SSH::Connection,
      @disks : Array(String),
      @hostname : String,
      @users : Array(UserSpec),
      @freebsd_version : String,
      @mfsbsd_version : String,
      @abi : String,
      @raid : String = "stripe",
      @timezone : String = "Europe/Paris",
      iso_url : String? = nil,
      # Empreinte sha256 attendue de l'image (image maison) ; nil = aucune
      # vérification (image officielle GitHub ou `--iso-url`).
      @iso_sha256 : String? = nil,
      @pool_name : String = "zroot",
      @swap_gb : Int32 = 4,
      @qemu_ram_mb : Int32 = 4096,
      @qemu_cpus : Int32 = 4,
      @installed_user : String = "admin",
      @installed_port : Int32 = 22,
      @ovh_client : OvhApi::Client? = nil,
      @ovh_service_name : String? = nil,
      # VPS OVH : retour sur le disque par `netbootMode`, pas par l'API des dédiés.
      @ovh_vps : Bool = false,
      @dedibox_client : DediboxApi::Client? = nil,
      @dedibox_server_id : Int32? = nil,
      @scaleway_client : ScalewayApi::Client? = nil,
      @scaleway_server_id : String? = nil,
      @scaleway_zone : String? = nil,
      @packages : Array(String) = [] of String,
      @sudoers : Array(String) = [] of String,
      @install_type : String = "distribution_sets",
      @data_pools : Array(DataPoolSpec) = [] of DataPoolSpec,
      # Datasets système du profil C+ (`profile: standard`) à créer dans le pool
      # boot APRÈS bsdinstall, AVANT le post-install. Vide = pas de profil.
      @system_datasets : Array(Beryl::Config::SystemDataset) = [] of Beryl::Config::SystemDataset,
      # Encryptionroot partagé (`zroot/encrypted`) des datasets chiffrés du profil,
      # et sa clé 64-hex (même clé que les pools data — un seul `beryl unlock`).
      @encryption_root : String? = nil,
      @system_datasets_key_hex : String? = nil,
      # ashift du pool boot = log2(taille de bloc physique des disques
      # boot), détecté côté rescue par beryl. Défaut 12 (4 K) si non fourni.
      @boot_ashift : Int32 = 12,
      @follow_hint_host_name : String? = nil,
      # FQDN du host (ex. han.example.net) — pour le commentaire des clés
      # d'identité user générées au bootstrap. Défaut : @hostname.
      @fqdn : String = "",
      # Clé d'hôte ed25519 générée par beryl (nil : sshd la crée au boot).
      @host_key : Beryl::HostKey::Pair? = nil,
    )
      @fqdn = @hostname if @fqdn.empty?
      raise ArgumentError.new("disks ne peut pas être vide") if @disks.empty?
      raise ArgumentError.new("hostname requis") if @hostname.empty?
      raise ArgumentError.new("freebsd_version requis") if @freebsd_version.empty?
      raise ArgumentError.new("mfsbsd_version requis") if @mfsbsd_version.empty?
      raise ArgumentError.new("qemu_ram_mb doit être >= 1024") if @qemu_ram_mb < 1024
      raise ArgumentError.new("qemu_cpus doit être >= 1") if @qemu_cpus < 1
      raise ArgumentError.new("users ne peut pas être vide (sinon aucun accès SSH après bootstrap)") if @users.empty?
      raise ArgumentError.new("raid invalide : #{@raid} (attendu : #{VALID_RAID.join(", ")})") unless VALID_RAID.includes?(@raid)
      # RAID 10 du pool boot : script pkgbase seulement (bsdinstall, chemin
      # distribution_sets, ne gère qu'un type de vdev, `ZFSBOOT_VDEV_TYPE`).
      if @raid == "mirror_stripe" && @install_type != "packages"
        raise ArgumentError.new("RAID 10 du pool boot : install_type packages seulement (bsdinstall ne fait qu'un type de vdev)")
      end
      unless VALID_INSTALL_TYPES.includes?(@install_type)
        raise ArgumentError.new("install_type invalide : #{@install_type.inspect} (attendu : #{VALID_INSTALL_TYPES.join(", ")})")
      end

      @data_pools.each(&.validate!)

      # Datasets système C+ : exigent l'encryptionroot + une clé 64-hex (les
      # datasets chiffrés héritent la clé de l'encryptionroot → un seul unlock).
      unless @system_datasets.empty?
        if @encryption_root.nil? || @encryption_root.not_nil!.empty?
          raise ArgumentError.new("system_datasets fournis sans encryption_root")
        end
        k = @system_datasets_key_hex
        unless k && k.size == 64 && k.each_char.all? { |c| c.in?('0'..'9') || c.in?('a'..'f') || c.in?('A'..'F') }
          raise ArgumentError.new("system_datasets : encryption_root_key_hex doit être 64 chars hex")
        end
      end
      # Pas de disque partagé entre pool boot et pools data (ni entre
      # pools data — validate! côté Config::ResolvedHost l'impose mais
      # on re-checke ici au cas où QemuInRescue serait appelé hors
      # bootstrap CLI).
      seen_disks = Set(String).new(@disks)
      @data_pools.each do |pool|
        pool.disks.each do |d|
          raise ArgumentError.new("disque #{d} déclaré plusieurs fois (boot + data)") if seen_disks.includes?(d)
          seen_disks << d
        end
      end
      # pkgbase (install_type: packages) — Phase 2 : PARITÉ COMPLÈTE avec
      # tarball. install-pkgbase.sh gère multi-disque + RAID + pools data,
      # crée les users (groupes + clés + sudo), installe les packages, et
      # configure le SSH root selon le profil : COUPÉ (PermitRootLogin no,
      # durcissement historique) hors profil ; CLÉ-SEULE (prohibit-password
      # + clés dans /root) en profil Option I = porte de secours fail-safe.
      # Les deux templates (tarball + pkgbase) appliquent la même logique.
      @users.each(&.validate!)

      @mfsbsd_url = iso_url || self.class.default_mfsbsd_url(@mfsbsd_version)
    end

    # Conservée (rétro-compat) ; plus levée depuis le câblage pkgbase.
    class PkgbaseNotYetImplemented < Exception
    end

    # Levée quand `install_type: packages` est demandé avec une option
    # hors périmètre Phase 1 (multi-disque, RAID, pools data, packages).
    class PkgbaseScopeUnsupported < Exception
    end

    VALID_RAID          = %w[stripe mirror raidz raidz2 raidz3 mirror_stripe]
    VALID_INSTALL_TYPES = %w[distribution_sets packages]

    def self.default_mfsbsd_url(mfsbsd_version : String) : String
      DEFAULT_MFSBSD_URL_TEMPLATE.gsub("__VERSION_MFS__", mfsbsd_version)
    end

    # Alias rétrocompat — ancien paramètre iso_url.
    def iso_url : String
      @mfsbsd_url
    end

    # Chemin local (côté rescue) où l'image mfsBSD SE est téléchargée.
    # **Inclut la version** pour qu'un changement de version upstream
    # (ex: 14.2 → 15.0) force un nouveau téléchargement au lieu de
    # réutiliser un cache périmé d'une version précédente. L'extension
    # provient de l'URL (.iso GitHub, .img vx.sk).
    def mfsbsd_local_path : String
      ext = File.extname(URI.parse(@mfsbsd_url).path.to_s)
      ext = ".iso" if ext.empty?
      "#{WORK_DIR}/mfsbsd-se-#{@mfsbsd_version}#{ext}"
    end

    def target_disk : String
      @disks.first
    end

    def run : SSH::Connection
      log_step("2.1 vérifie que le rescue tourne bien sous Linux") { verify_linux_rescue }
      log_step("2.2 NOGO si BSD déjà en place sur #{all_qemu_disks.join(", ")}") { check_target_disks_no_bsd }
      log_step("2.3 installe qemu-system-x86, ovmf, sshpass et curl côté rescue") { install_packages }
      log_step("2.4 télécharge l'image mfsBSD SE #{@mfsbsd_version} si nécessaire") { download_mfsbsd_if_needed }
      log_step("2.5 dépose #{@install_type == "packages" ? "install-pkgbase.sh" : "installerconfig"} + driver shell sur le rescue") do
        prepare_ovmf_vars
        if @install_type == "packages"
          upload_install_pkgbase
        else
          @rescue_conn.write_file(INSTALLERCFG, render_installerconfig, mode: "0644")
        end
        upload_driver_script
      end
      # NB : `beryl follow-install <host>` reste disponible pour
      # suivre bsdinstall en direct depuis un autre terminal. On
      # ne l'affiche plus en encadré parce qu'en flow nominal
      # (~90 s), l'opérateur n'a pas le temps d'ouvrir un second
      # terminal. À garder pour debug nouveau provider ou flow
      # FreeBSD inhabituel.
      install_label = @install_type == "packages" ? "pkgbase (FreeBSD-* via pkg --rootdir)" : "bsdinstall + tarballs"
      log_step("3 QEMU + mfsBSD : install #{install_label} + post-install no-chroot (typiquement 1-3 min)") do
        @rescue_conn.exec("bash #{Process.quote(RESCUE_RUN_VM_PATH)}")
      end
      # Étape 4 : on sort du `log_step` animé car `wait_for_installed_ssh`
      # loggue ligne par ligne chaque tentative SSH (exit code / stderr /
      # exception). Même pattern que `default_wait_for_ssh` dans rescue.cr
      # — un ticker masque les vrais motifs d'échec.
      log "4 reboot bare metal, attente SSH du FreeBSD installé (typiquement 3-7 min)"
      reboot_bare_metal
      wait_for_installed_ssh
    end

    # Rend l'installerconfig minimaliste (préambule seul, pas de chroot).
    # ZFSBOOT_DISKS : dans la VM QEMU, les disques passthrough sont
    # vtbd1, vtbd2, … (vtbd0 est l'image mfsBSD elle-même). Ordre =
    # ordre d'apparition dans le `-drive` côté QEMU.
    def render_installerconfig : String
      zfsboot_disks = (1..@disks.size).map { |i| "vtbd#{i}" }.join(" ")
      TEMPLATE_INSTALLERCONFIG
        .gsub("__HOSTNAME__", @hostname)
        .gsub("__ZFSBOOT_DISKS__", zfsboot_disks)
        .gsub("__ZFSBOOT_VDEV_TYPE__", @raid)
        .gsub("__POOL_NAME__", @pool_name)
        .gsub("__SWAP_GB__", @swap_gb.to_s)
    end

    # Rend le driver shell. Tous les placeholders de la template sont
    # substitués ici (noms mfsbsd, OVMF, QEMU args, users, packages, sudoers).
    def render_rescue_run_vm : String
      TEMPLATE_RESCUE_RUN_VM
        .gsub("__VM_HOST__", VM_SSH_HOST)
        .gsub("__VM_PORT__", VM_SSH_PORT.to_s)
        .gsub("__VM_PASSWORD__", MFSBSD_ROOT_PASSWORD)
        .gsub("__INSTALLERCFG_PATH__", INSTALLERCFG)
        .gsub("__VM_BOOT_SEC__", VM_BOOT_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__QEMU_MAX_SEC__", QEMU_MAX_RUNTIME.total_seconds.to_i.to_s)
        .gsub("__QEMU_PATTERN__", QEMU_PATTERN)
        .gsub("__QEMU_SERIAL__", QEMU_SERIAL)
        .gsub("__QEMU_CPUS__", @qemu_cpus.to_s)
        .gsub("__QEMU_RAM_MB__", @qemu_ram_mb.to_s)
        .gsub("__OVMF_CODE_SOURCE__", OVMF_CODE_SOURCE)
        .gsub("__OVMF_VARS_PATH__", OVMF_VARS_PATH)
        .gsub("__MFSBSD_PATH__", mfsbsd_local_path)
        .gsub("__QEMU_TARGET_DISKS__", qemu_target_disks_args)
        .gsub("__DISTSITE__", "http://ftp.freebsd.org/pub/FreeBSD/releases/amd64/#{@freebsd_version}-RELEASE")
        .gsub("__FREEBSD_VERSION__", @freebsd_version)
        .gsub("__ABI__", @abi)
        .gsub("__HOSTNAME__", @hostname)
        .gsub("__FQDN__", @fqdn)
        .gsub("__TIMEZONE__", @timezone)
        .gsub("__USERS_TSV__", @users.map(&.to_tsv).join("\n"))
        .gsub("__PACKAGES__", @packages.join(" "))
        .gsub("__SUDOERS_CONTENT_B64__", sudoers_base64)
        .gsub("__DATA_POOLS_SCRIPT_B64__", data_pools_script_b64)
        .gsub("__SYSTEM_DATASETS_SCRIPT_B64__", system_datasets_script_b64)
        .gsub("__ROOT_KEYS_B64__", root_authorized_keys_b64)
        .gsub("__UNLOCK_GATE_B64__", unlock_gate_b64)
        .gsub("__HOST_KEY_B64__", host_key_b64)
        .gsub("__HOST_KEY_PUB_B64__", host_key_pub_b64)
        .gsub("__INSTALL_TYPE__", @install_type)
        .gsub("__INSTALL_PKGBASE_PATH__", INSTALL_PKGBASE_PATH)
    end

    # Rend le script d'install pkgbase (autonome). Multi-disque (Phase 2) :
    # le pool boot s'étend sur vtbd1..vtbd(N) (N = @disks.size ; vtbd0 =
    # mfsBSD), assemblés selon @raid (stripe/mirror/raidz…). Les pools
    # data (vtbd(N+1)..) sont créés via le même `data_pools_script` que le
    # chemin tarball (mapping vtbd, cachefile, chiffrement réutilisés).
    # Clés root = union des clés SSH des users déclarés.
    def render_install_pkgbase : String
      boot_disks = (1..@disks.size).map { |i| "/dev/vtbd#{i}" }.join(" ")
      TEMPLATE_INSTALL_PKGBASE
        .gsub("__BOOT_DISKS__", boot_disks)
        .gsub("__BOOT_RAID__", @raid)
        .gsub("__POOL_NAME__", @pool_name)
        .gsub("__HOSTNAME__", @hostname)
        .gsub("__FQDN__", @fqdn)
        .gsub("__ABI__", @abi)
        .gsub("__BASE_RELEASE__", Beryl::Bootstrap.base_release_branch(@freebsd_version))
        .gsub("__SWAP_GB__", @swap_gb.to_s)
        .gsub("__BOOT_ASHIFT__", @boot_ashift.to_s)
        .gsub("__TIMEZONE__", @timezone)
        .gsub("__USERS_TSV_B64__", pkgbase_users_tsv_b64)
        .gsub("__PACKAGES__", @packages.join(" "))
        .gsub("__SUDOERS_B64__", pkgbase_sudoers_b64)
        .gsub("__DATA_POOLS_SCRIPT_B64__", data_pools_script_b64)
        .gsub("__SYSTEM_DATASETS_SCRIPT_B64__", system_datasets_script_b64)
        .gsub("__ROOT_KEYS_B64__", root_authorized_keys_b64)
        .gsub("__UNLOCK_GATE_B64__", unlock_gate_b64)
        .gsub("__HOST_KEY_B64__", host_key_b64)
        .gsub("__HOST_KEY_PUB_B64__", host_key_pub_b64)
        .gsub("__LOADER_EXTRA_B64__", "")
        .gsub("__POST_INSTALL_B64__", "")
    end

    # Users encodés en TSV (name|pgroup|sgroups|shell|key1,key2 par ligne),
    # base64 pour éviter tout souci de quoting des clés. install-pkgbase.sh
    # crée chaque user (groupes + clés + sudo) au bootstrap. L'accès root SSH
    # suit le profil (cf. root_authorized_keys_b64) : coupé hors profil, clé-
    # seule fail-safe en Option I.
    private def pkgbase_users_tsv_b64 : String
      Base64.strict_encode(@users.map(&.to_tsv).join("\n") + "\n")
    end

    # Contenu sudoers (ex. "%wheel ALL=(ALL) NOPASSWD:ALL"), base64. Vide
    # si aucun (install-pkgbase.sh saute alors le bloc).
    private def pkgbase_sudoers_b64 : String
      return "" if @sudoers.empty?
      Base64.strict_encode(@sudoers.join("\n") + "\n")
    end

    # Ordre global des disques passés à QEMU : boot d'abord, puis pools
    # data dans l'ordre de déclaration. Les index QEMU correspondent :
    # vtbd0 = mfsBSD, vtbd1..vtbd(N) = boot, vtbd(N+1).. = data.
    def all_qemu_disks : Array(String)
      @disks + @data_pools.flat_map(&.disks)
    end

    # Args `-drive` pour chaque disque cible passthrough dans QEMU.
    # Inclut boot ET pools data : on veut que la VM voie tout pour
    # créer les pools data post-install dans le même `qemu-system-x86_64`.
    # Chaque disque devient un vtbd* dans la VM (vtbd0=mfsBSD, vtbd1+=cibles).
    def qemu_target_disks_args : String
      all_qemu_disks.map do |disk|
        "-drive file=#{disk},format=raw,if=virtio,cache=none"
      end.join(" ")
    end

    # Script shell (non base64) qui crée les pools data sous /mnt via
    # `zpool create`. Vide si aucun pool data. Pour chaque pool :
    #
    #   zpool create -f -R /mnt -m <mountpoint> <nom> <vdev...>
    #   zpool set cachefile=/mnt/boot/zfs/zpool.cache <nom>
    #
    # `-R /mnt` = altroot : les cache files ZFS écrivent sous /mnt
    # (bon emplacement au reboot bare metal). `-f` car les disques
    # sont neufs, mais `zpool create` chipote parfois sur résidus.
    #
    # Le `zpool set cachefile` est INDISPENSABLE : sans lui,
    # l'export final (`zpool export -a`) retire le pool du cache,
    # et au reboot bare-metal FreeBSD ne retrouve plus que zroot
    # dans `/boot/zfs/zpool.cache`. Le pool data existe sur disque
    # (visible via `zpool import`) mais doit être importé à la main.
    # Constaté terrain quantas.example.net 24 avril 2026.
    #
    # Pointer vers `/mnt/boot/zfs/zpool.cache` (le cachefile du
    # système cible, dans zroot altroot /mnt) garantit qu'au reboot,
    # le rc.d/zfs du FreeBSD installé importe les deux pools.
    #
    # *Pools chiffrés* : si `encryption_key_hex` est posé, on génère :
    #
    #   - Un bloc `{ ... }` qui décode la clé base64 dans une variable
    #     locale `KEY` (jamais en argument de commande).
    #   - `zpool create -O encryption=on -O keyformat=hex -O keylocation=prompt …`
    #     avec la clé fournie sur stdin.
    #   - `unset KEY` pour libérer la mémoire shell après l'usage.
    #   - PAS de `zpool set cachefile` : on EXCLUT le pool chiffré du
    #     cache pour qu'au reboot bare-metal, FreeBSD ne tente pas
    #     d'importer un pool dont la clé n'est pas chargée. L'opérateur
    #     fera `beryl unlock` (qui appelle `zpool import` + `zfs load-key`).
    #     Voir `zpool-encryption-architecture.adoc` § « Au bootstrap ».
    #
    # Le script complet est ensuite encodé en base64 et exécuté côté VM
    # via `bash -c "$(echo ... | base64 -d)"` — la clé hex n'apparaît
    # jamais dans la ligne de commande.
    def data_pools_script : String
      return "" if @data_pools.empty?
      lines = [] of String
      boot_count = @disks.size
      vtbd_index = boot_count + 1 # vtbd(boot_count+1) = premier disque data
      @data_pools.each do |pool|
        # Partitionnement des disques data AVANT le zpool create, comme le
        # pool boot : 1 partition freebsd-zfs alignée 1 Mio + label gpt
        # `<pool><i>` → le pool repose sur /dev/gpt/<pool><i> (noms stables
        # et cohérents sur le bare-metal, insensibles au renommage adaN),
        # plutôt que des disques entiers (vtbd → mélange ada/diskid). Le
        # labelclear/destroy nettoie d'éventuels résidus (re-bootstrap).
        labels = [] of String
        pool.disks.size.times do |j|
          vtbd = "vtbd#{vtbd_index + j}"
          label = "#{pool.name}#{j}"
          lines << "zpool labelclear -f #{vtbd} 2>/dev/null || true"
          lines << "gpart destroy -F #{vtbd} 2>/dev/null || true"
          lines << "gpart create -s gpt #{vtbd}"
          lines << "gpart add -t freebsd-zfs -a 1m -l #{label} #{vtbd}"
          labels << "/dev/gpt/#{label}"
        end
        vdev = pool.vdev_spec(labels)
        if key_hex = pool.encryption_key_hex
          # Clé hex en base64 (les 64 chars hex eux-mêmes ne contiennent
          # pas de caractère spécial, mais on garde l'encodage pour
          # rester homogène avec le reste du script et être robuste à
          # tout éventuel trailing whitespace / quoting shell).
          key_b64 = Base64.strict_encode(key_hex)
          lines << "{"
          lines << "  KEY=$(echo '#{key_b64}' | base64 -d)"
          lines << "  printf '%s' \"$KEY\" | zpool create -f -o ashift=#{pool.ashift} " \
                   "-O encryption=on -O keyformat=hex -O keylocation=prompt " \
                   "-R /mnt -m #{pool.mountpoint} #{pool.name} #{vdev}"
          lines << "  unset KEY"
          lines << "}"
          # Pas de cachefile : pool chiffré → import manuel via beryl unlock.
          # Export propre pour que le pool ne soit pas en état importé
          # au moment du poweroff de la VM (sinon la clé persiste en RAM
          # de la VM et serait imprimée dans serial.log si crash).
          lines << "zfs unmount #{pool.name} 2>/dev/null || true"
          lines << "zpool export #{pool.name}"
        else
          lines << "zpool create -f -o ashift=#{pool.ashift} -R /mnt -m #{pool.mountpoint} #{pool.name} #{vdev}"
          lines << "zpool set cachefile=/mnt/boot/zfs/zpool.cache #{pool.name}"
        end
        vtbd_index += pool.disks.size
      end
      lines.join("\n") + "\n"
    end

    # Version base64 du script pour injection dans le template shell
    # (évite les problèmes de quoting). Vide si aucun pool data.
    def data_pools_script_b64 : String
      script = data_pools_script
      return "" if script.empty?
      Base64.strict_encode(script)
    end

    # Script ZFS des datasets système du profil C+ (`profile: standard`).
    # Exécuté SUR la VM APRÈS le remount de zroot sur /mnt, AVANT le post-install
    # (users/packages écrivent alors DANS les datasets chiffrés montés, pas dans
    # `zroot/ROOT/default` qui serait masqué au montage). Flux :
    #
    #   1. Encryptionroot `zroot/encrypted` (non monté), clé 64-hex via stdin.
    #   2. Datasets enfants chiffrés (héritent la clé) + datasets clairs, chacun
    #      avec sa compression et son mountpoint (altroot /mnt → /mnt/<mp>).
    #
    # La clé n'apparaît jamais en argv (base64 → $KEY → stdin). L'`zpool export -a`
    # final du template largue la clé → datasets verrouillés au reboot bare-metal
    # (l'opérateur fait `beryl unlock`). Vide si pas de profil.
    def system_datasets_script : String
      return "" if @system_datasets.empty?
      er = @encryption_root.not_nil!
      key_b64 = Base64.strict_encode(@system_datasets_key_hex.not_nil!)
      lines = [] of String
      lines << "{"
      lines << "  KEY=$(echo '#{key_b64}' | base64 -d)"
      lines << "  printf '%s' \"$KEY\" | zfs create -o encryption=on -o keyformat=hex " \
               "-o keylocation=prompt -o canmount=off -o mountpoint=none #{er}"
      lines << "  unset KEY"
      lines << "}"
      @system_datasets.each do |ds|
        # Chiffré → enfant de l'encryptionroot (hérite la clé) ; clair → sous le
        # pool boot. Dans les deux cas : compression + mountpoint explicites.
        lines << "zfs create -o compression=#{ds.compression} -o mountpoint=#{ds.mountpoint} #{ds.name}"
      end
      lines.join("\n") + "\n"
    end

    def system_datasets_script_b64 : String
      script = system_datasets_script
      return "" if script.empty?
      Base64.strict_encode(script)
    end

    # Clés à autoriser pour `root` (base64, une par ligne). UNIQUEMENT en
    # Option I (`/home` chiffré) : root clé-seule devient la porte de secours
    # fail-safe lisible avant l'unlock (`/root` est clair), `beryl unlock` s'y
    # connecte. Vide sinon → root reste coupé (durcissement historique).
    # Voir zpool-encryption-architecture.adoc § « Accès SSH au boot ».
    #
    # Chaque clé est RESTREINTE à la commande imposée `Beryl::UnlockGate`
    # (`restrict,command="…"`) : root ne sert qu'au déverrouillage ZFS, jamais
    # à une session (sshd : `PermitRootLogin forced-commands-only`).
    def root_authorized_keys_b64 : String
      return "" if @system_datasets.empty?
      keys = @users.flat_map(&.ssh_keys).uniq
      return "" if keys.empty?
      Base64.strict_encode(keys.map { |k| Beryl::UnlockGate.root_key_line(k) + "\n" }.join)
    end

    # Clé d'hôte privée / publique (base64), vides sans clé fournie.
    def host_key_b64 : String
      @host_key.try { |k| Base64.strict_encode(k.private_key) } || ""
    end

    def host_key_pub_b64 : String
      @host_key.try { |k| Base64.strict_encode(k.public_key + "\n") } || ""
    end

    # Script de la commande imposée de root (base64). Vide hors profil.
    def unlock_gate_b64 : String
      @system_datasets.empty? ? "" : Beryl::UnlockGate.script_b64
    end

    # Contenu base64 du fichier sudoers (chaque ligne == une règle).
    # Vide si aucune règle → le driver shell skip la création du fichier.
    def sudoers_base64 : String
      return "" if @sudoers.empty?
      content = @sudoers.join('\n') + "\n"
      Base64.strict_encode(content)
    end

    private def verify_linux_rescue : Nil
      uname = @rescue_conn.exec("uname -s").stdout.strip
      raise "le rescue ne tourne pas sous Linux (uname -s = #{uname.inspect})" unless uname == "Linux"
    end

    private def check_target_disks_no_bsd : Nil
      all_qemu_disks.each { |disk| check_disk_no_bsd(disk) }
    end

    private def check_disk_no_bsd(disk : String) : Nil
      zpool_out = @rescue_conn.exec(
        "zpool import -d #{Process.quote(disk)} 2>&1 || true",
        raise_on_error: false,
      ).stdout
      if zpool_out =~ /pool:\s+(\S+)/
        raise TargetDiskNotEmpty.new(
          "NOGO : #{disk} porte déjà un pool ZFS importable (#{$1}).\n" \
          "Réinstallez un rescue propre via le panel de l'hébergeur (OVH → Install → Debian),\n" \
          "ou utilisez `beryl wipe #{@follow_hint_host_name || @hostname}`.\n" \
          "beryl ne wipe JAMAIS un disque existant sans confirmation explicite."
        )
      end
      parts_out = @rescue_conn.exec(
        "lsblk -no PARTTYPENAME #{Process.quote(disk)} 2>/dev/null | sort -u",
        raise_on_error: false,
      ).stdout
      if parts_out =~ /freebsd/i
        found = parts_out.lines.map(&.strip).reject(&.empty?).join(", ")
        raise TargetDiskNotEmpty.new(
          "NOGO : #{disk} contient des partitions BSD (#{found}).\n" \
          "Réinstallez un rescue propre via le panel de l'hébergeur (OVH → Install → Debian),\n" \
          "ou utilisez `beryl wipe #{@follow_hint_host_name || @hostname}`.\n" \
          "beryl ne wipe JAMAIS un disque existant sans confirmation explicite."
        )
      end
    end

    # Après le redémarrage, le serveur répond de nouveau en rescue Linux : la
    # bascule sur le disque (API de l'hébergeur) n'a pas pris.
    class BackInRescue < Exception
      def initialize(host : String)
        super("#{host} est REVENU au rescue Linux après le redémarrage : la bascule sur le disque " \
              "n'a pas pris (API de l'hébergeur). FreeBSD est installé ; relancez `beryl boot-hd <host>`.")
      end
    end

    class TargetDiskNotEmpty < Exception
    end

    private def install_packages : Nil
      @rescue_conn.exec(
        "mkdir -p #{Process.quote(WORK_DIR)} && " \
        "DEBIAN_FRONTEND=noninteractive apt-get update -qq && " \
        "DEBIAN_FRONTEND=noninteractive apt-get install -y -qq qemu-system-x86 ovmf sshpass curl"
      )
    end

    private def download_mfsbsd_if_needed : Nil
      @rescue_conn.exec(self.class.download_command(mfsbsd_local_path, @mfsbsd_url, @iso_sha256))
    end

    # Commande (rescue Linux) de téléchargement de l'image. Avec une
    # empreinte : vérifiée par `sha256sum -c`, y compris pour une image
    # déjà en cache ; une image qui ne correspond pas est effacée et la
    # commande échoue (rien n'est démarré). Pure, exposée pour les specs.
    def self.download_command(path : String, url : String, sha256 : String?) : String
      quoted = Process.quote(path)
      fetch = "test -s #{quoted} || curl -fLo #{quoted} #{Process.quote(url)}"
      return fetch unless sha256
      raise ArgumentError.new("empreinte sha256 invalide : #{sha256.inspect}") unless sha256.matches?(/\A[0-9a-f]{64}\z/)
      check = "printf '%s  %s\\n' #{sha256} #{quoted} | sha256sum -c --status -"
      "#{fetch} && { #{check} || { rm -f #{quoted}; echo 'image mfsBSD : empreinte sha256 inattendue (image effacée)' >&2; exit 1; }; }"
    end

    private def prepare_ovmf_vars : Nil
      @rescue_conn.exec(
        "cp -f #{Process.quote(OVMF_VARS_SOURCE)} #{Process.quote(OVMF_VARS_PATH)}"
      )
    end

    private def upload_driver_script : Nil
      File.tempfile(prefix: "beryl-rescue-run-", suffix: ".sh") do |tmp|
        tmp.print(render_rescue_run_vm)
        tmp.close
        @rescue_conn.upload(tmp.path, RESCUE_RUN_VM_PATH)
      end
      @rescue_conn.exec("chmod 755 #{Process.quote(RESCUE_RUN_VM_PATH)}")
    end

    # Dépose le script d'install pkgbase rendu sur le rescue (le driver
    # le scp ensuite dans la VM mfsBSD et l'exécute).
    private def upload_install_pkgbase : Nil
      File.tempfile(prefix: "beryl-install-pkgbase-", suffix: ".sh") do |tmp|
        tmp.print(render_install_pkgbase)
        tmp.close
        @rescue_conn.upload(tmp.path, INSTALL_PKGBASE_PATH)
      end
      @rescue_conn.exec("chmod 755 #{Process.quote(INSTALL_PKGBASE_PATH)}")
    end

    private def hint_follow_bsdinstall : Nil
      border = "# " + "=" * 77
      STDERR.puts border
      STDERR.puts "# Pour suivre bsdinstall en direct depuis un autre terminal :"
      if name = @follow_hint_host_name
        STDERR.puts "#   beryl follow-install #{name}"
      else
        STDERR.puts "#   beryl follow-install <host>"
      end
      STDERR.puts border
    end

    # Annonce + sleep de grâce (le serveur doit tomber avant qu'on polle,
    # sinon le 1er SSH réussit sur l'ancienne session). Visible, sinon
    # ~30 s de silence après l'en-tête de l'étape 4 → « où sont les lignes ? ».
    private def grace_sleep : Nil
      log "4 reboot envoyé — attente #{REBOOT_GRACE_PERIOD.total_seconds.to_i}s que le serveur redémarre avant le polling SSH…"
      sleep REBOOT_GRACE_PERIOD
    end

    private def reboot_bare_metal : Nil
      # OVH : API boot_from_disk → reboot hardware OVH sur disque ; VPS :
      # netbootMode « local » + redémarrage.
      if client = @ovh_client
        if svc = @ovh_service_name
          if @ovh_vps
            # Mode de démarrage « local », puis redémarrage si OVH n'en a pas
            # lancé un de lui-même (cf. `Beryl::CLI::VpsRescue`).
            ovh = Beryl::Providers::Ovh.new(client)
            ovh.vps_netboot!(svc, "local")
            sleep 10.seconds
            ovh.vps_reboot!(svc) unless ovh.vps_task_pending?(svc)
            grace_sleep
            return
          end
          client.dedicated_servers.boot_from_disk(svc)
          grace_sleep
          return
        end
      end
      # Dedibox : helper reboot_to_disk du shard dedibox-api 0.1.3
      # qui encapsule boot_normal + reboot(reason). La sémantique
      # « sans boot_normal, le reboot laisse le serveur en rescue »
      # vit côté shard, pas ici.
      if ddx = @dedibox_client
        if sid = @dedibox_server_id
          ddx.servers.reboot_to_disk(sid, reason: "beryl post-bootstrap")
          grace_sleep
          return
        end
      end
      # Scaleway : `reboot(boot_type=Normal)` change le boot_type
      # API ET déclenche le reboot. Sans cet appel, le serveur
      # redémarre mais Scaleway le réamorce en rescue (boot_type
      # encore `rescue` depuis `beryl rescue`). Constaté terrain
      # chouquette 25 avril 2026 : sans cette branche, l'étape 4
      # tournait indéfiniment en pollant un rescue Ubuntu qui
      # répondait `Linux` au lieu du FreeBSD attendu.
      if scw = @scaleway_client
        if sid = @scaleway_server_id
          scw.baremetal.servers.reboot(
            server_id: sid,
            zone: @scaleway_zone,
            boot_type: ScalewayApi::Endpoints::Baremetal::BootType::Normal,
          )
          grace_sleep
          return
        end
      end
      # Sans API hébergeur : reboot depuis le rescue Linux. Peut
      # marcher (selon comment l'hébergeur gère son boot_mode) ou
      # pas — Dedibox p.ex. reviendrait en rescue sans l'API call
      # au-dessus.
      @rescue_conn.exec(
        "sync && (reboot -f 2>/dev/null || echo b > /proc/sysrq-trigger)",
        raise_on_error: false,
      )
      grace_sleep
    end

    # Attend que le FreeBSD fraîchement installé réponde en SSH. Pas
    # de log en propre ici : l'appelant enveloppe déjà cet appel dans
    # un `log_step("4 — reboot bare metal … attente SSH")` qui porte
    # le compteur vivant `[NNNs]`. Double affichage = ligne mélangée,
    # observé sur loulou le 23 avril 2026.
    private def wait_for_installed_ssh : SSH::Connection
      # Réutilise l'identity_file du rescue : c'est la clé OPS locale,
      # qui DOIT aussi avoir été injectée dans `~admin/.ssh/authorized_keys`
      # pendant le post-install (via `user.ssh_keys` du YAML). Sans ça,
      # `BatchMode=yes` forcé par le shard ssh fait échouer silencieusement
      # l'auth publickey et le polling tourne dans le vide.
      #
      # Log par tentative (~30s d'intervalle) : l'ancien code tournait
      # en silence jusqu'au timeout 10 min sans dire pourquoi SSH
      # échouait. Terrain chouquette (25 avril 2026) : TCP ouvert,
      # mais boucle qui continue — impossible de diagnostiquer sans
      # output. Maintenant, chaque échec affiche le motif (exit code,
      # stderr, classe d'exception).
      conn = Beryl.ssh_connection(
        host: @rescue_conn.host,
        user: @installed_user,
        port: @installed_port,
        identity_file: @rescue_conn.identity_file,
      )
      deadline = Time.instant + SSH_WAIT_TIMEOUT
      start = Time.instant
      attempt = 0
      rescue_hits = 0
      warned_denied = false
      while Time.instant < deadline
        attempt += 1
        elapsed = (Time.instant - start).total_seconds.to_i
        begin
          result = conn.exec("uname -s", raise_on_error: false)
          if result.success? && result.stdout.strip == "FreeBSD"
            log "4 SSH #{@installed_user}@#{@rescue_conn.host} répond FreeBSD après #{elapsed}s (tentative #{attempt})"
            return conn
          end
          # Exit != 0 ou stdout inattendu (ex: encore en rescue Linux)
          stderr_snippet = result.stderr.strip[0, 120]? || ""
          log "4 tentative #{attempt} à #{elapsed}s : exit=#{result.exit_code} stdout=#{result.stdout.strip.inspect[0, 60]} stderr=#{stderr_snippet.inspect}"
          if result.stderr.includes?("Permission denied") && (Time.instant - start) >= RESCUE_SUSPECT_AFTER
            case self.class.denied_verdict(probe_rescue_os)
            when :rescue
              rescue_hits += 1
              raise BackInRescue.new(@rescue_conn.host) if rescue_hits >= 2
            when :freebsd
              rescue_hits = 0
              unless warned_denied
                log "4 ⚠ FreeBSD répond (root) mais #{@installed_user} est refusé : sa clé SSH manque-t-elle dans authorized_keys ?"
                warned_denied = true
              end
            else
              rescue_hits = 0
            end
          end
        rescue ex : BackInRescue
          raise ex
        rescue ex
          # Typique : Connection refused (sshd pas encore up), timeout,
          # Permission denied (clé pas dans authorized_keys).
          log "4 tentative #{attempt} à #{elapsed}s : #{ex.class.name}: #{ex.message.try(&.[0, 160])}"
        end
        sleep SSH_POLL_INTERVAL
      end
      raise "timeout : le FreeBSD installé n'a pas répondu en SSH au bout de #{SSH_WAIT_TIMEOUT.total_minutes.to_i} min (voir log par tentative ci-dessus)"
    end

    # Système qui répond à root avec la clé du rescue (nil : pas de réponse).
    private def probe_rescue_os : String?
      result = @rescue_conn.exec("uname -s", raise_on_error: false)
      result.success? ? result.stdout.strip : nil
    rescue
      nil
    end

    # `admin` refusé : `Linux` à root = serveur revenu au rescue ; `FreeBSD`
    # = FreeBSD démarré mais clé d'admin refusée ; sinon, rien de sûr.
    def self.denied_verdict(root_os : String?) : Symbol
      case root_os
      when "Linux"   then :rescue
      when "FreeBSD" then :freebsd
      else                :unknown
      end
    end

    def self.timestamp : String
      Beryl.format_timestamp(Time.local)
    end

    # Wrapper vers `Beryl.log_step` avec le préfixe figé pour ce module.
    # Garde les call sites compacts (pas de prefix à répéter) tout en
    # partageant la mécanique de compteur `[NNNs]` avec rescue/boot-hd.
    private def log_step(label : String, & : -> T) : T forall T
      Beryl.log_step("beryl bootstrap mfsbsd", label) { yield }
    end

    private def log(message : String) : Nil
      STDERR.puts "[#{self.class.timestamp}] #{Beryl.log_tag("beryl bootstrap mfsbsd")} #{Beryl.format_step(message)}"
    end
  end
end
