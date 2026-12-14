require "socket"
require "../config"
require "../i18n"

module Beryl::CLI
  # Contrôle préalable des commandes qui (ré)installent un serveur
  # (`bootstrap`, `os-install`) : le nom complet du serveur doit déjà
  # pointer sur son adresse publique (`inventory.ipv4`). Sans lui, la suite
  # (`beryl sync`, ssh) ne trouve pas le serveur : constaté le 4 déc. 2026
  # sur ren, réinstallé après la purge DNS des anciens serveurs.
  #
  # Lecture par le résolveur du poste (ce que verront ssh et `beryl sync`).
  # Essai à blanc : avertissement, la suite est affichée. `--apply` :
  # refus, avec la commande qui pose les enregistrements.
  module DnsCheck
    extend self

    # Adresses IPv4 publiées pour `fqdn` (vide : nom inconnu).
    def resolved_ipv4(fqdn : String) : Array(String)
      Socket::Addrinfo.resolve(fqdn, 22, Socket::Family::INET, Socket::Type::STREAM)
        .map(&.ip_address.address).uniq!.sort!
    rescue Socket::Addrinfo::Error
      [] of String
    end

    # Écart entre le DNS et l'adresse attendue, nil si conforme.
    def problem(fqdn : String, expected : String, found : Array(String)) : String?
      return I18n.t("dns.check.missing", host: fqdn, ip: expected) if found.empty?
      return I18n.t("dns.check.mismatch", host: fqdn, ip: expected, found: found.join(", ")) unless found.includes?(expected)
      nil
    end

    # true : on peut continuer. Affiche l'écart éventuel ; refuse en
    # `--apply`. Fiche sans adresse publique (autre hébergeur qu'OVH) :
    # contrôle impossible, signalé, jamais bloquant.
    def ok?(host : Beryl::Config::ResolvedHost, dry_run : Bool, command : String) : Bool
      fqdn = host.fqdn
      expected = host.inventory.ipv4
      unless expected
        STDERR.puts I18n.t("dns.check.no_ip", host: fqdn)
        return true
      end
      issue = problem(fqdn, expected, resolved_ipv4(fqdn))
      return true unless issue
      fix = I18n.t("dns.check.fix", short: host.short_name)
      if dry_run
        STDERR.puts I18n.t("dns.check.warning", command: command, issue: issue, fix: fix)
        return true
      end
      STDERR.puts I18n.t("dns.check.refused", command: command, issue: issue, fix: fix)
      false
    end
  end
end
