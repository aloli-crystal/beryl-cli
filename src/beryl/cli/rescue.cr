require "option_parser"
require "./scope"
require "./option_errors"
require "socket"
require "../config"
require "../server"
require "ssh"
require "./account_utils"
require "./adapter_exit"
require "./credentials"
require "./provider_shortcut"
require "./host_keys"
require "./rescue_key"
require "./server_task"
require "../i18n"

# Sous-commande `beryl rescue <host> [options]` : démarre le serveur en
# rescue chez son hébergeur (`Beryl::Server#rescue!`), attend le rescue,
# puis rend root joignable par la clé locale (`Beryl::CLI::RescueKey`),
# pour que wipe, scan et bootstrap s'y connectent tous de la même façon.
#
# Étapes, chez tout hébergeur :
#   1. vérifications (clé locale, clé acceptée par le rescue), monitoring
#      de l'hébergeur coupé, demande du rescue ;
#   2. attente de la tâche, de la chute de sshd si la tâche ne prouve pas
#      le redémarrage, puis du port SSH ;
#   3. moyen d'entrer donné par l'hébergeur (`rescue_access`) : root par
#      clé (rien à faire), root par mot de passe (pose de la clé), autre
#      utilisateur (promotion de root par sudo).
module Beryl::CLI::Rescue
  EXIT_OK             = 0
  EXIT_USAGE          = 1
  EXIT_SSH_FAILED     = 2
  EXIT_UNEXPECTED     = 3
  EXIT_BAD_CREDS      = 4
  EXIT_BAD_PROVIDER   = 5
  EXIT_MISSING_CONFIG = 6
  EXIT_API_ERROR      = 7
  EXIT_DNS            = 8
  EXIT_TASK_FAILED    = 9

  DEFAULT_SSH_WAIT_TIMEOUT = 10.minutes
  SSH_POLL_INTERVAL        = 15.seconds
  # Délai laissé à sshd pour tomber quand la tâche ne prouve pas le
  # redémarrage ; au-delà, on continue (redémarrage douteux, signalé).
  SSH_DROP_TIMEOUT = 2.minutes
  # Attente entre deux demandes du moyen d'entrer (courriel d'OVH).
  ACCESS_POLL_INTERVAL = 15.seconds

  # Serveur d'une fiche, `--provider` éventuel ; remplaçable (specs).
  alias ServerFactory = Proc(Beryl::Config::ResolvedHost, String?, Beryl::Server)
  # (hôte, port, délai) → vrai si sshd a cessé de répondre.
  alias SshDrop = Proc(String, Int32, Time::Span, Bool)
  alias RootCheck = Proc(Beryl::Config::ResolvedHost, Bool)
  alias OvhClientFactory = -> OvhApi::Client
  alias ScalewayClientFactory = -> ScalewayApi::Client
  alias DediboxClientFactory = -> DediboxApi::Client

  DEFAULT_SERVER_FACTORY = ->(host : Beryl::Config::ResolvedHost, provider : String?) { Beryl::Server.for(host, provider: provider) }

  # Configuration locale insuffisante (clé locale absente…), découverte
  # avant tout redémarrage.
  class MissingConfig < Exception
  end

  # Rescue démarré, mais root n'y entre pas par clé.
  class AccessFailed < Exception
  end

  def self.run(
    config_root : String,
    args : Array(String),
    server_factory : ServerFactory = DEFAULT_SERVER_FACTORY,
    sleeper : Beryl::CLI::ServerTask::Sleeper = Beryl::CLI::ServerTask::DEFAULT_SLEEPER,
    wait_for_ssh : Proc(String, Int32, String, Time::Span, Time::Span, Bool) = ->default_wait_for_ssh(String, Int32, String, Time::Span, Time::Span),
    dns_resolver : Proc(String, Bool) = ->default_dns_resolve(String),
    ssh_drop : SshDrop = ->default_ssh_drop(String, Int32, Time::Span),
    root_check : RootCheck = ->root_by_key?(Beryl::Config::ResolvedHost),
    key_pusher : Beryl::CLI::RescueKey::Pusher = Beryl::CLI::RescueKey::DEFAULT_PUSHER,
    promoter : Beryl::CLI::RescueKey::Promoter = Beryl::CLI::RescueKey::DEFAULT_PROMOTER,
    # Raccourci `<société>/<ID> --provider=<nom>` seulement (ProviderShortcut).
    ovh_client_factory : OvhClientFactory = -> { Beryl::CLI::Credentials.ovh_client },
    scaleway_client_factory : ScalewayClientFactory = -> { Beryl::CLI::Credentials.scaleway_client },
    dedibox_client_factory : DediboxClientFactory = -> { Beryl::CLI::Credentials.dedibox_client },
  ) : Int32
    wait = true
    timeout = DEFAULT_SSH_WAIT_TIMEOUT
    account_hint : String? = nil
    domain_hint : String? = nil
    provider_override : String? = nil
    server_id_flag : String? = nil
    dry_run = true
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl rescue <host> [options]"
      p.on("-a NAME", "--account=NAME", I18n.t("rescue.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("rescue.option.domain")) { |v| domain_hint = v }
      p.on("-P NAME", "--provider=NAME", I18n.t("common.option.provider")) { |v| provider_override = v }
      p.on("-I ID", "--server-id=ID", I18n.t("rescue.option.server-id")) { |v| server_id_flag = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-W", "--no-wait", I18n.t("rescue.option.no-wait")) { wait = false }
      p.on("-t MIN", "--timeout=MIN", I18n.t("rescue.option.timeout", default_ssh_wait_timeout: DEFAULT_SSH_WAIT_TIMEOUT.total_minutes.to_i)) { |v| timeout = v.to_i.minutes }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("rescue", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl rescue <host>"
      return EXIT_USAGE
    end

    # Forme path-like `<société>/<host>` ou `<société>/<domaine>/<host>` ;
    # `-a` / `-d` priment sur le chemin.
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)

    # Raccourci `beryl rescue <société>/<ID> --provider=<nom>` : un ID pur
    # (entier Dedibox, UUID Scaleway) est remplacé par l'IP publique lue
    # dans l'API, et devient la référence du serveur (avec sa zone).
    # Identifiants chargés d'abord : on n'a pas encore de fiche.
    zone_override : String? = nil
    if (po = provider_override) && (acct = account_hint)
      root.env_file.apply_all_to_env(acct, overwrite: true)
      resolved = Beryl::CLI::ProviderShortcut.resolve(
        host_name, po,
        ovh_factory: ovh_client_factory,
        scaleway_factory: scaleway_client_factory,
        dedibox_factory: dedibox_client_factory,
      )
      if resolved
        log I18n.t("rescue.shortcut", provider: po, id: host_name, ip: resolved[:ip], zone: resolved[:zone] ? " (zone #{resolved[:zone]})" : "")
        host_name = resolved[:ip]
        server_id_flag ||= resolved[:server_id]
        zone_override = resolved[:zone]
      end
    end

    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name
    host.apply_all_credentials_to_env!

    server = server_factory.call(host, provider_override)
    server = server.with_ref(server_id_flag.not_nil!, zone_override) if server_id_flag
    provider = server.adapter.display_name
    ref = server.ref

    unless dns_resolver.call(host.rescue_ssh_host)
      STDERR.puts I18n.t("common.error", message: I18n.t("rescue.dns", target: Beryl.format_ssh_target(host)))
      return EXIT_DNS
    end

    # Vérifié AVANT tout redémarrage, essai à blanc compris : clé du rescue
    # déclarée dans la fiche, clé locale présente (wipe, scan et bootstrap
    # s'en servent ensuite).
    server.rescue_key || raise Beryl::Adapter::MissingRef.new(server.adapter.provider_name, "ssh_key_name", host.fqdn)
    identity = host.identity_file
    unless identity && File.exists?(identity)
      raise MissingConfig.new(I18n.t("rescue.missing_identity", host: host.fqdn, path: identity || "?"))
    end
    pub = Beryl::CLI::RescueKey.public_key_path(identity)
    monitored = server.supports?(:provider_monitoring!)
    checks_key = server.supports?(:check_rescue_key!)
    rerun = Beryl.rerun_hint("rescue", all_args, replace_host: {raw, Beryl::CLI::AccountUtils.host_ref(host)})

    if dry_run
      log I18n.t("rescue.dry_run.monitoring", provider: provider) if monitored
      log I18n.t("rescue.dry_run.check_key", provider: provider, path: pub || "?") if checks_key
      log I18n.t("rescue.dry_run.rescue", provider: provider, ref: ref.value)
      if wait
        log I18n.t("rescue.dry_run.wait", target: host.rescue_ssh_host, port: host.port, minutes: timeout.total_minutes.to_i)
        log I18n.t("rescue.dry_run.access")
      end
      log "Pour exécuter : #{rerun}"
      return EXIT_OK
    end

    # Idempotence : root entre déjà par clé sur un Linux (le système
    # installé est FreeBSD) → le rescue est en place, aucun redémarrage.
    if root_check.call(host)
      log I18n.t("rescue.already", provider: provider, target: host.rescue_ssh_host)
      # Rescue lancé avant que beryl ne coupe le monitoring : coupé ici aussi.
      suspend_monitoring(server) if monitored
      return EXIT_OK
    end

    if checks_key
      path = pub || raise MissingConfig.new(I18n.t("rescue.missing_public_key", path: Beryl::CLI::RescueKey.public_key_candidates(identity).join(", ")))
      server.check_rescue_key!(File.read(path))
      log I18n.t("rescue.key_checked", provider: provider)
    end
    suspend_monitoring(server) if monitored

    logger = ->(message : String) { log(message); nil }
    log I18n.t("rescue.start", provider: provider, ref: ref.value)
    # Commande relancée pendant un redémarrage encore en cours : on
    # l'attend, puis on redemande le rescue.
    task = Beryl::CLI::ServerTask.unless_busy(server, logger, sleeper) { server.rescue! }
    # Le rescue a ses propres clés d'hôte (celles du système installé partent).
    Beryl::CLI::HostKeys.forget(host, "rescue")

    unless wait
      log I18n.t("rescue.no_wait", provider: provider)
      return EXIT_OK
    end

    deadline = Time.instant + timeout
    # Attente de la tâche avant de tester SSH : sinon on parle encore à
    # l'ancien système.
    Beryl::CLI::ServerTask.wait(server, task, logger, sleeper: sleeper)
    unless server.confirms_reboot?
      log I18n.t("rescue.ssh_drop", provider: provider)
      unless ssh_drop.call(host.rescue_ssh_host, host.port, SSH_DROP_TIMEOUT)
        log I18n.t("rescue.ssh_drop_late", provider: provider, minutes: SSH_DROP_TIMEOUT.total_minutes.to_i)
      end
    end

    target = Beryl.format_ssh_target(host)
    log I18n.t("rescue.ssh_wait", provider: provider, target: target, port: host.port, minutes: timeout.total_minutes.to_i)
    @@step_prefix = "2 #{provider} : "
    ssh_ok = wait_for_ssh.call(host.rescue_ssh_host, host.port, "root", timeout, SSH_POLL_INTERVAL)
    @@step_prefix = ""
    unless ssh_ok
      STDERR.puts I18n.t("common.error", message: I18n.t("rescue.ssh_timeout", target: target))
      return EXIT_SSH_FAILED
    end

    grant_root(server, task, deadline, root_check, key_pusher, promoter, pub, identity, sleeper)
    EXIT_OK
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
  rescue ex : MissingConfig
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_MISSING_CONFIG
  rescue ex : AccessFailed
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_TASK_FAILED
  rescue ex : Beryl::Adapter::RescueFailed
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_TASK_FAILED
  rescue ex : Beryl::Adapter::Error
    Beryl::CLI::AdapterExit.report(ex)
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  # Étape 3 : root joignable par la clé locale, selon le moyen d'entrer
  # donné par l'hébergeur. Rien à faire si root entre déjà par clé.
  private def self.grant_root(
    server : Beryl::Server,
    task : Beryl::Adapter::Task,
    deadline : Time::Instant,
    root_check : RootCheck,
    key_pusher : Beryl::CLI::RescueKey::Pusher,
    promoter : Beryl::CLI::RescueKey::Promoter,
    pub : String?,
    identity : String,
    sleeper : Beryl::CLI::ServerTask::Sleeper,
  ) : Nil
    host = server.host
    provider = server.adapter.display_name
    access = server.rescue_access(task)
    if (access && access.root_by_key?) || root_check.call(host)
      return log(I18n.t("rescue.access.root", provider: provider))
    end

    access ||= wait_access(server, task, deadline, sleeper)
    if access.user == "root"
      path = pub || raise MissingConfig.new(I18n.t("rescue.missing_public_key", path: Beryl::CLI::RescueKey.public_key_candidates(identity).join(", ")))
      log I18n.t("rescue.access.push", provider: provider, path: path)
      # Le rescue a pu changer de clé d'hôte depuis le dernier passage.
      Beryl::CLI::HostKeys.forget(host, "rescue")
      raise AccessFailed.new(I18n.t("rescue.access.push_failed")) unless key_pusher.call(host, path, access.password.not_nil!)
    else
      log I18n.t("rescue.access.promote", provider: provider, user: access.user)
      remaining = deadline - Time.instant
      remaining = SSH_POLL_INTERVAL unless remaining.positive?
      raise AccessFailed.new(I18n.t("rescue.access.promote_failed", user: access.user)) unless promoter.call(host, access.user, access.password, remaining)
    end
    raise AccessFailed.new(I18n.t("rescue.access.not_working")) unless root_check.call(host)
    log I18n.t("rescue.access.done", provider: provider)
  end

  # Redemande le moyen d'entrer jusqu'à ce que l'hébergeur le donne
  # (courriel d'OVH pour un VPS), dans le délai de la commande.
  private def self.wait_access(server : Beryl::Server, task : Beryl::Adapter::Task, deadline : Time::Instant,
                               sleeper : Beryl::CLI::ServerTask::Sleeper) : Beryl::Adapter::RescueAccess
    provider = server.adapter.display_name
    log I18n.t("rescue.access.wait", provider: provider)
    loop do
      raise AccessFailed.new(I18n.t("rescue.access.timeout", provider: provider)) if Time.instant >= deadline
      sleeper.call(ACCESS_POLL_INTERVAL)
      if access = server.rescue_access(task)
        return access
      end
    end
  end

  # Coupe la sonde de l'hébergeur avant le redémarrage (remise en service
  # par bootstrap / boot-hd). Un échec n'arrête pas le rescue : il est
  # signalé (l'hébergeur pourra ouvrir un incident pendant le redémarrage).
  private def self.suspend_monitoring(server : Beryl::Server) : Nil
    provider = server.adapter.display_name
    server.provider_monitoring!(false)
    log I18n.t("rescue.monitoring_off", provider: provider)
  rescue ex : Beryl::Adapter::ApiError
    log I18n.t("rescue.monitoring_failed", provider: provider, message: ex.message)
  end

  # Vrai si root entre par clé sur un Linux : rescue en place (le système
  # installé, lui, répond FreeBSD). Délai court du shard ssh.
  def self.root_by_key?(host : Beryl::Config::ResolvedHost) : Bool
    key = host.identity_file
    return false unless key
    conn = Beryl.ssh_connection(host: host.rescue_ssh_host, user: "root", port: host.port, identity_file: key)
    result = conn.exec("uname -s", raise_on_error: false)
    result.success? && result.stdout.strip == "Linux"
  rescue
    false
  end

  # Vrai dès que le port SSH cesse de répondre (le redémarrage a commencé) ;
  # faux s'il répond encore au bout de `timeout`.
  def self.default_ssh_drop(host : String, port : Int32, timeout : Time::Span) : Bool
    deadline = Time.instant + timeout
    while Time.instant < deadline
      begin
        TCPSocket.new(host, port, connect_timeout: 3.seconds).close
      rescue
        return true
      end
      sleep 3.seconds
    end
    false
  end

  # Par défaut, résolution DNS via `Socket::Addrinfo.resolve`.
  def self.default_dns_resolve(host : String) : Bool
    Socket::Addrinfo.resolve(host, 22, type: Socket::Type::STREAM) { |_| true }
    true
  rescue
    false
  end

  # Préfixe inséré au début des lignes de `default_wait_for_ssh`. Posé par
  # `run()` avant l'appel et remis à vide après : la numérotation de
  # l'étape suit, sans changer la signature injectable de `wait_for_ssh`.
  #
  # Format attendu : `"2 Scaleway : "` (avec espace final).
  @@step_prefix : String = ""

  # Attente SSH : une ligne de journal par tentative, avec la raison de
  # l'échec (TCP refused / timeout / autre). Pas de ticker animé (retour
  # terrain du 24 avril 2026 : il rendait la main après `[   0s]` sans
  # ligne finale, comme une exception silencieuse).
  #
  # `user` n'est pas utilisé (test TCP seulement) : la signature le garde
  # pour rester injectable de la même façon dans `rescue` et `boot-hd`.
  def self.default_wait_for_ssh(host : String, port : Int32, user : String, timeout : Time::Span, poll : Time::Span) : Bool
    _ = user
    start = Time.instant
    deadline = start + timeout
    attempt = 0
    while Time.instant < deadline
      attempt += 1
      elapsed = (Time.instant - start).total_seconds.to_i
      begin
        TCPSocket.new(host, port, connect_timeout: 5.seconds).close
        log "#{@@step_prefix}SSH répond sur #{host}:#{port} après #{elapsed}s (tentative #{attempt})"
        return true
      rescue ex
        reason = case ex
                 when Socket::ConnectError then "TCP refused"
                 when IO::TimeoutError     then "TCP timeout"
                 else                           "#{ex.class.name}: #{ex.message}"
                 end
        log "#{@@step_prefix}tentative #{attempt} à #{elapsed}s : #{reason}, retry dans #{poll.total_seconds.to_i}s"
        sleep poll
      end
    end
    false
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl rescue")} #{Beryl.format_step(message)}"
  end
end
