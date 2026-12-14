require "option_parser"
require "./adapter_scope"
require "./config_git"
require "./dns_check"
require "./host_keys"
require "./option_errors"
require "./scope"
require "../adapters"
require "../config"
require "../host_key"
require "../i18n"
require "../server"

# Sous-commande `beryl os-install <host> [--list] [--os MODÈLE] [--apply]` :
# installe un système Linux du catalogue de l'hébergeur sur un serveur, par
# l'adaptateur de son hébergeur (`os_images`, `os_install!`). Pour l'hôte
# porteur Linux d'une VM FreeBSD (recette `kvm-freebsd-guest`) : FreeBSD
# lui-même s'installe par `beryl bootstrap`.
#
# * `--list` : modèles compatibles avec le serveur (lecture seule) ;
# * `--os MODÈLE` : plan de l'installation (essai à blanc) ;
# * `--os MODÈLE --apply` : demande de taper OUI (le disque est EFFACÉ),
#   lance l'installation, puis la suit jusqu'au bout.
#
# Garde-fou : la fiche doit déclarer `os: linux` ; un serveur FreeBSD n'est
# jamais effacé par cette commande, même nommé par erreur. Un serveur
# `protected: true` est refusé.
#
# La demande porte le nom d'hôte (FQDN de la fiche), la clé publique
# `<identity_file>.pub` et les disques de la fiche (`linux.zfs`,
# `linux.swap_gb`) ; l'adaptateur refuse ceux que l'hébergeur ne sait pas
# faire.
module Beryl::CLI::OsInstall
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_CANCELLED = 2
  EXIT_FAILED    = 3
  EXIT_API_ERROR = 7

  # Suivi de l'installation : intervalle et durée maximale.
  POLL    = 20.seconds
  TIMEOUT = 90.minutes
  # Swap par défaut (Gio, comme `freebsd.swap_gb`).
  DEFAULT_SWAP_GB = 4

  # `fresh` : construction de l'adaptateur (specs : faux client) ; `poll` :
  # intervalle du suivi.
  def self.run(config_root : String, args : Array(String), confirm_io : IO = STDIN,
               fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
               poll : Time::Span = POLL) : Int32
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
    hosts = Beryl::CLI::Scope.hosts("os-install", root, scope, I18n.t("os-install.not_capable")) { |h| Beryl::CLI::AdapterScope.capable?(h, "os_install!") } || return EXIT_USAGE
    if hosts.size > 1
      STDERR.puts I18n.t("os-install.one_host", count: hosts.size, scope: scope)
      return EXIT_USAGE
    end
    host = hosts.first
    Beryl.log_host = host.short_name
    root.env_file.apply_all_to_env(host.account_name, overwrite: true)
    server = Beryl::Server.new(host, fresh.call(Beryl::Server.for(host).adapter))
    ref = server.ref.value

    templates = server.os_images
    if list
      puts I18n.t("os-install.list", count: templates.size, host: host.fqdn, ref: ref)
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

    request = Beryl::Adapter::OsInstall.new(
      image: t, hostname: host.fqdn, ssh_key: key,
      pools: host.linux_zpools, swap_gb: host.linux_int("swap_gb") || DEFAULT_SWAP_GB,
    )
    begin
      plan = server.os_install_plan(request)
    rescue ex : Beryl::Adapter::Refused
      STDERR.puts I18n.t("os-install.refused", host: host.fqdn, reason: ex.message)
      return EXIT_USAGE
    end
    puts I18n.t("os-install.plan.title", host: host.fqdn, ref: ref, template: t)
    puts I18n.t("os-install.plan.details", host: host.fqdn, ssh_key: key.split.last)
    plan.each { |l| puts "  #{l}" } # i18n: format
    if dry_run
      puts
      puts I18n.t("os-install.dry_run_hint", short: host.short_name, template: t)
      return EXIT_OK
    end

    puts
    puts "================================================================" # i18n: format
    puts I18n.t("os-install.confirm.warning", host: host.fqdn, ref: ref)
    puts "================================================================" # i18n: format
    print "#{I18n.t("os-install.confirm.prompt")} "
    STDOUT.flush
    answer = confirm_io.gets.try(&.strip) || ""
    unless answer == "OUI" || answer == "YES"
      STDERR.puts I18n.t("os-install.cancelled", answer: answer.inspect)
      return EXIT_CANCELLED
    end

    task = server.os_install!(request)
    log I18n.t("os-install.started", host: host.fqdn, task: task.id, seconds: poll.total_seconds.to_i)
    follow(server, task, host, poll)
  rescue ex : Beryl::Adapter::Error
    STDERR.puts I18n.t("os-install.api_error", message: ex.message)
    EXIT_API_ERROR
  end

  # Motif de refus de l'installation, nil si elle est permise. Pur.
  def self.refusal(os : String, locked : Bool, template : String, templates : Array(String)) : String?
    return I18n.t("os-install.refusal.not_linux", os: os) unless os == "linux"
    return I18n.t("os-install.refusal.protected") if locked
    return I18n.t("os-install.refusal.template", template: template) unless templates.includes?(template)
    nil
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
  private def self.follow(server : Beryl::Server, task : Beryl::Adapter::Task, host, poll : Time::Span) : Int32
    seen = {} of String => String
    deadline = Time.instant + TIMEOUT
    loop do
      sleep poll
      server.os_install_progress.each do |label, status|
        next if seen[label]? == status
        seen[label] = status
        log I18n.t("os-install.step", host: host.fqdn, label: label, status: status)
      end
      state = task.state
      if state.done?
        # Nouveau système, nouvelles clés d'hôte (créées par l'installeur
        # de l'hébergeur, inconnues d'avance) : les anciennes sont oubliées
        # partout.
        Beryl::CLI::HostKeys.forget(host, "os-install")
        drop_company_host_key(host)
        log I18n.t("os-install.done", host: host.fqdn, short: host.short_name)
        return EXIT_OK
      end
      if state.failed?
        if comment = task.comment
          STDERR.puts I18n.t("os-install.failed_comment", host: host.fqdn, task: task.id, comment: comment)
        else
          STDERR.puts I18n.t("os-install.failed", host: host.fqdn, task: task.id)
        end
        return EXIT_FAILED
      end
      if Time.instant > deadline
        STDERR.puts I18n.t("os-install.timeout", host: host.fqdn, minutes: TIMEOUT.total_minutes.to_i, task: task.id)
        return EXIT_FAILED
      end
    end
  end

  private def self.log(msg : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl os-install")} #{msg}" # i18n: format
  end
end
