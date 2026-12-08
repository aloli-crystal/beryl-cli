require "./dns_check"
require "./host_keys"
require "./config_git"
require "../host_key"
require "option_parser"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "../i18n"

# Sous-commande `beryl os-install <host> [--list] [--os MODÈLE] [--apply]` :
# installe un système Linux du catalogue OVH sur un serveur dédié, par l'API
# (`POST /dedicated/server/{sn}/reinstall`). Pour l'hôte porteur Linux d'une
# VM FreeBSD (recette `kvm-freebsd-guest`) : FreeBSD lui-même s'installe par
# `beryl bootstrap`.
#
# * `--list` : modèles compatibles avec le serveur (lecture seule) ;
# * `--os MODÈLE` : requête qui serait envoyée (essai à blanc) ;
# * `--os MODÈLE --apply` : demande de taper OUI (le disque est EFFACÉ),
#   envoie la requête, puis suit l'installation jusqu'au bout.
#
# Garde-fou : la fiche doit déclarer `os: linux` ; un serveur FreeBSD n'est
# jamais effacé par cette commande, même nommé par erreur. Un serveur
# `protected: true` est refusé.
#
# La requête porte le nom d'hôte (FQDN de la fiche) et la clé publique
# `<identity_file>.pub` ; le partitionnement est celui du modèle.
#
# Droits de la clé API : `GET`/`POST /dedicated/server/*`, déjà accordés
# (pas de régénération).
module Beryl::CLI::OsInstall
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_CANCELLED = 2
  EXIT_FAILED    = 3
  EXIT_API_ERROR = 7

  # Suivi de l'installation : intervalle et durée maximale.
  POLL    = 20.seconds
  TIMEOUT = 90.minutes
  # États finaux d'une tâche OVH (`dedicated.TaskStatusEnum`).
  TASK_DONE   = "done"
  TASK_FAILED = %w[cancelled customerError error ovhError]
  # Disques (`linux.zfs`) : taille de /boot (Mio), swap par défaut (Gio,
  # comme `freebsd.swap_gb`), niveaux de RAID ZFS acceptés par OVH.
  BOOT_MIB        = 1024
  DEFAULT_SWAP_GB =    4
  ZFS_RAID_LEVELS = [0, 1, 5, 6, 7]

  def self.run(config_root : String, args : Array(String), confirm_io : IO = STDIN) : Int32
    list = false
    template : String? = nil
    dry_run = true
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("os-install.usage")
      p.on("--list", I18n.t("os-install.option.list")) { list = true }
      p.on("--os=MODÈLE", I18n.t("os-install.option.os")) { |v| template = v }
      p.on("--apply", I18n.t("os-install.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, _ = Beryl::CLI::Scope.args("os-install", positional) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("os-install.missing_scope")
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("os-install", root, scope, I18n.t("os-install.not_ovh")) { |h| h.provider == "ovh" && !h.ovh_service_name.nil? } || return EXIT_USAGE
    if hosts.size > 1
      STDERR.puts I18n.t("os-install.one_host", count: hosts.size, scope: scope)
      return EXIT_USAGE
    end
    host = hosts.first
    sn = host.ovh_service_name.not_nil!
    Beryl.log_host = host.short_name
    root.env_file.apply_all_to_env(host.account_name, overwrite: true)
    client = Beryl::CLI::Credentials.ovh_client

    templates = compatible(client, sn)
    if list
      puts I18n.t("os-install.list", count: templates.size, host: host.fqdn, sn: sn)
      templates.each { |t| puts "  #{t}" } # i18n: format
      return EXIT_OK
    end

    t = template
    unless t
      STDERR.puts I18n.t("os-install.missing_os", short: host.short_name)
      return EXIT_USAGE
    end
    if refusal = refusal(host.os, host.protected?, t, templates)
      STDERR.puts I18n.t("os-install.refused", host: host.fqdn, reason: refusal)
      return EXIT_USAGE
    end
    key = public_key(host.identity_file)
    unless key
      STDERR.puts I18n.t("os-install.missing_key", host: host.fqdn)
      return EXIT_USAGE
    end

    # Le nom du serveur doit déjà pointer sur lui (beryl sync, ssh ensuite).
    return EXIT_USAGE unless Beryl::CLI::DnsCheck.ok?(host, dry_run, "os-install")

    pools = host.linux_zpools
    storage = nil
    unless pools.empty?
      storage, problem = storage_from(pools, host.linux_int("swap_gb") || DEFAULT_SWAP_GB)
      if problem
        STDERR.puts I18n.t("os-install.refused", host: host.fqdn, reason: problem)
        return EXIT_USAGE
      end
    end

    body = request_body(t, host.fqdn, key, storage)
    puts I18n.t("os-install.plan.title", host: host.fqdn, sn: sn, template: t)
    puts I18n.t("os-install.plan.details", host: host.fqdn, ssh_key: key.split.last)
    if storage
      storage_lines(storage).each { |l| puts "  #{l}" } # i18n: format
    else
      puts I18n.t("os-install.plan.default_storage")
    end
    puts "  POST /dedicated/server/#{sn}/reinstall" # i18n: format
    if dry_run
      puts
      puts I18n.t("os-install.dry_run_hint", short: host.short_name, template: t)
      return EXIT_OK
    end

    puts
    puts "================================================================" # i18n: format
    puts I18n.t("os-install.confirm.warning", host: host.fqdn, sn: sn)
    puts "================================================================" # i18n: format
    print "#{I18n.t("os-install.confirm.prompt")} "
    STDOUT.flush
    answer = confirm_io.gets.try(&.strip) || ""
    unless answer == "OUI" || answer == "YES"
      STDERR.puts I18n.t("os-install.cancelled", answer: answer.inspect)
      return EXIT_CANCELLED
    end

    task = client.call("POST", "/dedicated/server/#{sn}/reinstall", body: body)
    task_id = task.try(&.["taskId"]?).try(&.as_i64?)
    unless task_id
      STDERR.puts I18n.t("os-install.no_task", response: task.to_json)
      return EXIT_API_ERROR
    end
    log I18n.t("os-install.started", host: host.fqdn, task: task_id, seconds: POLL.total_seconds.to_i)
    follow(client, sn, task_id, host, config_root)
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : OvhApi::Error
    STDERR.puts I18n.t("os-install.api_error", message: ex.message)
    EXIT_API_ERROR
  end

  # Modèles OVH compatibles avec le serveur, triés.
  def self.compatible(client : OvhApi::Client, sn : String) : Array(String)
    templates(client.call("GET", "/dedicated/server/#{sn}/install/compatibleTemplates"))
  end

  # Réponse de `install/compatibleTemplates` → modèles du catalogue OVH
  # (clé `ovh`), triés. Pur.
  def self.templates(json : JSON::Any?) : Array(String)
    json.try(&.["ovh"]?).try(&.as_a?).try(&.compact_map(&.as_s?)).try(&.sort) || [] of String
  end

  # Motif de refus de l'installation, nil si elle est permise. Pur.
  def self.refusal(os : String, locked : Bool, template : String, templates : Array(String)) : String?
    return I18n.t("os-install.refusal.not_linux", os: os) unless os == "linux"
    return I18n.t("os-install.refusal.protected") if locked
    return I18n.t("os-install.refusal.template", template: template) unless templates.includes?(template)
    nil
  end

  # Corps de `POST …/reinstall` : modèle, nom d'hôte et clé SSH, plus les
  # disques (`linux.storage` de la fiche) s'ils sont décrits ; sinon le
  # partitionnement par défaut du modèle. Pur.
  def self.request_body(template : String, hostname : String, key : String, storage : JSON::Any? = nil) : Hash(String, JSON::Any)
    body = {
      "customizations" => JSON::Any.new({
        "hostname" => JSON::Any.new(hostname),
        "sshKey"   => JSON::Any.new(key),
      }),
      "operatingSystem" => JSON::Any.new(template),
    }
    body["storage"] = storage if storage
    body
  end

  # Disques de la fiche (`linux.zfs`, syntaxe de `freebsd.zfs`) → champ
  # `storage` de l'API OVH, ou motif de refus. Un seul pool, celui de
  # démarrage (`boot: true`), monté sur `mountpoint` (défaut `/`) ;
  # `/boot` en ext4 sur RAID logiciel (`boot_raid`) et `swap_gb` de swap
  # sur chaque disque, devant lui. Niveaux de RAID d'OVH pour ZFS : 0
  # (bandes), 1 (miroir), 5/6/7 (raidz1/2/3) ; pas de 10. OVH choisit les
  # disques du groupe : les noms de la fiche n'en donnent que le nombre. Pur.
  def self.storage_from(pools : Array(Beryl::Config::Pool), swap_gb : Int32) : {JSON::Any?, String?}
    return {nil, I18n.t("os-install.refusal.pools", count: pools.size)} unless pools.size == 1
    pool = pools.first
    return {nil, I18n.t("os-install.refusal.boot", pool: pool.name)} unless pool.boot
    return {nil, I18n.t("os-install.refusal.no_disks", pool: pool.name)} if pool.disks.empty?
    unless ZFS_RAID_LEVELS.includes?(pool.raid)
      return {nil, I18n.t("os-install.refusal.raid", pool: pool.name, raid: pool.raid)}
    end
    n = pool.disks.size
    json = JSON.build do |j|
      j.array do
        j.object do
          j.field "partitioning" do
            j.object do
              j.field "disks", n
              j.field "layout" do
                j.array do
                  j.object do
                    j.field "fileSystem", "ext4"
                    j.field "mountPoint", "/boot"
                    j.field "raidLevel", boot_raid(pool.raid, n)
                    j.field "size", BOOT_MIB
                  end
                  if swap_gb > 0
                    j.object do
                      j.field "fileSystem", "swap"
                      j.field "mountPoint", "swap"
                      j.field "size", swap_gb * 1024
                    end
                  end
                  j.object do
                    j.field "extras" { j.object { j.field "zp" { j.object { j.field "name", pool.name } } } }
                    j.field "fileSystem", "zfs"
                    j.field "mountPoint", pool.mountpoint || "/"
                    j.field "raidLevel", pool.raid
                    j.field "size", 0
                  end
                end
              end
            end
          end
        end
      end
    end
    {JSON.parse(json), nil}
  end

  # RAID logiciel de `/boot` (ext4) : celui de la fiche, sauf raidz3 (7),
  # que l'ext4 ne connaît pas (raidz2 → 6 au plus) ; aucun sur un seul
  # disque. Pur.
  def self.boot_raid(raid : Int32, disks : Int32) : Int32
    return 0 if disks < 2
    raid == 7 ? 6 : raid
  end

  # Résumé lisible des disques demandés : une ligne par partition (point de
  # montage, système de fichiers, taille, RAID). Pur.
  def self.storage_lines(storage : JSON::Any) : Array(String)
    (storage.as_a? || [] of JSON::Any).flat_map do |group|
      parts = group["partitioning"]?.try(&.["layout"]?).try(&.as_a?) || [] of JSON::Any
      disks = group["partitioning"]?.try(&.["disks"]?).try(&.as_i?)
      parts.map do |p|
        size = p["size"]?.try(&.as_i?) || 0
        fs = p["fileSystem"]?.try(&.as_s?) || "?"
        # Swap jamais en RAID chez OVH : une partition sur chaque disque.
        next I18n.t("os-install.plan.swap", size: "#{size} Mio") if fs == "swap"
        if zp = p["extras"]?.try(&.["zp"]?).try(&.["name"]?).try(&.as_s?)
          fs = "#{fs} #{zp}"
        end
        I18n.t("os-install.plan.partition",
          mount: p["mountPoint"]?.try(&.as_s?) || "?",
          fs: fs,
          size: size == 0 ? I18n.t("os-install.plan.rest") : "#{size} Mio",
          raid: p["raidLevel"]?.try { |r| r.as_i?.try(&.to_s) || r.as_s? } || "1",
          disks: disks.try(&.to_s) || I18n.t("os-install.plan.all_disks"))
      end
    end
  end

  # Clé publique associée à la clé privée de la fiche, nil si absente.
  def self.public_key(identity_file : String?) : String?
    return unless f = identity_file
    path = public_key_paths(f).find { |p| File.exists?(p) }
    path.try { |p| File.read(p).strip.presence }
  end

  # Chemins possibles de la clé publique : `<clé>.pub` (ssh-keygen), puis
  # `.key` remplacé par `.pub` (convention du KeyStore de beryl :
  # `nom.key` + `nom.pub`). Pur.
  def self.public_key_paths(identity_file : String) : Array(String)
    paths = ["#{identity_file}.pub"]
    paths << identity_file.rchop(".key") + ".pub" if identity_file.ends_with?(".key")
    paths
  end

  # Étapes de `install/status` (`progress`) → {libellé, état}. Pur.
  def self.steps(json : JSON::Any?) : Array({String, String})
    (json.try(&.["progress"]?).try(&.as_a?) || [] of JSON::Any).map do |s|
      {s["comment"]?.try(&.as_s?) || "?", s["status"]?.try(&.as_s?) || "?"}
    end
  end

  # Ancienne clé du serveur retirée du `known_hosts` de la société (commité) :
  # sans cela, le premier `ssh` serait refusé (clé changée). La nouvelle s'y
  # inscrit par `beryl host-keys <serveur> --apply`. Un échec n'invalide pas
  # l'installation.
  private def self.drop_company_host_key(host) : Nil
    path = Beryl::HostKey.path(host.account.path)
    return unless File.exists?(path)
    content = Beryl::HostKey.without_entry(File.read(path), host.fqdn)
    return unless content
    File.write(path, content)
    log I18n.t("os-install.host_key_dropped", host: host.fqdn, path: path)
    Beryl::CLI::ConfigGit.commit([path], I18n.t("os-install.host_key_commit", host: host.fqdn), false)
  rescue ex
    STDERR.puts I18n.t("os-install.host_key_drop_failed", host: host.fqdn, path: path, error: ex.message)
  end

  # Suit la tâche jusqu'à son état final ; affiche chaque étape qui change.
  private def self.follow(client : OvhApi::Client, sn : String, task_id : Int64, host, config_root : String) : Int32
    seen = {} of String => String
    deadline = Time.instant + TIMEOUT
    loop do
      sleep POLL
      begin
        steps(client.call("GET", "/dedicated/server/#{sn}/install/status")).each do |label, status|
          next if seen[label]? == status
          seen[label] = status
          log I18n.t("os-install.step", host: host.fqdn, label: label, status: status)
        end
      rescue OvhApi::Error
        # Pas d'installation en cours (avant son début, après sa fin) : la
        # tâche dit le reste.
      end
      task = client.call("GET", "/dedicated/server/#{sn}/task/#{task_id}")
      status = task.try(&.["status"]?).try(&.as_s?) || "?"
      if status == TASK_DONE
        # Nouveau système, nouvelles clés d'hôte (créées par l'installeur
        # d'OVH, inconnues d'avance) : les anciennes sont oubliées partout.
        Beryl::CLI::HostKeys.forget(host, "os-install")
        drop_company_host_key(host)
        log I18n.t("os-install.done", host: host.fqdn, short: host.short_name)
        return EXIT_OK
      end
      if TASK_FAILED.includes?(status)
        comment = task.try(&.["comment"]?).try(&.as_s?)
        STDERR.puts I18n.t("os-install.failed", host: host.fqdn, task: task_id, status: comment ? "#{status} : #{comment}" : status)
        return EXIT_FAILED
      end
      if Time.instant > deadline
        STDERR.puts I18n.t("os-install.timeout", host: host.fqdn, minutes: TIMEOUT.total_minutes.to_i, task: task_id, status: status)
        return EXIT_FAILED
      end
    end
  end

  private def self.log(msg : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl os-install")} #{msg}" # i18n: format
  end
end
