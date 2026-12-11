require "option_parser"
require "./option_errors"
require "./dns_target"
require "../dns_zone"
require "../i18n"

module Beryl::CLI
  # `beryl dns record <zone> <sous-domaine|@> <TYPE> <valeur>…` — pose,
  # complète ou retire les valeurs d'UN rrset (nom, type) dans une zone gérée
  # par beryl, via le `dns_provider` déclaré pour ce domaine et les
  # identifiants du coffre de la société propriétaire. Complète
  # `beryl dns host` (enregistrements CANONIQUES d'un host), `beryl dns alias`
  # (alias A/AAAA vers un host) et `beryl dns import` (zone entière).
  #
  #   beryl dns record example.net @ A 185.199.108.153 185.199.109.153   # ensemble exact
  #   beryl dns record example.net @ MX "10 mx2.example.net" --add       # ajoute une valeur
  #   beryl dns record example.net @ TXT "v=spf1 -all" --delete          # retire une valeur
  #   beryl dns record example.net _sip._tcp SRV "10 60 5060 sip.example.net"
  #
  # Plusieurs valeurs = plusieurs arguments (pas de virgules : un TXT ou un
  # CAA peut en contenir). Lit l'état actuel du rrset, montre l'avant/après,
  # n'écrit que la différence puis rafraîchit la zone. Simulation par défaut,
  # `--apply` pour exécuter.
  module DnsRecord
    EXIT_OK      =  0
    EXIT_USAGE   =  2
    EXIT_RUNTIME = 10

    TYPES = Beryl::DnsZone::TYPES

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      dry_run = true
      mode = Beryl::DnsZone::Mode::Set
      modes = [] of String
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = I18n.t("dns.record.usage", types: TYPES.join("|"))
        p.on("-a ACCOUNT", "--account=ACCOUNT", I18n.t("dns.record.option.account")) { |v| account_hint = v }
        p.on("--add", I18n.t("dns.record.option.add")) { mode = Beryl::DnsZone::Mode::Add; modes << "--add" }
        p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
        p.on("--delete", I18n.t("dns.record.option.delete")) { mode = Beryl::DnsZone::Mode::Delete; modes << "--delete" }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)

      if modes.size > 1
        STDERR.puts I18n.t("dns.record.exclusive_modes")
        return EXIT_USAGE
      end
      if positional.size < 4
        STDERR.puts I18n.t("dns.record.wrong_arg_count")
        return EXIT_USAGE
      end
      zone = positional[0].downcase.rchop('.')
      sub = sub_domain(positional[1])
      type = positional[2].upcase
      values = positional[3..].map { |raw| normalize_target(type, raw) }

      target = Beryl::CLI::DnsTarget.resolve(config_root, "beryl dns record", zone, account_hint)
      return EXIT_USAGE unless target

      before = target.dns.zone_records(zone, sub, type).map(&.value)
      after = Beryl::DnsZone.apply_mode(mode, type, before, values)
      change = Beryl::DnsZone::Change.new(sub, type, before, after)

      STDERR.puts
      STDERR.puts I18n.t("dns.record.plan_title", account: target.account, provider: target.provider)
      STDERR.puts "─" * 60 # i18n: format
      Beryl::CLI::DnsTarget.change_lines(change, zone).each { |l| STDERR.puts l }
      if mode.delete? && (missing = values.reject { |v| before.any? { |b| Beryl::DnsZone.same?(type, b, v) } }).present?
        missing.each { |v| STDERR.puts I18n.t("dns.record.absent", value: v) }
      end
      STDERR.puts "─" * 60 # i18n: format
      if change.added.empty? && change.removed.empty?
        STDERR.puts I18n.t("dns.record.unchanged")
        return EXIT_OK
      end
      if dry_run
        STDERR.puts I18n.t("dns.record.dry_run")
        return EXIT_OK
      end

      target.dns.replace_rrset(zone, sub, type, after)
      target.dns.refresh_zone(zone)
      fqdn = sub.empty? ? zone : "#{sub}.#{zone}"
      done = I18n.t("dns.record.done", type: type, fqdn: fqdn, added: change.added.size, removed: change.removed.size, zone: zone)
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl dns record")} #{done}" # i18n: format
      EXIT_OK
    rescue ex : ArgumentError
      STDERR.puts I18n.t("dns.record.error", message: ex.message)
      EXIT_USAGE
    rescue ex
      STDERR.puts I18n.t("dns.record.failed", class: ex.class, message: ex.message)
      EXIT_RUNTIME
    end

    # Sous-domaine relatif à la zone : `@` (ou vide) = sommet de la zone.
    def self.sub_domain(raw : String) : String
      s = raw.strip.downcase
      s == "@" ? "" : s
    end

    # Valide la cible selon le type et la normalise (cf.
    # `Beryl::DnsZone.normalize`). Lève `ArgumentError`.
    def self.normalize_target(type : String, raw : String) : String
      Beryl::DnsZone.normalize(type, raw)
    end
  end
end
