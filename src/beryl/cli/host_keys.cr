require "../config"
require "../known_hosts"
require "../i18n"

# Clés d'hôte d'un serveur dans le `known_hosts` de l'opérateur, oubliées à
# chaque changement de système : `beryl rescue` (rescue Linux), `beryl
# boot-hd` (retour au système installé) et `beryl bootstrap` (nouvelle
# installation). Sans cela, son prochain `ssh` bute sur « REMOTE HOST
# IDENTIFICATION HAS CHANGED » (beryl lui-même ne vérifie pas les clés).
module Beryl::CLI::HostKeys
  # Noms et adresses sous lesquels l'opérateur a pu joindre le serveur
  # (FQDN, nom hébergeur, IP publiques, vRack, overlay).
  def self.names(host : Beryl::Config::ResolvedHost) : Array(String)
    names = [host.fqdn, host.ssh_host, host.rescue_ssh_host]
    names.concat([host.ovh_service_name, host.inventory.ipv4, host.inventory.ipv6, host.overlay_ip].compact)
    names.concat(host.vrack_ips)
    names.uniq
  end

  # Retire les clés et le signale ; un échec n'invalide pas la commande.
  def self.forget(host : Beryl::Config::ResolvedHost, command : String) : Nil
    found = Beryl::KnownHosts.forget(names(host), host.port)
    return if found.empty?
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl #{command}")} " +
                I18n.t("known-hosts.forgotten", names: found.join(", "), path: Beryl::KnownHosts.default_path)
  rescue ex
    STDERR.puts I18n.t("known-hosts.forget_failed", host: host.fqdn, error: ex.message)
  end
end
