require "base64"
require "./mfsbsd_release"

module Beryl::Bootstrap
  # Disque d'une machine virtuelle FreeBSD, installé comme un serveur : même
  # script `install-pkgbase.sh` (sets `minimal` + `base` + noyau, sans
  # `-dbg`, `lib32` ni `tests`), exécuté depuis l'image mfsBSD maison
  # démarrée dans une VM provisoire :
  #
  # * hôte Linux (recette `kvm-freebsd-guest`) : QEMU, réseau
  #   « utilisateur » (DHCP de QEMU, SSH redirigé sur 127.0.0.1) ;
  # * hôte FreeBSD (recette `bhyve-freebsd-guest`) : bhyve, branché sur le
  #   pont des VM, adresse fixe (`address`, `gateway`, `nameservers`)
  #   donnée à mfsBSD par le chargeur, puis écrite dans l'invité.
  #
  # Réglages propres à la VM : un seul disque (`/dev/vtbd0`, pool
  # `zroot` sans redondance, ashift 12), petite swap, console sur le port
  # série (sans carte graphique). Le compte d'administration entre
  # dans `wheel`, avec sa clé et sudo sans mot de passe ; root reste coupé.
  class VmDisk
    TEMPLATE_INSTALL = {{ read_file("#{__DIR__}/templates/install-pkgbase.sh") }}
    TEMPLATE_DRIVER  = {{ read_file("#{__DIR__}/templates/vm-disk-install.sh") }}
    TEMPLATE_BHYVE   = {{ read_file("#{__DIR__}/templates/vm-disk-install-bhyve.sh") }}

    # Port de l'hôte (127.0.0.1) redirigé vers le SSH de mfsBSD le temps
    # de l'installation ; distinct du port de la VM définitive.
    INSTALL_SSH_PORT     = 2224
    MFSBSD_ROOT_PASSWORD = "mfsroot"
    POOL                 = "zroot"
    ASHIFT               = 12
    SWAP_GB              =  1
    # Délais du pilote : démarrage de mfsBSD, installation, arrêt de QEMU.
    BOOT_TIMEOUT    = 5.minutes
    INSTALL_TIMEOUT = 60.minutes
    STOP_TIMEOUT    = 3.minutes
    # Console sur le port série (QEMU lancé avec `-vga none`).
    LOADER_EXTRA = <<-LOADER
      autoboot_delay="3"
      console="comconsole"
      LOADER
    PACKAGES = ["sudo"]
    # Nom de la VM bhyve provisoire (une installation à la fois par hôte).
    BHYVE_INSTALL_VM = "beryl-install"

    getter path : String
    getter size : String
    getter release : String
    getter hostname : String
    getter user : String
    getter key : String
    getter mfsbsd_url : String
    getter mfsbsd_sha256 : String
    getter owner : String
    getter memory : String
    getter cpus : String
    # Hôte FreeBSD (bhyve) seulement : pont des VM, adresse fixe de l'invité
    # (CIDR), passerelle et serveurs DNS (séparés par des espaces). nil sur
    # un hôte Linux (réseau « utilisateur » de QEMU).
    getter bridge : String?
    getter address : String?
    getter gateway : String?
    getter nameservers : String?

    def initialize(@path : String, @size : String, @release : String, @hostname : String,
                   @user : String, @key : String, @mfsbsd_url : String, @mfsbsd_sha256 : String,
                   @owner : String, @memory : String, @cpus : String,
                   @bridge : String? = nil, @address : String? = nil, @gateway : String? = nil,
                   @nameservers : String? = nil)
    end

    # Hôte bhyve : réseau fixe fourni.
    def bhyve? : Bool
      !@address.nil?
    end

    # Erreurs de paramètres (vide = tout est bon), vérifiées avant toute
    # action sur l'hôte.
    def errors : Array(String)
      errs = [] of String
      errs << "release `#{@release}` : attendu X.Y (ex. 15.1)" unless @release.matches?(/\A\d+\.\d+\z/)
      errs << "mfsbsd_sha256 : 64 caractères hexadécimaux attendus" unless @mfsbsd_sha256.matches?(/\A[0-9a-f]{64}\z/i)
      errs << "mfsbsd_url : adresse https attendue" unless @mfsbsd_url.matches?(%r{\Ahttps://[^\s"'`$\\]+\z})
      errs << "size `#{@size}` : taille QEMU attendue (ex. 100G)" unless @size.matches?(/\A\d+[KMGT]?\z/)
      errs << "memory `#{@memory}` : taille QEMU attendue (ex. 4G)" unless @memory.matches?(/\A\d+[MG]?\z/)
      errs << "cpus `#{@cpus}` : entier attendu" unless @cpus.matches?(/\A[1-9]\d*\z/)
      errs << "owner `#{@owner}` : attendu compte:groupe" unless @owner.matches?(/\A[a-z_][a-z0-9_-]*:[a-z_][a-z0-9_-]*\z/)
      errs << "key : clé publique SSH attendue" unless @key.matches?(/\A(ssh-|ecdsa-|sk-)\S+ \S+/)
      errs << "user `#{@user}` : nom de compte invalide" unless @user.matches?(/\A[a-z_][a-z0-9_-]*\z/)
      errs << "hostname `#{@hostname}` : nom d'hôte invalide" unless @hostname.matches?(/\A[A-Za-z0-9][A-Za-z0-9.-]*\z/)
      errs << "path `#{@path}` : chemin absolu attendu" unless @path.matches?(%r{\A/[A-Za-z0-9._/-]+\z})
      errs.concat(bhyve_errors) if bhyve?
      errs
    end

    IPV4 = /(?:\d{1,3}\.){3}\d{1,3}/

    private def bhyve_errors : Array(String)
      errs = [] of String
      errs << "address `#{@address}` : adresse IPv4 avec préfixe attendue (ex. 10.100.0.2/24)" unless @address.to_s.matches?(/\A#{IPV4}\/\d{1,2}\z/)
      errs << "gateway `#{@gateway}` : adresse IPv4 attendue" unless @gateway.to_s.matches?(/\A#{IPV4}\z/)
      errs << "nameservers `#{@nameservers}` : adresses IPv4 séparées par des espaces attendues" unless @nameservers.to_s.matches?(/\A#{IPV4}( #{IPV4})*\z/)
      errs << "bridge `#{@bridge}` : interface de pont attendue (ex. bridge0)" unless @bridge.to_s.matches?(/\Abridge\d+\z/)
      errs
    end

    def abi : String
      "FreeBSD:#{@release.split('.').first}:amd64"
    end

    # Script exécuté DANS mfsBSD : installation pkgbase sur /dev/vtbd0.
    def render_install : String
      users_tsv = "#{@user}|#{@user}|wheel|/bin/sh|#{@key}\n"
      sudoers = "#{@user} ALL=(ALL) NOPASSWD: ALL\n"
      TEMPLATE_INSTALL
        .gsub("__BOOT_DISKS__", "/dev/vtbd0")
        .gsub("__BOOT_RAID__", "stripe")
        .gsub("__POOL_NAME__", POOL)
        .gsub("__HOSTNAME__", @hostname)
        .gsub("__FQDN__", @hostname)
        .gsub("__ABI__", abi)
        .gsub("__BASE_RELEASE__", Beryl::Bootstrap.base_release_branch(@release))
        .gsub("__SWAP_GB__", SWAP_GB.to_s)
        .gsub("__BOOT_ASHIFT__", ASHIFT.to_s)
        .gsub("__TIMEZONE__", "UTC")
        .gsub("__USERS_TSV_B64__", Base64.strict_encode(users_tsv))
        .gsub("__PACKAGES__", PACKAGES.join(" "))
        .gsub("__SUDOERS_B64__", Base64.strict_encode(sudoers))
        .gsub("__DATA_POOLS_SCRIPT_B64__", "")
        .gsub("__SYSTEM_DATASETS_SCRIPT_B64__", "")
        .gsub("__ROOT_KEYS_B64__", "")
        .gsub("__UNLOCK_GATE_B64__", "")
        .gsub("__HOST_KEY_B64__", "")
        .gsub("__HOST_KEY_PUB_B64__", "")
        .gsub("__LOADER_EXTRA_B64__", Base64.strict_encode(LOADER_EXTRA + "\n"))
        .gsub("__POST_INSTALL_B64__", post_install.empty? ? "" : Base64.strict_encode(post_install))
    end

    # Fin d'installation (dans mfsBSD, système monté sur /mnt) : réseau fixe
    # de l'invité bhyve, qui n'a pas de DHCP sur le pont des VM. Vide sous
    # QEMU (DHCP du réseau « utilisateur »).
    def post_install : String
      return "" unless bhyve?
      dns = @nameservers.to_s.split.map { |ns| "nameserver #{ns}" }.join("\n")
      <<-SH
        cat >> /mnt/etc/rc.conf <<'RC'
        ifconfig_vtnet0="inet #{@address}"
        defaultrouter="#{@gateway}"
        RC
        cat > /mnt/etc/resolv.conf <<'DNS'
        #{dns}
        DNS

        SH
    end

    # Pilote exécuté sur l'hôte (root) : VM provisoire sur mfsBSD (QEMU sous
    # Linux, bhyve sous FreeBSD), installation par SSH, arrêt, puis disque
    # mis en place.
    def render_driver(install_script : String) : String
      return render_bhyve_driver(install_script) if bhyve?
      TEMPLATE_DRIVER
        .gsub("__BOOT_SEC__", BOOT_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__CPUS__", @cpus)
        .gsub("__DISK__", @path)
        .gsub("__INSTALL_SCRIPT__", install_script)
        .gsub("__INSTALL_SEC__", INSTALL_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__ISO_SHA256__", @mfsbsd_sha256.downcase)
        .gsub("__ISO_URL__", @mfsbsd_url)
        .gsub("__MEMORY__", @memory)
        .gsub("__OWNER__", @owner)
        .gsub("__PASSWORD__", MFSBSD_ROOT_PASSWORD)
        .gsub("__PORT__", INSTALL_SSH_PORT.to_s)
        .gsub("__SIZE__", @size)
        .gsub("__STOP_SEC__", STOP_TIMEOUT.total_seconds.to_i.to_s)
    end

    private def render_bhyve_driver(install_script : String) : String
      TEMPLATE_BHYVE
        .gsub("__ADDRESS__", @address.to_s)
        .gsub("__BOOT_SEC__", BOOT_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__BRIDGE__", @bridge.to_s)
        .gsub("__CPUS__", @cpus)
        .gsub("__DISK__", @path)
        .gsub("__GATEWAY__", @gateway.to_s)
        .gsub("__INSTALL_SCRIPT__", install_script)
        .gsub("__INSTALL_SEC__", INSTALL_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__ISO_SHA256__", @mfsbsd_sha256.downcase)
        .gsub("__ISO_URL__", @mfsbsd_url)
        .gsub("__MEMORY__", @memory)
        .gsub("__NAMESERVERS__", @nameservers.to_s)
        .gsub("__OWNER__", @owner)
        .gsub("__PASSWORD__", MFSBSD_ROOT_PASSWORD)
        .gsub("__SIZE__", @size)
        .gsub("__STOP_SEC__", STOP_TIMEOUT.total_seconds.to_i.to_s)
        .gsub("__VM__", BHYVE_INSTALL_VM)
    end
  end
end
