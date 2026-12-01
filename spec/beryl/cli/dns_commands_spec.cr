require "../../spec_helper"
require "../../../src/beryl/cli/dns_commands"

describe Beryl::CLI::DnsCommands do
  it "sous-commandes triées, toutes dans l'aide" do
    names = Beryl::CLI::DnsCommands::SUBCOMMANDS.map(&.first)
    names.should eq names.sort
    names.each { |n| Beryl::CLI::DnsCommands.usage.should contain "  #{n}" }
  end

  it "sous-commande inconnue (ex-`beryl dns <host>`) : refusée, jamais prise pour un serveur" do
    Beryl::CLI::DnsCommands.run("/nonexistent", ["ah"]).should eq Beryl::CLI::DnsCommands::EXIT_USAGE
  end
end
