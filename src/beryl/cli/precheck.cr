require "../config"
require "ssh"
require "./scan"
require "../bootstrap/qemu_in_rescue"

# Vérifications préalables à `beryl bootstrap` : s'assure que la
# config YAML est cohérente ET que les disques déclarés correspondent
# bien à ceux physiquement présents sur le serveur en rescue.
#
# Les commandes `bootstrap` (dry-run) et `bootstrap --apply` passent toutes
# les deux par `Precheck.run`. Seul `--force` bypass les vérifs
# disques (pas la validation config YAML, qui reste gratuite et
# sans danger).
module Beryl::CLI::Precheck
  # Résultat d'un précheck : succès + disques détectés, ou liste
  # d'erreurs/avertissements. Pas d'exception : on laisse l'appelant
  # décider du code de sortie et du log.
  struct Result
    getter ok : Bool
    getter detected_disks : Array(String) # noms courts (sda, sdb, …)
    getter errors : Array(String)
    getter warnings : Array(String)
    # Mémoire, place libre et virtualisation du rescue ; nil si non mesuré.
    getter resources : Beryl::Bootstrap::RescueResources?

    def initialize(@ok, @detected_disks, @errors, @warnings, @resources = nil)
    end
  end

  # Enchaîne :
  # 1. Validation config ZFS (au moins 1 pool, pas de disque en
  #    double, raid/disks compatibles, etc.)
  # 2. Test SSH rescue (uname -s = Linux)
  # 3. Listing des disques physiques (lsblk)
  # 4. Comparaison YAML vs physique
  # 5. Aucun disque déclaré ne porte le système en cours
  # 6. Mesure du rescue (mémoire, place libre, /dev/kvm)
  def self.run(
    host : Beryl::Config::ResolvedHost,
    conn : SSH::Connection,
  ) : Result
    errors = [] of String
    warnings = [] of String
    detected = [] of String

    # 1. Validation config (VPS sans disque déclaré : après l'étape 3)
    auto_disk = host.auto_disk?
    check_zfs(host, errors) unless auto_disk
    return Result.new(false, detected, errors, warnings) unless errors.empty?

    # 2. SSH rescue
    uname = conn.exec("uname -s", raise_on_error: false).stdout.strip
    if uname != "Linux"
      errors << "le rescue ne répond pas (uname -s = #{uname.inspect}). Lancez `beryl rescue #{host.fqdn}` d'abord."
      return Result.new(false, detected, errors, warnings)
    end

    # 3. lsblk → liste des disques physiques (sda, sdb, …)
    result = conn.exec("lsblk -b -d -n -o NAME,SIZE 2>/dev/null | cat", raise_on_error: false)
    result.stdout.each_line do |raw|
      line = raw.strip
      next if line.empty?
      tokens = line.split(/\s+/)
      next if tokens.size < 2
      name = tokens[0]
      next if name.starts_with?("zram") || name.starts_with?("loop") || name.starts_with?("sr")
      size = tokens[1].to_i64?
      next unless size
      next if size < 1_000_000_000 # < 1 Go : pas un vrai disque
      detected << name
    end

    # VPS : le disque que la fiche ne nomme pas, puis la validation en attente.
    if auto_disk
      if refusal = Beryl::CLI::Scan.find_rescue_disk(host, conn)
        errors << refusal
        return Result.new(false, detected, errors, warnings)
      end
      check_zfs(host, errors)
      return Result.new(false, detected, errors, warnings) unless errors.empty?
    end

    # 4. Comparaison
    # Noms courts attendus (sda à partir de /dev/sda)
    declared_short = host.all_declared_disks.map { |d| File.basename(d) }.to_set
    detected_set = detected.to_set

    missing = (declared_short - detected_set).to_a.sort
    extra = (detected_set - declared_short).to_a.sort

    unless missing.empty?
      errors << "disques déclarés absents du serveur : #{missing.join(", ")}"
    end
    unless extra.empty?
      warnings << "disques physiques non déclarés (seront ignorés) : #{extra.join(", ")}"
    end

    # 5. Le rescue d'un VPS a son propre disque, et les noms sda/sdb peuvent
    # s'inverser d'un démarrage à l'autre.
    system_disks = Beryl::CLI::Scan.on_system_disks(conn, host.all_declared_disks)
    unless system_disks.empty?
      errors << I18n.t("scan.disks.system_refused", names: system_disks.join(", "), host: host.fqdn)
    end

    # 6. Mesure du rescue : affichée, jamais bloquante ici. Le bootstrap la
    # refait après avoir effacé les restes d'un essai précédent, et refuse
    # alors si la place manque.
    command = Beryl::Bootstrap::RescueResources.command(Beryl::Bootstrap::QemuInRescue::WORK_DIR)
    resources = Beryl::Bootstrap::RescueResources.parse(conn.exec(command, raise_on_error: false).stdout)

    Result.new(errors.empty?, detected, errors, warnings, resources)
  end

  # Validation de la config ZFS : ajoute l'erreur à `errors`.
  private def self.check_zfs(host : Beryl::Config::ResolvedHost, errors : Array(String)) : Nil
    host.validate_zfs!
  rescue ex : Beryl::Config::Zpool::UnknownRaidLevel | Beryl::Config::Zpool::InvalidDiskCount
    errors << ex.message.to_s
  rescue ex : Beryl::Config::ResolvedHost::NoZFSPool | Beryl::Config::ResolvedHost::NoBootPool | Beryl::Config::ResolvedHost::MultipleBootPools
    errors << ex.message.to_s
  rescue ex : Beryl::Config::ResolvedHost::DuplicatedDisk | Beryl::Config::ResolvedHost::MissingMountpoint
    errors << ex.message.to_s
  end

  # Affichage convivial d'un résultat sur STDERR.
  def self.report(host : Beryl::Config::ResolvedHost, result : Result) : Nil
    STDERR.puts "[beryl bootstrap] Vérification préalable pour #{host.fqdn}"
    if result.ok
      STDERR.puts "  ✓ config ZFS cohérente (#{host.zpools.size} pool(s), boot=#{host.boot_zpool.name})"
      STDERR.puts "  ✓ rescue SSH joignable"
      STDERR.puts "  ✓ #{result.detected_disks.size} disque(s) détecté(s) : #{result.detected_disks.join(", ")}"
      report_resources(result.resources)
      if result.warnings.empty?
        STDERR.puts "  ✓ aucun disque orphelin"
      else
        result.warnings.each { |w| STDERR.puts "  ⚠ #{w}" }
      end
    else
      result.errors.each { |e| STDERR.puts "  ✗ #{e}" }
      unless result.warnings.empty?
        result.warnings.each { |w| STDERR.puts "  ⚠ #{w}" }
      end
    end
  end

  private def self.report_resources(resources : Beryl::Bootstrap::RescueResources?) : Nil
    return unless resources
    mark = resources.placement.none? ? "⚠" : "✓"
    STDERR.puts "  ✓ #{resources.summary}"              # i18n: format
    STDERR.puts "  #{mark} #{resources.placement_text}" # i18n: format
  end
end
