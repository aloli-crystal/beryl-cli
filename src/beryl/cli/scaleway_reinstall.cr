require "option_parser"
require "./account_utils"
require "./adapter_scope"
require "./option_errors"
require "./os_install"
require "./scope"
require "../adapters"
require "../config"
require "../i18n"
require "../server"

# Sous-commande `beryl scaleway-reinstall <host>` : réinstalle un serveur
# Scaleway Elastic Metal avec la liste à jour des clés SSH du projet, par
# l'adaptateur Scaleway (`os_images`, `os_install!`).
#
# **À quoi ça sert :** Scaleway injecte dans le rescue UNIQUEMENT les clés
# posées lors de l'installation du serveur (`install.ssh_key_ids`). Une clé
# ajoutée au projet ensuite n'est PAS propagée au rescue — ni par reboot, ni
# par un autre appel. Le seul moyen est de refaire une installation, qui
# efface le système.
#
# Source : https://www.scaleway.com/en/docs/bare-metal/elastic-metal/how-to/use-rescue-mode/
#
# **Quand l'utiliser :** en amont du flux beryl, sur un serveur dont le
# système n'est pas précieux (serveur neuf, de test, ou qui sera réinstallé
# sous FreeBSD par `beryl bootstrap`). D'où des garde-fous propres, autres
# que ceux d'`os-install` : pas besoin de fiche (`<société>/<UUID>`), ni
# d'`os: linux` ; un serveur `protected: true` est refusé ; il faut taper
# REINSTALL.
#
# L'image : `--os-prefix`, sinon Debian, sinon Ubuntu (la plus récente du
# préfixe). Le système installé sera de toute façon écrasé par FreeBSD.
module Beryl::CLI::ScalewayReinstall
  EXIT_OK             = 0
  EXIT_USAGE          = 1
  EXIT_ABORTED        = 2
  EXIT_API_ERROR      = 3
  EXIT_MISSING_CONFIG = 4

  # Préfixes essayés sans `--os-prefix` : Debian, base de tout le flux
  # beryl (rescues Linux), puis Ubuntu.
  DEFAULT_OS_PREFIXES = %w[debian ubuntu]

  UUID_RX = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/i

  # `fresh` : construction de l'adaptateur (specs : faux client).
  def self.run(config_root : String, args : Array(String), confirm_io : IO = STDIN,
               fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    os_prefix : String? = nil
    non_interactive = false
    dry_run = true
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("scaleway-reinstall.usage")
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("--os-prefix=PREFIX", I18n.t("scaleway-reinstall.option.os-prefix", default_os_prefix: DEFAULT_OS_PREFIXES.join(", "))) { |v| os_prefix = v }
      p.on("-N", "--non-interactive", I18n.t("scaleway-reinstall.option.non-interactive")) { non_interactive = true }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("scaleway-reinstall", config_root, all_args, positional) { |a| run(config_root, a, confirm_io, fresh) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts I18n.t("scaleway-reinstall.missing_host")
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    adapter = fresh.call(Beryl::Adapter::Scaleway.new)

    # `<société>/<UUID>` : serveur encore sans fiche, désigné par son UUID ;
    # sa zone et son IP sont lues chez Scaleway (identifiants de la société
    # chargés d'abord).
    ref_override : Beryl::Adapter::ServerRef? = nil
    if (acct = account_hint) && host_name.matches?(UUID_RX)
      root.env_file.apply_all_to_env(acct, overwrite: true)
      inv = adapter.as(Beryl::Adapter::Compute).inventory(Beryl::Adapter::ServerRef.new(adapter.name, host_name))
      ip = inv.ipv4 || raise Beryl::Adapter::InvalidRef.new(adapter.name, "server_id", host_name)
      log I18n.t("scaleway-reinstall.shortcut", id: host_name, ip: ip, zone: inv.datacenter || "?")
      ref_override = Beryl::Adapter::ServerRef.new(adapter.name, host_name, inv.datacenter)
      host_name = ip
    end

    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name
    host.apply_all_credentials_to_env!
    if ref_override.nil? && host.provider != adapter.name
      STDERR.puts I18n.t("scaleway-reinstall.not_scaleway", host: host.fqdn, provider: host.provider || "?")
      return EXIT_USAGE
    end
    if host.protected?
      STDERR.puts I18n.t("scaleway-reinstall.protected", host: host.fqdn)
      return EXIT_USAGE
    end
    server = Beryl::Server.new(host, adapter, ref_override)
    ref = server.ref

    images = server.os_images
    image = pick_image(images, os_prefix)
    unless image
      print_images(images, os_prefix, ref_override ? "#{host.account_name}/#{ref.value}" : Beryl::CLI::AccountUtils.host_ref(host))
      return EXIT_MISSING_CONFIG
    end

    key = Beryl::CLI::OsInstall.public_key(host.identity_file) || ""
    request = Beryl::Adapter::OsInstall.new(image: image, hostname: host.short_name, ssh_key: key)
    plan = server.os_install_plan(request)

    STDERR.puts
    STDERR.puts I18n.t("scaleway-reinstall.plan.title", ref: ref.to_s)
    STDERR.puts "  #{I18n.t("scaleway-reinstall.plan.image", image: image)}"
    STDERR.puts "  #{I18n.t("scaleway-reinstall.plan.hostname", hostname: host.short_name)}"
    plan.each { |l| STDERR.puts "  #{l}" } # i18n: format
    STDERR.puts
    STDERR.puts I18n.t("scaleway-reinstall.plan.warning")

    if dry_run
      log I18n.t("scaleway-reinstall.dry_run")
      return EXIT_OK
    end

    unless non_interactive
      STDERR.print "\n#{I18n.t("scaleway-reinstall.confirm")} "
      STDERR.flush
      line = confirm_io.gets
      unless line && line.strip == "REINSTALL"
        STDERR.puts I18n.t("scaleway-reinstall.aborted")
        return EXIT_ABORTED
      end
    end

    task = server.os_install!(request)
    log I18n.t("scaleway-reinstall.started", ref: ref.to_s, task: task.id)
    log I18n.t("scaleway-reinstall.next", target: ref_override ? "#{host.account_name}/#{ref.value}" : Beryl::CLI::AccountUtils.host_ref(host))
    EXIT_OK
  rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Adapter::Refused | Beryl::Adapter::AuthError | Beryl::Adapter::InvalidRef | Beryl::Adapter::MissingRef
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_MISSING_CONFIG
  rescue ex : Beryl::Adapter::Error
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_API_ERROR
  end

  # Image à installer : la plus récente (dernière dans l'ordre trié) qui
  # commence par `prefix`, sinon par le premier préfixe par défaut qui en
  # a une ; nil si aucune. Pur.
  def self.pick_image(images : Array(String), prefix : String?) : String?
    prefixes = prefix ? [prefix.downcase] : DEFAULT_OS_PREFIXES
    prefixes.each do |p|
      if found = images.sort.reverse.find(&.starts_with?(p))
        return found
      end
    end
    nil
  end

  # Aucune image ne convient : la liste de la zone, et une commande à
  # relancer avec un préfixe qui existe.
  private def self.print_images(images : Array(String), prefix : String?, target : String) : Nil
    STDERR.puts
    STDERR.puts I18n.t("scaleway-reinstall.no_image", prefix: prefix || DEFAULT_OS_PREFIXES.join(", "))
    if images.empty?
      STDERR.puts I18n.t("scaleway-reinstall.no_images")
      return
    end
    STDERR.puts I18n.t("scaleway-reinstall.images")
    images.sort.each { |i| STDERR.puts "    - #{i}" } # i18n: format
    suggested = DEFAULT_OS_PREFIXES.find { |p| images.any?(&.starts_with?(p)) } || images.min.split('_').first
    STDERR.puts I18n.t("scaleway-reinstall.retry", target: target, prefix: suggested)
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl scaleway-reinstall")} #{Beryl.format_step(message)}" # i18n: format
  end
end
