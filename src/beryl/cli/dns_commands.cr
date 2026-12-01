require "./dns"
require "./dns_alias"
require "./dns_purge"
require "./dns_record"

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

  # Sous-commandes, triées : {nom, résumé}.
  SUBCOMMANDS = [
    {"alias", "Pose un alias A/AAAA <label>.<zone> → IP d'un host (forward seul ; ex. failover headscale)"},
    {"host", "Pose les enregistrements d'un host (forward + reverse + nom chez l'hébergeur)"},
    {"purge", "Supprime les A/AAAA/CNAME des serveurs rendus (inverse de host) — DRY-RUN par défaut"},
    {"record", "Pose un enregistrement quelconque (A, AAAA, CNAME, MX, TXT) dans une zone gérée"},
  ]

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
      STDERR.puts "beryl dns : sous-commande inconnue « #{sub} » (#{SUBCOMMANDS.map(&.first).join(", ")})."
      STDERR.puts "            Ex-`beryl dns <host>` : `beryl dns host #{sub}`." unless sub.starts_with?('-')
      EXIT_USAGE
    end
  end

  # Aide de la commande. Pur.
  def self.usage : String
    String.build do |s|
      s << "USAGE : beryl dns <sous-commande> [arguments] [--apply]\n\n"
      SUBCOMMANDS.each { |name, desc| s << "  " << name.ljust(8) << desc << "\n" }
      s << "\nAide d'une sous-commande : beryl dns <sous-commande> --help"
    end
  end
end
