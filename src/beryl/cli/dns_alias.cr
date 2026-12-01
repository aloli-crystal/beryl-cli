require "./scope"
require "option_parser"
require "./option_errors"
require "./dns_apply"
require "./dns_setup"
require "./credentials"
require "./account_utils"
require "../config"
require "./machine_kind"
require "../i18n"

module Beryl::CLI
  # `beryl dns alias <host> --name <label>` — pose un ALIAS DNS A/AAAA pointant
  # `<label>.<zone>` vers l'IP du host, via le dns_provider de la zone. FORWARD
  # SEUL : pas de reverse PTR, pas de rename panel (≠ `beryl dns host`, qui pose le
  # record CANONIQUE du host). Un alias est un nom de service, pas l'identité du
  # host — on ne veut donc pas toucher au reverse de l'IP.
  #
  # Cas d'usage principal : FAILOVER Headscale. Après promotion d'un standby,
  # l'opérateur repointe `headscale.<zone>` vers le serveur promu :
  #
  #   beryl dns alias zstandby.example.net --name headscale
  #
  # Réduit le RTO du failover (cf. roadmap headscale + doc headscale-setup.adoc :
  # « mettre à jour le DNS headscale.example.net »). Généralement utile pour tout
  # alias de service (smtp, db, …) pointant vers un host.
  module DnsAlias
    EXIT_OK      =  0
    EXIT_USAGE   =  2
    EXIT_RUNTIME = 10

    def self.run(config_root : String, args : Array(String)) : Int32
      name_flag : String? = nil
      zone_flag : String? = nil
      account_hint : String? = nil
      domain_hint : String? = nil
      dry_run = true
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = I18n.t("dns.alias.usage")
        p.on("--name=LABEL", I18n.t("dns.alias.option.name")) { |v| name_flag = v }
        p.on("-z ZONE", "--zone=ZONE", I18n.t("dns.alias.option.zone")) { |v| zone_flag = v }
        p.on("-a ACCOUNT", "--account=ACCOUNT", I18n.t("dns.alias.option.account")) { |v| account_hint = v }
        p.on("-d DOMAIN", "--domain=DOMAIN", I18n.t("dns.alias.option.domain")) { |v| domain_hint = v }
        p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)

      # Un seul argument (Scope.args) : un argument de plus est refusé, jamais ignoré.
      return EXIT_USAGE unless Beryl::CLI::Scope.args("dns alias", positional)
      raw = positional.first?
      unless raw
        STDERR.puts I18n.t("dns.alias.missing_host")
        return EXIT_USAGE
      end
      label = name_flag
      if label.nil? || label.empty?
        STDERR.puts I18n.t("dns.alias.missing_name")
        return EXIT_USAGE
      end

      parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
      host_name = parsed[:host]
      account_hint ||= parsed[:account]
      domain_hint ||= parsed[:domain]

      root = Beryl::Config::Root.load(config_root)
      host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
      return EXIT_USAGE if Beryl::CLI::MachineKind.refuse_vps(host, "dns alias")

      zone = zone_flag || host.domain_name
      if zone.nil? || zone.empty?
        STDERR.puts I18n.t("dns.alias.no_zone")
        return EXIT_USAGE
      end
      cmd = "beryl dns alias"
      log = ->(m : String) { STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] [#{cmd}] #{m}"; nil } # i18n: format

      dns_provider_name = host.dns_provider
      if dns_provider_name.nil? || dns_provider_name.empty?
        STDERR.puts I18n.t("dns.alias.no_dns_provider", command: cmd, host: host.fqdn)
        return EXIT_USAGE
      end

      # Détection d'IP (OVH uniquement aujourd'hui) — MÊME logique que
      # DnsApply#for_host, volontairement DUPLIQUÉE ici pour ne pas modifier le
      # `beryl dns host` éprouvé en prod. À factoriser si une 3ᵉ commande la réclame.
      compute = host.provider
      unless compute == "ovh"
        STDERR.puts I18n.t("dns.alias.ip_detection_unsupported", command: cmd, provider: compute)
        return EXIT_USAGE
      end
      service = host.ovh_service_name
      if service.nil?
        STDERR.puts I18n.t("dns.alias.no_service_name", command: cmd)
        return EXIT_USAGE
      end

      if dry_run
        STDERR.puts
        STDERR.puts I18n.t("dns.alias.plan.title", label: label, zone: zone)
        STDERR.puts "─" * 60 # i18n: format
        STDERR.puts "  " + I18n.t("dns.alias.plan.record", label: label, zone: zone, host: host.fqdn, provider: dns_provider_name)
        STDERR.puts "  " + I18n.t("dns.alias.plan.ip_detection")
        STDERR.puts "  " + I18n.t("dns.alias.plan.forward_only")
        return EXIT_OK
      end

      # Crédentials du coffre de la société (OVH_*, DNS…), comme `beryl dns host`.
      host.apply_all_credentials_to_env!
      ovh = Beryl::CLI::Credentials.ovh_client
      plan = Beryl::CLI::DnsSetup.build_plan(ovh, service, label, zone)
      ipv4 = plan.ipv4
      ipv6 = plan.ipv6

      begin
        Beryl::CLI::DnsApply.forward_via_dns_provider(host, zone, label, ipv4, ipv6, log)
      rescue ex
        STDERR.puts I18n.t("dns.alias.forward_failed", command: cmd, provider: dns_provider_name, message: ex.message)
        return EXIT_RUNTIME
      end
      if ipv6
        log.call(I18n.t("dns.alias.posed_dual", label: label, zone: zone, ipv4: ipv4, ipv6: ipv6))
      else
        log.call(I18n.t("dns.alias.posed", label: label, zone: zone, ipv4: ipv4))
      end
      EXIT_OK
    rescue ex : Beryl::Config::Root::HostNotFound
      STDERR.puts I18n.t("common.error", message: ex.message)
      EXIT_USAGE
    rescue ex : Beryl::Config::Root::AmbiguousHost
      STDERR.puts I18n.t("common.error", message: ex.message)
      EXIT_USAGE
    rescue ex : Beryl::Config::Root::UnknownDomain
      STDERR.puts I18n.t("common.error", message: ex.message)
      EXIT_USAGE
    rescue ex
      STDERR.puts I18n.t("common.unexpected_error", class: ex.class, message: ex.message)
      EXIT_RUNTIME
    end
  end
end
