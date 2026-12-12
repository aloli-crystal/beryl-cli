require "option_parser"
require "./scope"
require "./option_errors"
require "../config"
require "ssh"
require "./account_utils"
require "./credentials"
require "./rescue"
require "./host_keys"
require "./adapter_exit"
require "./server_task"
require "../i18n"

# Sous-commande `beryl boot-hd <host>` : redémarre le serveur sur son
# disque (inverse de rescue), chez n'importe quel hébergeur
# (`Beryl::Server#boot_disk!`), et attend le retour SSH de l'OS installé.
module Beryl::CLI::BootHd
  EXIT_OK             = 0
  EXIT_USAGE          = 1
  EXIT_SSH_FAILED     = 2
  EXIT_UNEXPECTED     = 3
  EXIT_BAD_CREDS      = 4
  EXIT_BAD_PROVIDER   = 5
  EXIT_MISSING_CONFIG = 6
  EXIT_API_ERROR      = 7
  EXIT_TASK_FAILED    = 9

  DEFAULT_SSH_WAIT_TIMEOUT = 10.minutes

  # Serveur d'une fiche, `--provider` éventuel ; remplaçable (specs).
  alias ServerFactory = Proc(Beryl::Config::ResolvedHost, String?, Beryl::Server)

  DEFAULT_SERVER_FACTORY = ->(host : Beryl::Config::ResolvedHost, provider : String?) { Beryl::Server.for(host, provider: provider) }

  def self.run(
    config_root : String,
    args : Array(String),
    server_factory : ServerFactory = DEFAULT_SERVER_FACTORY,
    sleeper : Beryl::CLI::ServerTask::Sleeper = Beryl::CLI::ServerTask::DEFAULT_SLEEPER,
    wait_for_ssh : Proc(String, Int32, String, Time::Span, Time::Span, Bool) = ->Beryl::CLI::Rescue.default_wait_for_ssh(String, Int32, String, Time::Span, Time::Span),
  ) : Int32
    wait = true
    monitoring = true
    user = "admin"
    timeout = DEFAULT_SSH_WAIT_TIMEOUT
    account_hint : String? = nil
    domain_hint : String? = nil
    provider_override : String? = nil
    dry_run = true
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl boot-hd <host> [options]"
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-P NAME", "--provider=NAME", I18n.t("boot-hd.option.provider")) { |v| provider_override = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-W", "--no-wait", I18n.t("boot-hd.option.no-wait")) { wait = false }
      p.on("--no-monitoring", I18n.t("boot-hd.option.no-monitoring")) { monitoring = false }
      p.on("-u USER", "--user=USER", I18n.t("boot-hd.option.user")) { |v| user = v }
      p.on("-t MIN", "--timeout=MIN", I18n.t("boot-hd.option.timeout", default_ssh_wait_timeout: DEFAULT_SSH_WAIT_TIMEOUT.total_minutes.to_i)) { |v| timeout = v.to_i.minutes }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("boot-hd", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl boot-hd <host>"
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name
    host.apply_all_credentials_to_env!

    server = server_factory.call(host, provider_override)
    ref = server.ref
    provider = server.adapter.display_name
    monitored = server.supports?(:provider_monitoring!)

    if dry_run
      log "DRY-RUN : #{provider} → démarrage sur le disque (#{ref.value})"
      log "DRY-RUN : puis wait_for_ssh(#{host.ssh_host}:#{host.port} as #{user}, timeout #{timeout.total_minutes.to_i}m)" if wait
      log "Pour exécuter : #{Beryl.rerun_hint("boot-hd", all_args, replace_host: {raw.not_nil!, Beryl::CLI::AccountUtils.host_ref(host)})}"
      return EXIT_OK
    end

    logger = ->(message : String) { log(message); nil }
    log "1 #{provider} : démarrage sur le disque pour #{ref.value}"
    # Commande relancée pendant un redémarrage encore en cours (peut-être
    # celui d'un rescue, netboot lu avant notre changement) : on l'attend,
    # puis on redemande le démarrage sur disque.
    task = Beryl::CLI::ServerTask.unless_busy(server, logger, sleeper) { server.boot_disk! }
    # Le système installé reprend ses propres clés d'hôte (celles du rescue
    # partent).
    Beryl::CLI::HostKeys.forget(host, "boot-hd")

    if wait
      # Attente de la tâche avant de tester SSH : sinon on capture l'ancien
      # contexte (rescue Linux) au lieu de l'OS installé.
      Beryl::CLI::ServerTask.wait(server, task, logger, sleeper: sleeper)
      target = Beryl.format_ssh_target(host)
      ssh_ok = Beryl.log_step(
        "beryl boot-hd",
        "2 attente SSH sur #{target} (port #{host.port}, user #{user}, timeout #{timeout.total_minutes.to_i} min)",
      ) { wait_for_ssh.call(host.ssh_host, host.port, user, timeout, 15.seconds) }
      if ssh_ok
        resume_monitoring(server, monitoring) if monitored
        EXIT_OK
      else
        STDERR.puts "beryl : timeout SSH sur #{target}"
        EXIT_SSH_FAILED
      end
    else
      log "1 commande boot-hd envoyée ; attente SSH désactivée (--no-wait)"
      log "3 monitoring #{provider} laissé tel quel (remis en service seulement après un démarrage vérifié : relancez sans --no-wait)" if monitored
      EXIT_OK
    end
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::AmbiguousHost
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::UnknownDomain
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts "beryl : #{ex.message}"
    EXIT_BAD_CREDS
  rescue ex : Beryl::Adapter::Error
    Beryl::CLI::AdapterExit.report(ex)
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  # Remet en service la sonde de l'hébergeur (coupée par `beryl rescue`),
  # une fois le système installé joignable — sauf `--no-monitoring`. Un
  # échec est signalé sans faire échouer boot-hd.
  private def self.resume_monitoring(server : Beryl::Server, monitoring : Bool) : Nil
    provider = server.adapter.display_name
    return log("3 #{provider} : monitoring laissé coupé (--no-monitoring)") unless monitoring
    server.provider_monitoring!(true)
    log "3 #{provider} : monitoring remis en service"
  rescue ex : Beryl::Adapter::ApiError
    log "3 #{provider} : ⚠ monitoring non rétabli (#{ex.message}) — à réactiver dans l'espace client"
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl boot-hd")} #{Beryl.format_step(message)}"
  end
end
