# Adaptateurs d'hébergeurs : contrat, types neutres et registre
# (adoc/provider-adapters-architecture.adoc).
module Beryl::Adapter
  # Verbes obligatoires de chaque capacité.
  COMPUTE_VERBS = %w[boot_disk! inventory reboot! rescue! server_ref ssh_keys task_state]
  DNS_VERBS     = %w[records replace_rrset!]

  # Verbes facultatifs, relevés par `Abstract#defined_verbs`.
  OPTIONAL_VERBS = %w[
    billing
    cancel_termination!
    check_rescue_key!
    edge_firewall
    edge_firewall!
    find_by_ip
    os_images
    os_install!
    os_install_plan
    os_install_progress
    pending_task
    private_network
    private_network_attach!
    private_networks
    provider_monitoring
    provider_monitoring!
    public_addresses
    rename!
    rescue_access
    reverse_dns!
    servers
    task_comment
    terminate!
  ]

  @@registry = {} of String => Abstract

  # Enregistre un adaptateur sous son nom ; un second du même nom remplace
  # le premier (specs, shard tiers qui surcharge).
  def self.register(adapter : Abstract) : Nil
    @@registry[adapter.name] = adapter
  end

  def self.find(name : String) : Abstract?
    @@registry[name]?
  end

  # Adaptateur d'une fiche : celui de `provider:` qui sert sa sorte de
  # machine (`kind:`). Un adaptateur sans sorte déclarée sert les serveurs
  # dédiés seulement : un VPS chez un hébergeur sans adaptateur VPS n'en a
  # aucun (son API de serveurs dédiés répondrait 404).
  # Ex. `provider: ovh` + `kind: vps` → `ovh_vps` ; `kind: dedicated` → `ovh`.
  def self.for_host(provider : String, kind : String) : Abstract?
    candidates = @@registry.values.select { |a| a.provider_name == provider }
    candidates.find { |a| a.machine_kind == kind } ||
      (kind == "dedicated" ? candidates.find { |a| a.machine_kind.nil? } : nil)
  end

  # Adaptateur principal d'un hébergeur (valeur de `provider:`) : celui des
  # serveurs dédiés, sinon le premier. Sert aux identifiants, partagés par
  # toutes ses variantes (`ovh`, `ovh_vps`).
  def self.for_provider(provider : String) : Abstract?
    candidates = all.select { |a| a.provider_name == provider }
    candidates.find { |a| a.machine_kind.nil? } || candidates.first?
  end

  # Capacités d'un hébergeur, toutes variantes réunies, triées.
  def self.provider_capabilities(provider : String) : Array(Symbol)
    all.select { |a| a.provider_name == provider }.flat_map(&.capabilities).uniq!.sort!
  end

  # Valeurs acceptées pour `provider:`, triées.
  def self.provider_names : Array(String)
    @@registry.values.map(&.provider_name).uniq!.sort!
  end

  # Tous les adaptateurs, triés par nom.
  def self.all : Array(Abstract)
    @@registry.values.sort_by(&.name)
  end

  def self.names : Array(String)
    @@registry.keys.sort
  end

  def self.unregister(name : String) : Nil
    @@registry.delete(name)
  end
end

require "./dns_zone"
require "./adapter/types"
require "./adapter/errors"
require "./adapter/abstract"
require "./adapter/compute"
require "./adapter/dns"
