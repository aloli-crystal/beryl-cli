require "../config"
require "../providers/ovh"
require "./host_keys"
require "./vps_rescue_mail"
require "../i18n"

# Rescue d'un VPS OVH (`kind: vps`), appelé par `beryl rescue`.
#
# Différence avec un dédié : le rescue d'un VPS ne prend pas de clé SSH.
# OVH envoie par mail un lien qui affiche le mot de passe root temporaire.
# beryl lit ce courriel par l'API, récupère le mot de passe
# (cf. `VpsRescueMail`) et s'en sert une fois, pour poser la clé locale
# (celle de `ovh.ssh_key_name`) sur le rescue. Le mot de passe reste en
# mémoire : ni fichier, ni journal, ni ligne de commande. Ensuite, wipe,
# scan et bootstrap se connectent par clé, comme sur un dédié.
#
# Étapes :
#   1. mode de démarrage « rescue » (`PUT /vps/{service}`), puis
#      redémarrage si OVH n'en a pas lancé un de lui-même ;
#   2. attente de l'état « rescued » ;
#   3. attente du port SSH ;
#   4. si root n'entre pas déjà par clé : attente du courriel d'OVH,
#      puis pose de la clé avec le mot de passe.
#
# Si le VPS est déjà en rescue, l'étape 1 est sautée : relancer la
# commande ne redémarre pas le VPS (le mot de passe reçu reste valable).
class Beryl::CLI::VpsRescue
  RESCUED = "rescued"

  # Commande lancée sur le rescue pour ajouter la clé reçue sur stdin.
  AUTHORIZE_COMMAND = "umask 077 && mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"

  # Délai laissé à OVH pour lancer de lui-même le redémarrage après le
  # changement de `netbootMode`.
  NETBOOT_SETTLE = 10.seconds

  MAIL_POLL_INTERVAL  = 15.seconds
  STATE_POLL_INTERVAL = 15.seconds

  # Variable d'environnement par laquelle ssh (son `SSH_ASKPASS`) reçoit
  # le mot de passe.
  PASSWORD_ENV = "BERYL_RESCUE_PASSWORD"

  class Failed < Exception
  end

  alias KeyCheck = Proc(Beryl::Config::ResolvedHost, Bool)
  alias KeyPusher = Proc(Beryl::Config::ResolvedHost, String, String, Bool)
  alias Logger = Proc(String, Nil)
  alias Sleeper = Proc(Time::Span, Nil)
  alias SshWaiter = Proc(String, Int32, Time::Span, Bool)

  def initialize(
    @host : Beryl::Config::ResolvedHost,
    @provider : Beryl::Providers::Ovh,
    @log : Logger,
    @ssh_waiter : SshWaiter,
    @key_works : KeyCheck,
    @key_pusher : KeyPusher = ->(host : Beryl::Config::ResolvedHost, pub : String, password : String) { VpsRescue.push_key(host, pub, password) },
    @sleeper : Sleeper = ->(span : Time::Span) { sleep(span); nil },
  )
  end

  # Ce qui serait fait, sans appel à l'API ni connexion.
  def dry_run(wait : Bool, timeout : Time::Span) : Nil
    service = service_name
    @log.call("DRY-RUN : OVHcloud VPS → netbootMode=rescue (PUT /vps/#{service}), puis redémarrage")
    return unless wait
    @log.call("DRY-RUN : puis attente de l'état « #{RESCUED} » et du port SSH " \
              "(#{@host.rescue_ssh_host}:#{@host.port}, timeout #{timeout.total_minutes.to_i} min)")
    @log.call("DRY-RUN : puis lecture du courriel d'OVH par l'API et récupération du mot de passe du rescue")
    @log.call("DRY-RUN : puis pose de la clé #{public_key_path} pour root")
  end

  # Passe le VPS en rescue ; avec `wait`, attend le rescue et y pose la clé.
  def run(wait : Bool, timeout : Time::Span) : Nil
    service = service_name
    pub = public_key_path
    deadline = Time.instant + timeout
    mail = VpsRescueMail.new(@provider, service)

    state = @provider.vps_state(service)
    if state == RESCUED
      @log.call("1 OVH VPS : #{service} déjà en rescue — pas de redémarrage")
    else
      mail.remember_existing if wait
      @log.call("1 OVH VPS : #{service} (état #{state || "?"}) → netbootMode=rescue")
      @provider.vps_netboot!(service, "rescue")
      @sleeper.call(NETBOOT_SETTLE)
      if @provider.vps_task_pending?(service)
        @log.call("1 OVH VPS : redémarrage lancé par OVH")
      else
        task = @provider.vps_reboot!(service)
        @log.call("1 OVH VPS : redémarrage demandé#{task ? " (tâche ##{task})" : ""}")
      end
      Beryl::CLI::HostKeys.forget(@host, "rescue")
      unless wait
        @log.call("1 OVH VPS : attente désactivée (--no-wait) ; la clé n'est pas posée")
        return
      end
      wait_rescued(service, deadline)
    end

    remaining = deadline - Time.instant
    unless remaining.positive? && @ssh_waiter.call(@host.rescue_ssh_host, @host.port, remaining)
      raise Failed.new(I18n.t("rescue.vps.ssh_timeout", target: "#{@host.rescue_ssh_host}:#{@host.port}"))
    end

    if @key_works.call(@host)
      @log.call("3 OVH VPS : root entre déjà par clé sur le rescue")
      return
    end

    password = wait_password(mail, deadline)
    @log.call("3 OVH VPS : pose de la clé #{pub} pour root")
    # Le rescue a pu changer de clé d'hôte depuis le dernier passage.
    Beryl::CLI::HostKeys.forget(@host, "rescue")
    unless @key_pusher.call(@host, pub, password)
      raise Failed.new(I18n.t("rescue.vps.key_push_failed"))
    end
    unless @key_works.call(@host)
      raise Failed.new(I18n.t("rescue.vps.key_not_working"))
    end
    @log.call("3 OVH VPS : clé posée, root entre par clé")
  rescue ex : VpsRescueMail::Failed
    raise Failed.new(ex.message)
  end

  # Lance `ssh` en mot de passe seulement, la clé publique sur stdin. ssh
  # obtient le mot de passe d'un petit script `SSH_ASKPASS`, qui le lit
  # dans l'environnement : le script lui-même ne contient aucun secret.
  # Clé d'hôte du rescue apprise à la première connexion.
  def self.push_key(host : Beryl::Config::ResolvedHost, pub_path : String, password : String) : Bool
    with_askpass(password) do |env|
      Process.run("ssh", push_args(host), env: env, input: IO::Memory.new(File.read(pub_path)),
        output: :inherit, error: :inherit).success?
    end
  end

  # Environnement qui fait répondre `password` à ssh, le temps du bloc.
  def self.with_askpass(password : String, & : Hash(String, String) -> T) : T forall T
    script = File.tempname("beryl-askpass", ".sh")
    File.write(script, %(#!/bin/sh\nprintf '%s\\n' "$#{PASSWORD_ENV}"\n), perm: 0o700)
    begin
      yield({
        "DISPLAY"             => "none",
        PASSWORD_ENV          => password,
        "SSH_ASKPASS"         => script,
        "SSH_ASKPASS_REQUIRE" => "force",
      })
    ensure
      File.delete?(script)
    end
  end

  private def self.push_args(host : Beryl::Config::ResolvedHost) : Array(String)
    [
      "-F", "/dev/null",
      "-p", host.port.to_s,
      "-o", "AddressFamily=inet",
      "-o", "NumberOfPasswordPrompts=1",
      "-o", "PreferredAuthentications=keyboard-interactive,password",
      "-o", "PubkeyAuthentication=no",
      "-o", "StrictHostKeyChecking=accept-new",
      "root@#{host.rescue_ssh_host}",
      AUTHORIZE_COMMAND,
    ]
  end

  private def service_name : String
    @host.ovh_service_name || raise Failed.new(I18n.t("rescue.vps.missing_service_name", host: @host.fqdn))
  end

  # Clé publique de la clé locale de `ovh.ssh_key_name` (ou `identity_file`).
  # Deux conventions, comme `rescue` (Scaleway) : beryl `x.key` → `x.pub`,
  # puis OpenSSH `x` → `x.pub`.
  private def public_key_path : String
    identity = @host.identity_file || raise Failed.new(I18n.t("rescue.vps.missing_identity", host: @host.fqdn))
    VpsRescue.public_key_candidates(identity).find { |p| File.exists?(p) } ||
      raise Failed.new(I18n.t("rescue.vps.missing_public_key", path: VpsRescue.public_key_candidates(identity).join(", ")))
  end

  # Chemins possibles de la clé publique d'une clé privée, par ordre de préférence.
  def self.public_key_candidates(identity : String) : Array(String)
    candidates = [] of String
    candidates << identity.rchop(".key") + ".pub" if identity.ends_with?(".key")
    candidates << "#{identity}.pub"
    candidates
  end

  # Attend le courriel d'OVH et rend le mot de passe du rescue.
  private def wait_password(mail : VpsRescueMail, deadline : Time::Instant) : String
    @log.call("3 OVH VPS : attente du courriel d'OVH (mot de passe du rescue)")
    loop do
      if password = mail.password
        @log.call("3 OVH VPS : mot de passe du rescue récupéré")
        return password
      end
      raise Failed.new(I18n.t("rescue.vps.mail_timeout", service: service_name)) if Time.instant >= deadline
      @sleeper.call(MAIL_POLL_INTERVAL)
    end
  end

  private def wait_rescued(service : String, deadline : Time::Instant) : Nil
    @log.call("2 OVH VPS : attente de l'état « #{RESCUED} »")
    loop do
      state = @provider.vps_state(service)
      return @log.call("2 OVH VPS : #{service} en rescue") if state == RESCUED
      raise Failed.new(I18n.t("rescue.vps.not_rescued", service: service, state: state || "?")) if Time.instant >= deadline
      @sleeper.call(STATE_POLL_INTERVAL)
    end
  end
end
