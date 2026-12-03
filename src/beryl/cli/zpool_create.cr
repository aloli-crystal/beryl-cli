require "./scope"
require "option_parser"
require "./option_errors"
require "ssh"
require "./root_conn"
require "./account_utils"
require "../config"
require "../encryption"
require "./key_store"
require "../i18n"

# Sous-commande `beryl zpool-create <host>` : crée les pools data déclarés
# (`freebsd.zfs.<nom>`) qui n'existent pas encore sur un serveur DÉJÀ
# installé. `bootstrap` ne les crée qu'à l'installation ; ici, cas d'un
# disque ajouté après coup ou d'une VM FreeBSD invitée (recette
# `kvm-freebsd-guest`), installée par la primitive `freebsd-vm-disk` et jamais
# bootstrapée.
#
# Mêmes règles que bootstrap : une partition GPT alignée 1 Mio par disque,
# labellisée `<pool><i>` (pool sur /dev/gpt/…), ashift 12, chiffrement ZFS
# natif avec la clé 256 bits du poste (`~/.config/beryl/<société>/<domaine>/
# keys/<host>.key`, générée si absente, et rangée dans le coffre `[tang]` de la
# société, cf. `Beryl::ZfsKeys`). La clé voyage sur stdin, jamais en
# argument ni sur le disque du serveur. Pool chiffré exclu du cache : au
# démarrage, il attend `beryl unlock` ou clevis-zfs (mode tang, après
# `beryl tang-enroll`).
#
# Garde-fous : pool déjà présent (importé ou importable) → sauté ; disque
# absent ou NON VIERGE (table de partitions, système de fichiers, label
# ZFS) → refus, rien n'est effacé. DRY-RUN par défaut (sondes en lecture
# seule), `--apply` pour créer.
module Beryl::CLI::ZpoolCreate
  EXIT_OK          = 0
  EXIT_USAGE       = 1
  EXIT_SSH_FAILED  = 2
  EXIT_UNEXPECTED  = 3
  EXIT_NO_POOLS    = 5
  EXIT_DISK_REFUSE = 6

  # Plancher de bootstrap (`Bootstrap::MIN_ASHIFT`) : 4 K, valable pour un
  # disque virtuel qui annonce 512 octets comme pour un disque 4Kn.
  ASHIFT = 12

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    dry_run = true
    no_commit = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("zpool-create.usage")
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("--apply", I18n.t("zpool-create.option.apply")) { dry_run = false }
      p.on("--no-commit", I18n.t("zpool-create.option.no-commit")) { no_commit = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)

    # Un seul argument (Scope.args) : un argument de plus est refusé, jamais ignoré.
    return EXIT_USAGE unless Beryl::CLI::Scope.args("zpool-create", positional)
    raw = positional.first?
    unless raw
      STDERR.puts I18n.t("zpool-create.missing_host")
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(parsed[:host], account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name
    pools = host.data_zpools
    if pools.empty?
      STDERR.puts I18n.t("zpool-create.no_pools", host: host.fqdn)
      return EXIT_NO_POOLS
    end

    conn = Beryl::CLI::RootConn.new(host.connection)
    target = "#{conn.user}@#{conn.host}"
    key_path = Beryl::Encryption.key_path(config_root, host.account_name, host.domain_name, host.short_name)
    refused = 0

    pools.each do |pool|
      if present?(conn, pool.name)
        log I18n.t("zpool-create.already_present", pool: pool.name, target: target)
        next
      end
      mp = pool.mountpoint
      if mp.nil? || mp.empty?
        STDERR.puts I18n.t("zpool-create.no_mountpoint", pool: pool.name)
        refused += 1
        next
      end
      devices = pool.disks.map(&.lchop("/dev/"))
      if (reason = devices.compact_map { |d| refusal(conn, d) }.first?)
        STDERR.puts I18n.t("zpool-create.disk_refused", pool: pool.name, reason: reason)
        refused += 1
        next
      end
      begin
        Beryl::Config::Zpool.validate!(pool.raid, devices.size)
      rescue ex : ArgumentError
        STDERR.puts "beryl : #{pool.name} : #{ex.message}" # i18n: format
        refused += 1
        next
      end

      script = create_script(pool.name, pool.raid, devices, mp, pool.encrypted?)
      if dry_run
        if pool.encrypted?
          log I18n.t("zpool-create.dry_run.encrypted", pool: pool.name, target: target, devices: devices.join(", "), key_path: key_path)
        else
          log I18n.t("zpool-create.dry_run.clear", pool: pool.name, target: target, devices: devices.join(", "))
        end
        script.each_line { |l| log I18n.t("zpool-create.dry_run.script_line", line: l) }
        next
      end

      key_hex = nil
      if pool.encrypted?
        key_hex, created = Beryl::CLI::KeyStore.obtain_or_create(config_root, host)
        if created
          log I18n.t("zpool-create.key_created", pool: pool.name, path: key_path)
        else
          log I18n.t("zpool-create.key_reused", pool: pool.name)
        end
        # Rangée dans le coffre AVANT de chiffrer quoi que ce soit avec.
        Beryl::CLI::KeyStore.ensure_in_vault(host, key_hex, no_commit) { |m| log m }
      end
      result = conn.exec(script, stdin: key_hex, raise_on_error: false)
      unless result.success?
        STDERR.puts I18n.t("zpool-create.create_failed", pool: pool.name, exit_code: result.exit_code, stderr: result.stderr.strip)
        refused += 1
        next
      end
      if pool.encrypted?
        log I18n.t("zpool-create.created_encrypted", pool: pool.name, mountpoint: mp)
      else
        log I18n.t("zpool-create.created", pool: pool.name, mountpoint: mp)
      end
    end

    refused > 0 ? EXIT_DISK_REFUSE : EXIT_OK
  rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost | Beryl::Config::Root::UnknownDomain
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Encryption::Error
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_UNEXPECTED
  rescue ex : SSH::CommandFailed
    STDERR.puts I18n.t("zpool-create.ssh_failed", message: ex.message)
    EXIT_SSH_FAILED
  rescue ex
    STDERR.puts I18n.t("common.unexpected_error", class: ex.class, message: ex.message)
    EXIT_UNEXPECTED
  end

  # Script de création (un `sh -c` côté serveur). Pool chiffré : la clé hex
  # arrive sur stdin (`keylocation=prompt`) et `cachefile=none` le garde hors
  # de l'import automatique du démarrage. Pur.
  def self.create_script(name : String, raid : Int32, devices : Array(String), mountpoint : String, encrypted : Bool) : String
    lines = ["set -e"]
    labels = devices.map_with_index do |dev, i|
      label = "#{name}#{i}"
      lines << "gpart create -s gpt #{dev}"
      lines << "gpart add -t freebsd-zfs -a 1m -l #{label} #{dev}"
      "/dev/gpt/#{label}"
    end
    opts = "-o ashift=#{ASHIFT}"
    opts += " -o cachefile=none -O encryption=on -O keyformat=hex -O keylocation=prompt" if encrypted
    lines << "zpool create #{opts} -m #{mountpoint} #{name} #{vdev(raid, labels)}"
    lines.join("\n")
  end

  # Fragment vdev d'un `zpool create` (même convention que bootstrap). Pur.
  def self.vdev(raid : Int32, devices : Array(String)) : String
    case raid
    when  0 then devices.join(" ")
    when  1 then "mirror #{devices.join(" ")}"
    when  5 then "raidz #{devices.join(" ")}"
    when  6 then "raidz2 #{devices.join(" ")}"
    when  7 then "raidz3 #{devices.join(" ")}"
    when 10 then devices.each_slice(2).map { |pair| "mirror #{pair.join(" ")}" }.join(" ")
    else         raise ArgumentError.new(I18n.t("zpool-create.unsupported_raid", raid: raid))
    end
  end

  # Pool importé, ou importable (`zpool import` le liste) ?
  private def self.present?(conn : Beryl::CLI::RootConn, name : String) : Bool
    return true if conn.exec("zpool list -H -o name #{Process.quote(name)}", raise_on_error: false).success?
    listing = conn.exec("zpool import 2>/dev/null", raise_on_error: false).stdout
    listing.lines.any? { |l| l.strip == "pool: #{name}" }
  end

  # Raison de refuser un disque (absent, déjà partitionné, système de
  # fichiers ou label ZFS), nil s'il est vierge.
  private def self.refusal(conn : Beryl::CLI::RootConn, dev : String) : String?
    path = Process.quote("/dev/#{dev}")
    return I18n.t("zpool-create.refusal.missing", dev: dev) unless conn.exec("test -c #{path}", raise_on_error: false).success?
    return I18n.t("zpool-create.refusal.partitioned", dev: dev) if conn.exec("gpart show #{Process.quote(dev)}", raise_on_error: false).success?
    return I18n.t("zpool-create.refusal.filesystem", dev: dev) if conn.exec("fstyp #{path}", raise_on_error: false).success?
    return I18n.t("zpool-create.refusal.zfs_label", dev: dev) if conn.exec("zdb -l #{path}", raise_on_error: false).success?
    nil
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl zpool-create")} #{message}" # i18n: format
  end
end
