require "option_parser"
require "./scope"
require "./option_errors"
require "ssh"
require "../config"
require "./account_utils"
require "./rescue"
require "./unlock"
require "./adapter_exit"
require "../server"
require "../i18n"

# Sous-commande `beryl reboot <host> [--soft|--hard]` (étape H3) :
# redémarre un host puis (optionnellement) déverrouille les pools
# chiffrés et relance les services applicatifs.
#
# Deux modes :
#
#   --soft (défaut) : par la connexion de beryl (compte `connect_user`,
#     rebond compris), `shutdown -r now` (FreeBSD) ou `systemctl reboot`
#     (Linux), par `sudo -n` hors root. Sécurise (le serveur synchronise
#     ses disques, ferme proprement les services). Échoue si SSH ou sudo
#     refuse.
#   --hard          : power cycle via API hébergeur (équivalent bouton
#     power physique). Marche TOUJOURS, ne dépend pas de l'état du
#     système. Indispensable quand sshd ne répond plus (kernel panic,
#     freeze) et qu'on n'a pas d'IPMI/KVM.
#
# Après reboot, attend que la machine réponde avec un NOUVEL identifiant de
# démarrage (`boot_id` / `kern.boottime`, preuve d'un vrai redémarrage), puis (si pools chiffrés déclarés)
# enchaîne automatiquement avec un `beryl unlock` pour rouvrir les
# datasets et redémarrer les services.
module Beryl::CLI::Reboot
  EXIT_OK             = 0
  EXIT_USAGE          = 1
  EXIT_SSH_FAILED     = 2
  EXIT_UNEXPECTED     = 3
  EXIT_BAD_CREDS      = 4
  EXIT_BAD_PROVIDER   = 5
  EXIT_MISSING_CONFIG = 6
  EXIT_API_ERROR      = 7
  EXIT_UNLOCK_FAILED  = 8
  EXIT_REBOOT_FAILED  = 9

  DEFAULT_SSH_WAIT_TIMEOUT = 10.minutes
  SSH_POLL_INTERVAL        = 15.seconds
  REBOOT_GRACE_PERIOD      = 30.seconds

  def self.run(config_root : String, args : Array(String)) : Int32
    mode : Symbol = :soft
    wait = true
    skip_unlock = false
    timeout = DEFAULT_SSH_WAIT_TIMEOUT
    account_hint : String? = nil
    domain_hint : String? = nil
    provider_override : String? = nil
    dry_run = true
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl reboot <host> [--soft|--hard] [options]"
      p.on("--soft", I18n.t("reboot.option.soft")) { mode = :soft }
      p.on("--hard", I18n.t("reboot.option.hard")) { mode = :hard }
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-P NAME", "--provider=NAME", I18n.t("reboot.option.provider")) { |v| provider_override = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-W", "--no-wait", I18n.t("reboot.option.no-wait")) { wait = false }
      p.on("-U", "--no-unlock", I18n.t("reboot.option.no-unlock")) { skip_unlock = true }
      p.on("-t MIN", "--timeout=MIN", I18n.t("reboot.option.timeout", default_ssh_wait_timeout: DEFAULT_SSH_WAIT_TIMEOUT.total_minutes.to_i)) { |v| timeout = v.to_i.minutes }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("reboot", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl reboot <host> [--soft|--hard]"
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

    target = Beryl.format_ssh_target(host)
    units = units_to_unlock(host, skip_unlock)

    log "reboot #{target} mode=#{mode}#{units.empty? ? "" : " (chiffré, à déverrouiller ensuite : #{units.join(", ")})"}"

    if dry_run
      case mode
      when :soft
        log "DRY-RUN : ssh #{host.connect_user}@#{host.ssh_host} → #{host.connect_user == "root" ? "" : "sudo "}" \
            "shutdown -r now (FreeBSD) / systemctl reboot (Linux)"
      when :hard
        log "DRY-RUN : API #{host.provider || "?"} → power cycle (équivalent bouton physique)"
      end
      log "DRY-RUN : attente du redémarrage (preuve : l'identifiant de démarrage change), #{timeout.total_minutes.to_i} min au plus" if wait
      unless units.empty?
        log "DRY-RUN : puis beryl unlock #{host.account_name}/#{host.fqdn}"
      end
      return EXIT_OK
    end

    # Connexion de beryl (compte `connect_user`, rebond `proxy_command` /
    # `proxy_jump` compris) : sert à relever l'identifiant de démarrage avant
    # et après, donc à PROUVER le redémarrage.
    conn = host.connection
    before = boot_marker(conn)

    case mode
    when :soft
      return EXIT_REBOOT_FAILED unless trigger_soft_reboot(host, conn)
    when :hard
      trigger_hard_reboot(host, provider_override)
    end

    return EXIT_OK unless wait

    log "2 attente du redémarrage de #{target} (preuve : l'identifiant de démarrage change), #{timeout.total_minutes.to_i} min au plus — une ligne toutes les #{SSH_POLL_INTERVAL.total_seconds.to_i} s"
    unless wait_for_reboot(conn, before, timeout)
      STDERR.puts "beryl : #{target} n'a pas redémarré, ou ne répond plus, après #{timeout.total_minutes.to_i} min"
      return EXIT_SSH_FAILED
    end
    log "3 #{target} a redémarré et répond"

    unless units.empty?
      log "4 enchaînement avec beryl unlock pour #{units.join(", ")}"
      # On ré-utilise la commande unlock comme une fonction. `--apply` : unlock
      # est en essai à blanc par défaut, et ce redémarrage-ci a bien eu lieu.
      unlock_args = ["#{host.account_name}/#{host.fqdn}", "--apply"]
      ec = Beryl::CLI::Unlock.run(config_root, unlock_args)
      if ec == Beryl::CLI::Unlock::EXIT_SERVICES_FAILED
        STDERR.puts "beryl : reboot et unlock OK, mais une action after_unlock a échoué : voir ci-dessus"
        return EXIT_UNLOCK_FAILED
      elsif ec != Beryl::CLI::Unlock::EXIT_OK
        STDERR.puts "beryl : reboot OK mais unlock a échoué (code #{ec}). Réessayez avec : beryl unlock #{host.account_name}/#{host.fqdn}"
        return EXIT_UNLOCK_FAILED
      end
    end

    log "reboot #{target} terminé"
    log I18n.t("reboot.still_locked", host: host.short_name) if skip_unlock && host.encrypted?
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
  rescue ex : Beryl::Adapter::AuthError
    STDERR.puts "beryl : #{ex.message}"
    EXIT_BAD_CREDS
  rescue ex : Beryl::Adapter::Error
    Beryl::CLI::AdapterExit.report(ex)
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  # Ce qui revient verrouillé : pools de données chiffrés ET datasets du
  # zroot (`zroot/encrypted`, profil standard). Vide avec `--no-unlock`.
  def self.units_to_unlock(host : Beryl::Config::ResolvedHost, skip : Bool) : Array(String)
    skip ? [] of String : host.encryption_units
  end

  # Identifiant du démarrage en cours : `boot_id` (Linux), sinon
  # `kern.boottime` (FreeBSD). Il change à chaque démarrage : c'est la
  # preuve qu'un redémarrage a VRAIMENT eu lieu (un sshd qui répond ne
  # prouve rien). Enveloppé dans `sh -c` : le shell de connexion peut être
  # csh, qui lit mal les redirections.
  BOOT_MARKER = "sh -c 'cat /proc/sys/kernel/random/boot_id 2>/dev/null || sysctl -n kern.boottime'"

  # Commande qui lance le redémarrage en arrière-plan (la session SSH rend
  # la main avant que le système ne s'arrête) : `systemctl reboot` sous
  # Linux, `shutdown -r now` sur FreeBSD, par `sudo -n` hors root.
  def self.reboot_command(uname : String, root : Bool) : String
    stop = uname == "Linux" ? "systemctl reboot" : "shutdown -r now"
    sudo = root ? "" : "sudo -n "
    %(sh -c '#{sudo}nohup sh -c "sleep 2; #{stop}" >/dev/null 2>&1 &')
  end

  # Redémarré : la machine répond, avec un identifiant de démarrage
  # différent de celui relevé avant (ou, s'il était inconnu, n'importe lequel).
  def self.rebooted?(before : String?, after : String?) : Bool
    return false if after.nil? || after.empty?
    before.nil? || before.empty? || before != after
  end

  # Identifiant de démarrage lu par la connexion de beryl (rebond compris :
  # `proxy_command` / `proxy_jump`), nil si la machine ne répond pas.
  private def self.boot_marker(conn : SSH::Connection) : String?
    res = conn.exec(BOOT_MARKER, raise_on_error: false)
    res.success? ? res.stdout.strip : nil
  rescue
    nil
  end

  # Reboot soft : par la connexion de beryl (compte `connect_user`, rebond
  # compris), `sudo -n` hors root. Renvoie false si SSH ou sudo refuse —
  # jamais de faux succès.
  private def self.trigger_soft_reboot(host : Beryl::Config::ResolvedHost, conn : SSH::Connection) : Bool
    user = host.connect_user
    uname = conn.exec("uname -s", raise_on_error: false)
    unless uname.success?
      STDERR.puts "beryl : SSH #{user}@#{host.ssh_host} ne répond pas — #{uname.stderr.strip}"
      STDERR.puts "        Si le serveur est freezé, utilisez `--hard` pour forcer un power cycle via l'API hébergeur."
      return false
    end
    root = user == "root"
    if !root && !conn.exec("sudo -n true", raise_on_error: false).success?
      STDERR.puts "beryl : #{user} ne peut pas sudo sans mot de passe sur #{host.fqdn} — redémarrage impossible"
      return false
    end
    command = reboot_command(uname.stdout.strip, root)
    log "1 SSH #{user}@#{host.ssh_host} → #{command}"
    conn.exec(command, raise_on_error: false)
    true
  rescue ex
    STDERR.puts "beryl : SSH a échoué pour le reboot soft — #{ex.class}: #{ex.message}"
    STDERR.puts "        Si le serveur est freezé, utilisez `--hard` pour forcer un power cycle via l'API hébergeur."
    false
  end

  # Ce que montre une tentative, pour l'affichage pendant l'attente.
  def self.poll_status(before : String?, after : String?) : String
    if after.nil? || after.empty?
      "pas de réponse (redémarrage en cours)"
    elsif rebooted?(before, after)
      "redémarrée"
    else
      "répond encore sur l'ancien démarrage"
    end
  end

  # Attend que la machine réponde avec un NOUVEL identifiant de démarrage,
  # une ligne par tentative (temps écoulé + constat).
  private def self.wait_for_reboot(conn : SSH::Connection, before : String?, timeout : Time::Span) : Bool
    start = Time.instant
    deadline = start + timeout
    sleep REBOOT_GRACE_PERIOD
    loop do
      after = boot_marker(conn)
      elapsed = (Time.instant - start).total_seconds.to_i
      log "2 #{elapsed // 60} min #{(elapsed % 60).to_s.rjust(2, '0')} s : #{poll_status(before, after)}"
      return true if rebooted?(before, after)
      return false if Time.instant >= deadline
      sleep SSH_POLL_INTERVAL
    end
  end

  # Reboot hard : coupure électrique par l'API de l'hébergeur, quel qu'il
  # soit (adaptateur de la fiche, ou de `--provider`). Le redémarrage est
  # prouvé ensuite par l'identifiant de démarrage, pas par la tâche.
  private def self.trigger_hard_reboot(host : Beryl::Config::ResolvedHost, provider : String?) : Nil
    server = Beryl::Server.for(host, provider: provider)
    log "1 #{server.adapter.display_name} : redémarrage matériel (équivalent bouton physique)"
    server.reboot!(hard: true)
    sleep REBOOT_GRACE_PERIOD
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl reboot")} #{Beryl.format_step(message)}"
  end
end
