require "option_parser"
require "./scope"
require "./option_errors"
require "ssh"
require "./root_conn"
require "../config"
require "./account_utils"
require "../i18n"

# Sous-commande `beryl lock <host>` — symétrique INVERSE de `beryl unlock`.
# Verrouille les pools data chiffrés : `zpool export` démonte les datasets,
# décharge la clé (la rend indisponible) et retire le pool du système. Après
# `lock`, `beryl status` montre le pool ABSENT (chiffré, clé non chargée).
#
# ⚠️ ÉVOLUTION PRÉVUE (2ᵉ temps, Philippe 20 juin 2026) — COMMANDE PANIQUE :
# `beryl lock` doit verrouiller TOUTE l'architecture d'un coup, pas que les pools
# data : aussi les DATASETS zroot chiffrés (`zfs unmount` + `zfs unload-key` sur
# `zroot/zhome`,`zroot/zopt`,`zroot/zusrlocaletc`), après avoir arrêté les services
# qui les utilisent (`requires_dataset:`). Usage = bouton panique incident sécu.
# La version actuelle ne couvre QUE l'export des pools data — l'extension datasets
# zroot viendra avec le chantier chiffrement C+ (cf. zpool-encryption-architecture
# § Amendement 20 juin).
#
# Mode-agnostique : que le pool soit en `ssh_unlock` ou `tang`, le verrouillage
# est identique (export). AUCUNE clé n'est nécessaire côté opérateur (≠ unlock).
#
# Idempotent : un pool déjà exporté (non importé) → no-op.
#
# Commandes distantes csh-safe (root FreeBSD = csh par défaut) : pas de
# redirection Bourne `2>` — `SSH::Connection` capture stderr séparément.
module Beryl::CLI::Lock
  EXIT_OK            = 0
  EXIT_USAGE         = 1
  EXIT_SSH_FAILED    = 2
  EXIT_UNEXPECTED    = 3
  EXIT_NO_DATA_POOLS = 5
  EXIT_LOCK_FAILED   = 6

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    dry_run = true
    force = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("lock.usage")
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-f", "--force", I18n.t("lock.option.force")) { force = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("lock", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts I18n.t("lock.missing_host")
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name

    encrypted_pools = host.data_zpools.select(&.encrypted?)
    if encrypted_pools.empty?
      STDERR.puts I18n.t("lock.no_encrypted_pools", host: host.fqdn, pools: host.data_zpools.map(&.name).join(", "))
      return EXIT_NO_DATA_POOLS
    end

    target = Beryl.format_ssh_target(host)
    summary = encrypted_pools.map(&.name).join(", ")
    log I18n.t("lock.start", target: target, count: encrypted_pools.size, pools: summary)

    if dry_run
      log I18n.t("lock.dry_run.ssh", host: host.ssh_host, port: host.port)
      encrypted_pools.each do |pool|
        log I18n.t("lock.dry_run.export", flag: force ? "-f " : "", pool: pool.name)
      end
      return EXIT_OK
    end

    # Commandes ZFS en root (sudo -n si beryl n'est pas connecté en root).
    conn = Beryl::CLI::RootConn.new(host.connection)
    failures = 0
    encrypted_pools.each do |pool|
      lock_one(conn, pool, force)
    rescue ex
      log I18n.t("lock.pool_failed", pool: pool.name, class: ex.class, message: ex.message)
      failures += 1
    end

    if failures > 0
      STDERR.puts I18n.t("lock.failures", count: failures, total: encrypted_pools.size)
      return EXIT_LOCK_FAILED
    end

    log I18n.t("lock.done", target: target, count: encrypted_pools.size)
    EXIT_OK
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::AmbiguousHost
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::UnknownDomain
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : SSH::CommandFailed
    STDERR.puts I18n.t("lock.ssh_failed", message: ex.message)
    EXIT_SSH_FAILED
  rescue ex
    STDERR.puts I18n.t("common.unexpected_error", class: ex.class, message: ex.message)
    EXIT_UNEXPECTED
  end

  # Verrouille un pool : `zpool export` (démonte datasets + décharge la clé +
  # retire le pool). Idempotent : pool non importé → no-op.
  private def self.lock_one(conn : Beryl::CLI::RootConn, pool : Beryl::Config::Pool, force : Bool) : Nil
    pool_name = pool.name
    target = "#{conn.user}@#{conn.host}"

    listed = conn.exec("zpool list -H -o name #{Process.quote(pool_name)}", raise_on_error: false)
    imported = listed.success? && listed.stdout.strip == pool_name
    unless imported
      log "  #{I18n.t("lock.already_locked", pool: pool_name, target: target)}"
      return
    end

    flag = force ? "-f " : ""
    log "  #{I18n.t("lock.export", flag: flag, pool: pool_name, target: target)}"
    result = conn.exec("zpool export #{flag}#{Process.quote(pool_name)}", raise_on_error: false)
    unless result.success?
      stderr = result.stderr.strip.inspect
      if result.stderr.includes?("busy") || result.stderr.downcase.includes?("occup")
        raise I18n.t("lock.export_failed_busy", pool: pool_name, exit_code: result.exit_code, stderr: stderr)
      end
      raise I18n.t("lock.export_failed", pool: pool_name, exit_code: result.exit_code, stderr: stderr)
    end
    log "  #{I18n.t("lock.locked", pool: pool_name)}"
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl lock")} #{message}" # i18n: format
  end
end
