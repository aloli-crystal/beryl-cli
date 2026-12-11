# Adaptateurs d'hébergeurs : contrat, types neutres et registre
# (adoc/provider-adapters-architecture.adoc).
module Beryl::Adapter
  # Verbes obligatoires de chaque capacité.
  COMPUTE_VERBS = %w[boot_disk! inventory reboot! rescue! server_ref ssh_keys task_state]
  DNS_VERBS     = %w[ensure_record!]

  # Verbes facultatifs, relevés par `Abstract#defined_verbs`.
  OPTIONAL_VERBS = %w[
    delete_record!
    edge_firewall
    edge_firewall!
    find_by_ip
    os_install!
    pending_task
    private_network_attach!
    private_networks
    provider_monitoring!
    records
    reverse_dns!
    servers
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
  # machine (`kind:`), sinon celui de `provider:` sans sorte déclarée.
  # Ex. `provider: ovh` + `kind: vps` → `ovh_vps` ; `kind: dedicated` → `ovh`.
  def self.for_host(provider : String, kind : String) : Abstract?
    candidates = @@registry.values.select { |a| a.provider_name == provider }
    candidates.find { |a| a.machine_kind == kind } || candidates.find { |a| a.machine_kind.nil? }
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

require "./adapter/types"
require "./adapter/errors"
require "./adapter/abstract"
require "./adapter/compute"
require "./adapter/dns"
