require "../../spec_helper"
require "../../../src/beryl/cli/dns_setup"

describe Beryl::CLI::DnsSetup do
  describe ".derive_ipv6_address" do
    it "bloc /64 ou /56 en `::` → `::1` (jamais l'adresse réseau)" do
      Beryl::CLI::DnsSetup.derive_ipv6_address("2001:41d0:2:6e01::", "2001:41d0:2:6e01::/64").should eq("2001:41d0:2:6e01::1")
      Beryl::CLI::DnsSetup.derive_ipv6_address("2001:41d0:408:6600::", "2001:41d0:408:6600::/56").should eq("2001:41d0:408:6600::1")
    end

    it "adresse précise (/128) ou déjà complète : inchangée" do
      Beryl::CLI::DnsSetup.derive_ipv6_address("2001:41d0:2:6e01::5", "2001:41d0:2:6e01::5/128").should eq("2001:41d0:2:6e01::5")
    end
  end
end
