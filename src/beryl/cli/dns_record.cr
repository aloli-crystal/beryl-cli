require "option_parser"
require "./option_errors"
require "socket"
require "../config"
require "../providers"
require "./account_utils"
require "../i18n"

module Beryl::CLI
  # `beryl dns record <zone> <sous-domaine> <TYPE> <cible>` — pose (ou corrige)
  # UN enregistrement DNS quelconque dans une zone gérée par beryl, via le
  # `dns_provider` déclaré pour ce domaine et les identifiants du coffre de
  # la société propriétaire. Complète `beryl dns host` (enregistrements CANONIQUES
  # d'un host) et `beryl dns alias` (alias A/AAAA vers un host) pour tout le
  # reste : CNAME de validation ACME, TXT de vérification, MX…
  #
  #   beryl dns record example.org _acme-challenge.pkg CNAME _acme-challenge.pkg.example.net
  #   beryl dns record example.net @ TXT "v=spf1 -all"
  #
  # Idempotent (`ensure_record` : rien si l'enregistrement existe déjà avec
  # cette cible, mise à jour si la cible diffère), puis rafraîchit la zone.
  # Simulation par défaut, `--apply` pour exécuter.
  module DnsRecord
    EXIT_OK      =  0
    EXIT_USAGE   =  2
    EXIT_RUNTIME = 10

    TYPES = %w[A AAAA CNAME MX TXT]

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      dry_run = true
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = I18n.t("dns.record.usage", types: TYPES.join("|"))
        p.on("-a ACCOUNT", "--account=ACCOUNT", I18n.t("dns.record.option.account")) { |v| account_hint = v }
        p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)

      unless positional.size == 4
        STDERR.puts I18n.t("dns.record.wrong_arg_count")
        return EXIT_USAGE
      end
      zone, raw_sub, raw_type, raw_target = positional
      type = raw_type.upcase
      sub = sub_domain(raw_sub)
      target = normalize_target(type, raw_target)

      root = Beryl::Config::Root.load(config_root)
      owners = root.accounts.values.select { |a| a.domain?(zone) }
      owners = owners.select { |a| a.name == account_hint } if account_hint
      if owners.empty?
        if hint = account_hint
          STDERR.puts I18n.t("dns.record.unknown_zone_for_account", zone: zone, account: hint)
        else
          STDERR.puts I18n.t("dns.record.unknown_zone", zone: zone)
        end
        return EXIT_USAGE
      end
      if owners.size > 1
        STDERR.puts I18n.t("dns.record.ambiguous_zone", zone: zone, accounts: owners.map(&.name).join(", "))
        return EXIT_USAGE
      end
      account = owners.first
      domain = account.domain?(zone).not_nil!
      provider_name = domain.raw[YAML::Any.new("dns_provider")]?.try(&.as_s?)
      if provider_name.nil? || provider_name.empty?
        STDERR.puts I18n.t("dns.record.no_dns_provider", zone: zone, path: domain.source_path)
        return EXIT_USAGE
      end

      fqdn = sub.empty? ? zone : "#{sub}.#{zone}"
      STDERR.puts
      STDERR.puts I18n.t("dns.record.plan_title", account: account.name, provider: provider_name)
      STDERR.puts "─" * 60                                 # i18n: format
      STDERR.puts "  #{type.ljust(5)} #{fqdn} → #{target}" # i18n: format
      STDERR.puts "─" * 60                                 # i18n: format
      if dry_run
        STDERR.puts I18n.t("dns.record.dry_run")
        return EXIT_OK
      end

      provider = Beryl::Providers.find(provider_name)
      unless provider && provider.capable_of?(:dns)
        STDERR.puts I18n.t("dns.record.not_dns_provider", provider: provider_name)
        return EXIT_USAGE
      end
      root.env_file.apply_all_to_env(account.name, overwrite: true)
      dns = provider.as(Beryl::DnsProvider)
      dns.ensure_record(zone, type, sub, target)
      dns.refresh_zone(zone)
      done = I18n.t("dns.record.done", type: type, fqdn: fqdn, target: target, zone: zone)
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
      s = raw.strip
      s == "@" ? "" : s
    end

    # Valide la cible selon le type et la normalise : une cible CNAME ou MX
    # est un nom ABSOLU, d'où le point final ajouté s'il manque (sinon la
    # zone le compléterait : `x.example.net.zone.`). Lève `ArgumentError`.
    def self.normalize_target(type : String, raw : String) : String
      t = raw.strip
      raise ArgumentError.new(I18n.t("dns.record.invalid.unsupported_type", type: type, types: TYPES.join(", "))) unless TYPES.includes?(type)
      raise ArgumentError.new(I18n.t("dns.record.invalid.empty_target")) if t.empty?
      case type
      when "A"
        raise ArgumentError.new(I18n.t("dns.record.invalid.not_ipv4", target: t)) unless Socket::IPAddress.valid_v4?(t)
        t
      when "AAAA"
        raise ArgumentError.new(I18n.t("dns.record.invalid.not_ipv6", target: t)) unless Socket::IPAddress.valid_v6?(t)
        t
      when "CNAME"
        t.ends_with?('.') ? t : "#{t}."
      when "MX"
        # Format de la valeur MX : « <priorité> <serveur> ».
        parts = t.split
        unless parts.size == 2 && parts[0].to_i?
          raise ArgumentError.new(I18n.t("dns.record.invalid.mx_format"))
        end
        server = parts[1].ends_with?('.') ? parts[1] : "#{parts[1]}."
        "#{parts[0]} #{server}"
      else
        t
      end
    end
  end
end
