require "../config"
require "../ssh_connection"

# Rend root joignable par la clé locale sur un rescue démarré, selon le
# moyen d'entrer que donne l'hébergeur (`Beryl::Adapter::RescueAccess`) :
#
# * root avec mot de passe (VPS OVH) : `push_key` se connecte par mot de
#   passe et ajoute la clé publique locale ;
# * un autre utilisateur (Scaleway `rescue`, Dedibox `sd-<id>`) : `promote`
#   se connecte par clé sous ce nom, puis, par `sudo`, copie ses clés pour
#   root et autorise root en SSH.
#
# Le mot de passe passe par l'environnement (`SSH_ASKPASS`) ou par stdin
# (`sudo -S`) : jamais sur une ligne de commande, jamais au journal.
module Beryl::CLI::RescueKey
  # Commande lancée sur le rescue pour ajouter la clé reçue sur stdin.
  AUTHORIZE_COMMAND = "umask 077 && mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"

  # Variable d'environnement par laquelle ssh (son `SSH_ASKPASS`) reçoit
  # le mot de passe.
  PASSWORD_ENV = "BERYL_RESCUE_PASSWORD"

  # Attente entre deux essais de connexion de l'utilisateur du rescue.
  POLL_INTERVAL = 15.seconds

  # Nom d'utilisateur acceptable dans le script de promotion.
  USER_NAME = /\A[a-z_][a-z0-9_-]*\z/

  # (hôte, clé publique, mot de passe) → succès.
  alias Pusher = Proc(Beryl::Config::ResolvedHost, String, String, Bool)
  # (hôte, utilisateur, mot de passe sudo éventuel, délai) → succès.
  alias Promoter = Proc(Beryl::Config::ResolvedHost, String, String?, Time::Span, Bool)

  DEFAULT_PUSHER   = ->(host : Beryl::Config::ResolvedHost, pub : String, password : String) { push_key(host, pub, password) }
  DEFAULT_PROMOTER = ->(host : Beryl::Config::ResolvedHost, user : String, password : String?, timeout : Time::Span) {
    promote(host, user, password, timeout)
  }

  # Chemins possibles de la clé publique d'une clé privée, par ordre de
  # préférence : convention beryl `x.key` → `x.pub`, puis OpenSSH `x` →
  # `x.pub`.
  def self.public_key_candidates(identity : String) : Array(String)
    candidates = [] of String
    candidates << identity.rchop(".key") + ".pub" if identity.ends_with?(".key")
    candidates << "#{identity}.pub"
    candidates
  end

  # Clé publique de `identity` qui existe ; nil sinon.
  def self.public_key_path(identity : String) : String?
    public_key_candidates(identity).find { |p| File.exists?(p) }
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

  # Se connecte par clé sous `user` (en retentant jusqu'au délai : les
  # clés du compte arrivent parfois après sshd), puis promeut root par
  # `sudo`, avec `password` sur stdin s'il est donné.
  def self.promote(host : Beryl::Config::ResolvedHost, user : String, password : String?, timeout : Time::Span) : Bool
    return false unless user.matches?(USER_NAME)
    key = host.identity_file
    return false unless key
    conn = Beryl.ssh_connection(host: host.rescue_ssh_host, user: user, port: host.port, identity_file: key)
    deadline = Time.instant + timeout
    until linux?(conn)
      return false if Time.instant >= deadline
      sleep POLL_INTERVAL
    end
    command = password ? "sudo -S -p '' bash -s" : "sudo bash -s"
    stdin = password ? "#{password}\n#{promote_script(user)}" : promote_script(user)
    conn.exec(command, stdin: stdin, raise_on_error: false).success?
  end

  # Script lancé en root sur le rescue : les clés de `user` deviennent
  # celles de root, et root est autorisé en SSH. Pur.
  def self.promote_script(user : String) : String
    <<-BASH
      set -e
      mkdir -p /root/.ssh
      cp /home/#{user}/.ssh/authorized_keys /root/.ssh/authorized_keys
      chown root:root /root/.ssh/authorized_keys
      chmod 600 /root/.ssh/authorized_keys
      mkdir -p /etc/ssh/sshd_config.d
      echo 'PermitRootLogin yes' > /etc/ssh/sshd_config.d/beryl.conf
      (systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || service ssh reload) >/dev/null 2>&1
      BASH
  end

  private def self.linux?(conn : SSH::Connection) : Bool
    result = conn.exec("uname -s", raise_on_error: false)
    result.success? && result.stdout.strip == "Linux"
  rescue
    false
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
end
