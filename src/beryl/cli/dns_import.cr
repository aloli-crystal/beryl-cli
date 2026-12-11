require "option_parser"
require "./option_errors"
require "./dns_target"
require "../dns_zone"
require "../i18n"

module Beryl::CLI
  # `beryl dns import <zone> <fichier>` — aligne TOUTE une zone gérée par
  # beryl sur un fichier de zone (RFC 1035) : rrsets ajoutés, complétés,
  # réduits ou supprimés pour que la zone du fournisseur soit exactement
  # celle du fichier. Le SOA et les NS du sommet restent ceux du fournisseur
  # (ceux du fichier sont ignorés). Le TTL n'est pas comparé ; celui du
  # fichier accompagne les valeurs posées.
  #
  #   beryl dns export example.net > example.net.zone   # point de départ
  #   beryl dns import example.net example.net.zone     # avant/après (essai à blanc)
  #   beryl dns import example.net example.net.zone --apply
  #
  # Même chemin chez OVH et chez Gandi (rrset par rrset) : la différence est
  # exacte à l'enregistrement près, et rien d'inchangé n'est réécrit. Pour
  # recopier une zone d'un fournisseur à l'autre : `export` chez l'ancien
  # (ou zone relevée à la main), `import` chez le nouveau.
  module DnsImport
    EXIT_OK      =  0
    EXIT_USAGE   =  2
    EXIT_RUNTIME = 10

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      dry_run = true
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = I18n.t("dns.import.usage")
        p.on("-a ACCOUNT", "--account=ACCOUNT", I18n.t("dns.record.option.account")) { |v| account_hint = v }
        p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)

      unless positional.size == 2
        STDERR.puts I18n.t("dns.import.wrong_arg_count")
        return EXIT_USAGE
      end
      zone = positional[0].downcase.rchop('.')
      path = positional[1]
      unless File.file?(path)
        STDERR.puts I18n.t("dns.import.no_file", path: path)
        return EXIT_USAGE
      end
      wanted = Beryl::DnsZone.parse(File.read(path), zone)

      target = Beryl::CLI::DnsTarget.resolve(config_root, "beryl dns import", zone, account_hint)
      return EXIT_USAGE unless target
      current = target.dns.zone_records(zone)
      changes = Beryl::DnsZone.plan(current, wanted)

      STDERR.puts
      STDERR.puts I18n.t("dns.import.plan_title", zone: zone, account: target.account, provider: target.provider)
      STDERR.puts I18n.t("dns.import.kept_header")
      if changes.empty?
        STDERR.puts I18n.t("dns.import.unchanged", zone: zone, count: wanted.count { |e| Beryl::DnsZone.managed?(e) })
        return EXIT_OK
      end
      STDERR.puts "─" * 60 # i18n: format
      changes.each { |c| Beryl::CLI::DnsTarget.change_lines(c, zone).each { |l| STDERR.puts l } }
      STDERR.puts "─" * 60 # i18n: format
      added = changes.sum(&.added.size)
      removed = changes.sum(&.removed.size)
      STDERR.puts I18n.t("dns.import.summary", rrsets: changes.size, added: added, removed: removed)
      if dry_run
        STDERR.puts I18n.t("dns.import.dry_run")
        return EXIT_OK
      end

      changes.each { |c| target.dns.replace_rrset(zone, c.name, c.type, c.after, c.ttl) }
      target.dns.refresh_zone(zone)
      done = I18n.t("dns.import.done", zone: zone, added: added, removed: removed)
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl dns import")} #{done}" # i18n: format
      EXIT_OK
    rescue ex : ArgumentError
      STDERR.puts I18n.t("dns.import.error", message: ex.message)
      EXIT_USAGE
    rescue ex
      STDERR.puts I18n.t("dns.import.failed", class: ex.class, message: ex.message)
      EXIT_RUNTIME
    end
  end

  # `beryl dns export <zone>` — écrit sur la sortie standard la zone telle
  # que le fournisseur la sert, en fichier de zone relisible par
  # `beryl dns import` (SOA et NS du sommet omis : gérés par le fournisseur).
  module DnsExport
    EXIT_OK      =  0
    EXIT_USAGE   =  2
    EXIT_RUNTIME = 10

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      positional = [] of String

      parser = OptionParser.new do |p|
        p.banner = I18n.t("dns.export.usage")
        p.on("-a ACCOUNT", "--account=ACCOUNT", I18n.t("dns.record.option.account")) { |v| account_hint = v }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)

      unless positional.size == 1
        STDERR.puts I18n.t("dns.export.wrong_arg_count")
        return EXIT_USAGE
      end
      zone = positional[0].downcase.rchop('.')
      target = Beryl::CLI::DnsTarget.resolve(config_root, "beryl dns export", zone, account_hint)
      return EXIT_USAGE unless target
      entries = target.dns.zone_records(zone).map do |e|
        Beryl::DnsEntry.new(e.name.downcase, e.type, presentable(e), e.ttl)
      end
      print Beryl::DnsZone.format(entries, zone)
      EXIT_OK
    rescue ex
      STDERR.puts I18n.t("dns.export.failed", class: ex.class, message: ex.message)
      EXIT_RUNTIME
    end

    # Valeur réécrite en présentation de fichier de zone (TXT sans guillemets
    # chez OVH, nom relatif…) ; telle quelle si elle ne se valide pas.
    def self.presentable(entry : Beryl::DnsEntry) : String
      return entry.value unless Beryl::DnsZone::TYPES.includes?(entry.type)
      Beryl::DnsZone.normalize(entry.type, entry.value)
    rescue ArgumentError
      entry.value
    end
  end
end
