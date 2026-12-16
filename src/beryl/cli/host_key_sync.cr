require "./config_git"
require "./ssh_config"
require "../config"
require "../host_key"
require "../i18n"

# Phase « clé d'hôte » de `beryl sync` (et de `beryl host-keys`) : inscrit la
# clé hybride post-quantique d'un serveur dans le `known_hosts` de sa société,
# puis regénère `~/.ssh/beryl--<société>.conf`, qui la préfère alors.
#
# La connexion ordinaire de beryl ne vérifie pas les clés d'hôte : elle ne sert
# ici qu'à voir s'il y a quelque chose à faire. La clé INSCRITE est relue par
# une connexion à part, qui exige la clé ed25519 déjà inscrite. Serveur sans
# clé inscrite : rien (`beryl host-keys` d'abord).
module Beryl::CLI::HostKeySync
  PUB = "#{Beryl::HostKey::HYBRID_PATH}.pub"

  # `shell` : tout ce qui répond à `exec` (session de sync, connexion). Un
  # échec est signalé sans faire échouer la commande.
  def self.run(config_root : String, host : Beryl::Config::ResolvedHost, shell, dry_run : Bool, command : String) : Nil
    path = Beryl::HostKey.path(host.account.path)
    return unless File.exists?(path)
    known = Beryl::HostKey.entries(File.read(path), host.fqdn)
    return unless known.has_key?("ssh-ed25519")
    seen = hybrid(shell.exec("cat #{PUB} 2>/dev/null", raise_on_error: false).stdout) || return
    return if known[Beryl::HostKey::HYBRID_TYPE]? == seen

    key = verified_key(host, path)
    unless key
      log(command, I18n.t("host-keys.hybrid.unverified", host: host.fqdn, path: path))
      return
    end
    fingerprint = Beryl::HostKey.fingerprint("#{Beryl::HostKey::HYBRID_TYPE} #{key}")
    if dry_run
      log(command, I18n.t("host-keys.hybrid.would_record", fingerprint: fingerprint, host: host.fqdn))
      return
    end
    record(config_root, host, path, key)
    log(command, I18n.t("host-keys.hybrid.recorded", fingerprint: fingerprint, host: host.fqdn))
  rescue ex
    log(command, I18n.t("host-keys.hybrid.failed", error: ex.message, host: host.fqdn))
  end

  # Verrou sur le fichier : `sync --parallel` inscrit plusieurs serveurs à la
  # fois. Relu sous le verrou, et commité avant de le rendre.
  private def self.record(config_root : String, host : Beryl::Config::ResolvedHost, path : String, key : String) : Nil
    File.open(path, "r") do |lock|
      lock.flock_exclusive do
        content = File.read(path)
        File.write(path, with_hybrid(content, host.fqdn, key))
        Beryl::CLI::ConfigGit.commit([path], I18n.t("host-keys.hybrid.commit", host: host.fqdn), false)
        Beryl::CLI::SshConfig.run(config_root, [host.account_name, "--apply"])
      end
    end
  end

  # Les autres clés du serveur restent. Pur.
  def self.with_hybrid(content : String, fqdn : String, key : String) : String
    keys = Beryl::HostKey.entries(content, fqdn).merge({Beryl::HostKey::HYBRID_TYPE => key})
    Beryl::HostKey.with_entries(content, fqdn, keys.map { |type, value| "#{type} #{value}" })
  end

  # Clé hybride (base64) d'un fichier `.pub`, nil si ce n'en est pas une. Pur.
  def self.hybrid(content : String) : String?
    type, _, rest = content.strip.partition(' ')
    rest.split.first? if type == Beryl::HostKey::HYBRID_TYPE
  end

  private def self.verified_key(host : Beryl::Config::ResolvedHost, known_hosts : String) : String?
    output = IO::Memory.new
    status = Process.run("ssh", verified_args(host.connection, host.fqdn, known_hosts), output: output, error: Process::Redirect::Close)
    hybrid(output.to_s) if status.success?
  end

  # Arguments de la connexion de beryl, rendue stricte : ssh retient la
  # PREMIÈRE valeur de chaque option. Pas de session partagée, qui aurait pu
  # être ouverte sans vérification. Pur.
  def self.verified_args(connection : SSH::Connection, fqdn : String, known_hosts : String) : Array(String)
    strict = {
      "ControlMaster"         => "no",
      "ControlPath"           => "none",
      "HostKeyAlgorithms"     => "ssh-ed25519",
      "HostKeyAlias"          => fqdn,
      "StrictHostKeyChecking" => "yes",
      "UserKnownHostsFile"    => %("#{known_hosts}"),
    }
    ["-n"] + strict.flat_map { |name, value| ["-o", "#{name}=#{value}"] } + connection.ssh_args("cat #{PUB}")
  end

  private def self.log(command : String, message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag(command)} #{message}" # i18n: format
  end
end
