require "../config"
require "../zone"
require "../adapters"
require "../dns_zone"
require "../i18n"

module Beryl::CLI
  # Zone gérée par beryl → société qui la déclare et fournisseur DNS
  # (`dns_provider` du domaine), identifiants du coffre de la société
  # chargés. Partagé par `beryl dns record`, `import` et `export`.
  module DnsTarget
    # `zone` : la zone, servie par l'adaptateur de `dns_provider:`.
    record Target, account : String, provider : String, zone : Beryl::Zone

    # Rend la cible, ou nil après avoir affiché pourquoi (erreur d'usage :
    # zone inconnue ou ambiguë, pas de `dns_provider`, fournisseur sans DNS).
    def self.resolve(config_root : String, command : String, zone : String, account_hint : String?) : Target?
      root = Beryl::Config::Root.load(config_root)
      owners = root.accounts.values.select { |a| a.domain?(zone) }
      owners = owners.select { |a| a.name == account_hint } if account_hint
      if owners.empty?
        if hint = account_hint
          STDERR.puts I18n.t("dns.target.unknown_zone_for_account", command: command, zone: zone, account: hint)
        else
          STDERR.puts I18n.t("dns.target.unknown_zone", command: command, zone: zone)
        end
        return
      end
      if owners.size > 1
        STDERR.puts I18n.t("dns.target.ambiguous_zone", command: command, zone: zone, accounts: owners.map(&.name).join(", "))
        return
      end
      account = owners.first
      domain = account.domain?(zone).not_nil!
      provider_name = domain.raw[YAML::Any.new("dns_provider")]?.try(&.as_s?)
      if provider_name.nil? || provider_name.empty?
        STDERR.puts I18n.t("dns.target.no_dns_provider", command: command, zone: zone, path: domain.source_path)
        return
      end
      adapter = Beryl::Adapter.find(provider_name)
      unless adapter && adapter.supports?("records")
        STDERR.puts I18n.t("dns.target.not_dns_provider", command: command, provider: provider_name)
        return
      end
      root.env_file.apply_all_to_env(account.name, overwrite: true)
      Target.new(account.name, provider_name, Beryl::Zone.new(zone, adapter))
    end

    # Lignes d'un changement de rrset, une par valeur : `=` gardée,
    # `+` ajoutée, `-` retirée. Pur.
    def self.change_lines(change : Beryl::DnsZone::Change, zone : String) : Array(String)
      fqdn = change.name.empty? ? zone : "#{change.name}.#{zone}"
      head = "#{change.type.ljust(5)} #{fqdn}" # i18n: format
      change.kept.map { |v| "  = #{head}  #{v}" } +
        change.removed.map { |v| "  - #{head}  #{v}" } +
        change.added.map { |v| "  + #{head}  #{v}" } # i18n: format
    end
  end
end
