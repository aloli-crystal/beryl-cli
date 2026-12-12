require "option_parser"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "./info"
require "../apply/primitives/netif6"
require "../i18n"

# Sous-commande `beryl dns purge <portée> [--zone=a,b] [--apply]` : supprime
# des zones DNS les enregistrements qui désignent des serveurs RENDUS (anciens
# serveurs effacés et résiliés) — l'inverse de `beryl dns host`.
#
# Sont supprimés, dans chaque zone :
#
# * les A / AAAA dont la cible est l'IPv4 / l'IPv6 publique d'un serveur de la
#   portée (`inventory.ipv4`, `inventory.ipv6` de sa fiche) ;
# * les CNAME dont la cible est le nom d'un de ces serveurs (`<court>.<domaine>`,
#   `ovh.service_name`) ou le nom d'un A / AAAA supprimé ci-dessus ;
# * les A / AAAA / CNAME NOMMÉS par `--name` (sous-domaine, ou nom complet),
#   quelle que soit leur cible : restes qui ne désignent plus un serveur de la
#   portée (CNAME vers un nom déjà repointé…) ; un CNAME vers eux aussi.
#
# Zones : celle du domaine des serveurs par défaut ; `--zone` en donne la liste
# (une zone que la configuration ne déclare pas, ex. un autre TLD de la
# société, est acceptée : elle doit être chez OVH, avec les identifiants de la
# société des serveurs). Essai à blanc par défaut, `--apply` pour supprimer,
# puis la zone est rafraîchie. Droits `GET` / `DELETE /domain/zone/*/record*`
# et `POST /domain/zone/*/refresh` de la clé API (déjà accordés).
module Beryl::CLI::DnsPurge
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  TYPES = %w[A AAAA CNAME]

  # Enregistrement de zone, tel que lu chez OVH.
  record Rec, id : Int64, zone : String, sub : String, type : String, target : String do
    def fqdn : String
      sub.empty? ? zone : "#{sub}.#{zone}"
    end
  end

  # Ce qui désigne les serveurs de la portée : adresses (forme canonique pour
  # l'IPv6) et noms, chacun associé au serveur (nom court) pour l'affichage.
  # `named` : noms donnés par `--name`, en minuscules, sans point final.
  record Targets, ips : Hash(String, String), names : Hash(String, String), named : Array(String) = [] of String

  def self.run(config_root : String, args : Array(String)) : Int32
    dry_run = true
    zones_opt : String? = nil
    names_opt : String? = nil
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("dns.purge.usage")
      p.on("-z ZONES", "--zone=ZONES", I18n.t("dns.purge.option.zone")) { |v| zones_opt = v }
      p.on("-n NAMES", "--name=NAMES", I18n.t("dns.purge.option.name")) { |v| names_opt = v }
      p.on("--apply", I18n.t("dns.purge.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, _ = Beryl::CLI::Scope.args("dns purge", positional) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("dns.purge.missing_scope")
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("dns purge", root, scope, I18n.t("dns.purge.no_public_ipv4")) { |h| !h.inventory.ipv4.nil? } || return EXIT_USAGE
    accounts = hosts.map(&.account_name).uniq
    if accounts.size > 1
      STDERR.puts I18n.t("dns.purge.several_accounts", accounts: accounts.join(", "))
      return EXIT_USAGE
    end
    zones = zones_opt.try { |z| Beryl::CLI::Scope.parts(z) } || hosts.map(&.domain_name).uniq
    if zones.empty?
      STDERR.puts I18n.t("dns.purge.empty_zone")
      return EXIT_USAGE
    end

    targets = targets_of(hosts, names_opt.try { |n| Beryl::CLI::Scope.parts(n) } || [] of String)
    root.env_file.apply_all_to_env(accounts.first, overwrite: true)
    client = Beryl::CLI::Credentials.ovh_client

    results = zones.map { |zone| purge_zone(client, zone, targets, dry_run) }
    code = results.includes?(nil) ? EXIT_API_ERROR : EXIT_OK
    if dry_run && results.compact.sum > 0
      zone_arg = zones_opt ? " --zone=#{zones.join(",")}" : ""
      name_arg = names_opt ? " --name=#{names_opt}" : ""
      puts "\n#{I18n.t("dns.purge.apply_hint", scope: scope, zone_arg: zone_arg, name_arg: name_arg)}"
    end
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  # Une zone : liste, puis suppression (hors essai à blanc) et rafraîchissement.
  # Nombre d'enregistrements visés ; nil sur erreur de l'API.
  private def self.purge_zone(client : OvhApi::Client, zone : String, targets : Targets, dry_run : Bool) : Int32?
    records = TYPES.flat_map { |t| read_records(client, zone, t) }
    doomed = select_doomed(records, targets)
    if doomed.empty?
      puts I18n.t("dns.purge.zone.nothing", zone: zone, read: records.size)
    else
      puts I18n.t("dns.purge.zone.doomed", zone: zone, count: doomed.size, read: records.size)
    end
    doomed.each { |r, why| puts "  #{r.type.ljust(5)} #{r.fqdn} → #{r.target}   (#{why})" } # i18n: format
    unless dry_run || doomed.empty?
      doomed.each { |r, _| client.domains.delete_record(zone, r.id) }
      client.domains.refresh(zone)
      puts "  " + I18n.t("dns.purge.zone.deleted", count: doomed.size)
    end
    doomed.size
  rescue ex : OvhApi::Error
    STDERR.puts I18n.t("dns.purge.zone.api_error", zone: zone, message: ex.message)
    nil
  end

  # Adresses et noms des serveurs. Pur.
  def self.targets_of(hosts : Array(Beryl::Config::ResolvedHost), named : Array(String) = [] of String) : Targets
    ips = {} of String => String
    names = {} of String => String
    hosts.each do |h|
      h.inventory.ipv4.try { |ip| ips[ip] = h.short_name }
      h.inventory.ipv6.try { |ip| ips[canonical_ip(ip)] = h.short_name }
      names[h.fqdn.downcase] = h.short_name
      h.ovh_service_name.try { |sn| names[sn.downcase] = h.short_name }
    end
    Targets.new(ips: ips, names: names, named: named.map(&.downcase.rchop('.')))
  end

  # Enregistrements à supprimer, avec la raison. Les noms de `--name` d'abord,
  # puis les A/AAAA des serveurs ; les CNAME APRÈS : un CNAME vers un nom
  # supprimé l'est aussi. Pur.
  def self.select_doomed(records : Array(Rec), targets : Targets) : Array({Rec, String})
    out = [] of {Rec, String}
    names = targets.names.dup
    records.each do |r|
      next unless named?(r, targets.named)
      out << {r, I18n.t("dns.purge.reason.named")}
      names[r.fqdn.downcase] = r.fqdn.downcase
    end
    records.each do |r|
      next if out.any? { |d, _| d.id == r.id }
      next unless r.type == "A" || r.type == "AAAA"
      host = targets.ips[r.type == "AAAA" ? canonical_ip(r.target) : r.target]?
      next unless host
      out << {r, I18n.t("dns.purge.reason.ip", host: host)}
      names[r.fqdn.downcase] = host
    end
    records.each do |r|
      next if out.any? { |d, _| d.id == r.id }
      next unless r.type == "CNAME"
      host = names[cname_target(r)]?
      out << {r, I18n.t("dns.purge.reason.name", host: host)} if host
    end
    out
  end

  # L'enregistrement porte-t-il un nom de `--name` (nom complet, ou
  # sous-domaine de sa zone) ? Pur.
  def self.named?(r : Rec, named : Array(String)) : Bool
    fqdn = r.fqdn.downcase
    named.any? { |n| n == fqdn || n == r.sub.downcase }
  end

  # Cible absolue d'un CNAME, sans point final : une cible sans point est
  # relative à la zone. Pur.
  def self.cname_target(r : Rec) : String
    t = r.target.downcase
    t.ends_with?('.') ? t.rchop('.') : "#{t}.#{r.zone}"
  end

  # IPv6 en forme canonique (OVH écrit parfois la forme longue). Pur.
  def self.canonical_ip(ip : String) : String
    ip.includes?(':') ? Beryl::Apply::Netif6.canonical(ip) : ip
  end

  private def self.read_records(client : OvhApi::Client, zone : String, type : String) : Array(Rec)
    client.domains.records(zone, field_type: type).map do |id|
      d = client.domains.record(zone, id)
      Rec.new(id: d.id, zone: zone, sub: d.sub_domain, type: d.field_type, target: d.target)
    end
  end
end
