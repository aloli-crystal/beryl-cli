require "./dns"
require "./dns_alias"
require "./dns_purge"
require "./dns_record"
require "../i18n"

# Commande `beryl dns <sous-commande> …` : tout ce qui touche aux zones DNS.
#
#   beryl dns alias  <host> --name <label>       alias A/AAAA vers un host
#   beryl dns host   <host>                      enregistrements d'un host (forward + reverse + nom)
#   beryl dns purge  <portée> [--zone=a,b]       retire ceux des serveurs rendus
#   beryl dns record <zone> <sous-domaine> <TYPE> <cible>   enregistrement quelconque
#
# Remplace `beryl dns <host>`, `beryl dns-alias` et `beryl dns-record`
# (0.6.202) : une sous-commande absente ou inconnue est refusée, jamais prise
# pour un nom de serveur.
module Beryl::CLI::DnsCommands
  EXIT_USAGE = 1

  # Sous-commandes, triées : {nom, résumé} (textes dans locales/*.yml).
  def self.subcommands : Array({String, String})
    [
      {"alias", I18n.t("dns.subcommand.alias")},
      {"host", I18n.t("dns.subcommand.host")},
      {"purge", I18n.t("dns.subcommand.purge")},
      {"record", I18n.t("dns.subcommand.record")},
    ]
  end

  def self.run(config_root : String, args : Array(String)) : Int32
    sub = args.first?
    rest = args.size > 1 ? args[1..] : [] of String
    case sub
    when "alias"  then Beryl::CLI::DnsAlias.run(config_root, rest)
    when "host"   then Beryl::CLI::Dns.run(config_root, rest)
    when "purge"  then Beryl::CLI::DnsPurge.run(config_root, rest)
    when "record" then Beryl::CLI::DnsRecord.run(config_root, rest)
    when nil, "-h", "--help", "help"
      puts usage
      0
    else
      STDERR.puts I18n.t("dns.unknown_subcommand", sub: sub, list: subcommands.map(&.first).join(", "))
      STDERR.puts "            " + I18n.t("dns.unknown_subcommand_former_host", sub: sub) unless sub.starts_with?('-')
      EXIT_USAGE
    end
  end

  # Aide de la commande. Pur.
  def self.usage : String
    String.build do |s|
      s << I18n.t("dns.usage.line") << "\n\n"
      subcommands.each { |name, desc| s << "  " << name.ljust(8) << desc << "\n" }
      s << "\n" << I18n.t("dns.usage.subcommand_help")
    end
  end
end
