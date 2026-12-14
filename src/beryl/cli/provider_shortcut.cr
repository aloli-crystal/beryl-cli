require "../adapters"
require "../i18n"

# Raccourci `beryl <cmd> <société>/<ID> --provider=<nom>`, partagé par
# `rescue`, `scan` et `scaleway-reinstall` : un serveur encore sans fiche,
# désigné par son identifiant chez l'hébergeur (entier Dedibox, UUID
# Scaleway…). L'adaptateur reconnaît la forme de l'identifiant
# (`ref_from_id`), complète la référence (`located` : zone Scaleway) et
# donne l'IP publique (`inventory`), qui sert de cible SSH : ni fiche ni
# reverse DNS nécessaires.
module Beryl::CLI::ProviderShortcut
  class NotFound < Exception
  end

  # Résultat d'une résolution réussie. `zone` : celle que la référence
  # exige en plus de l'identifiant (Scaleway), sinon nil.
  alias Resolved = NamedTuple(ip: String, server_id: String, zone: String?)

  # `{ip, server_id, zone}` si `host_name` a la forme d'un identifiant pour
  # `adapter` ; nil sinon (nom d'hôte ordinaire, ou hébergeur sans
  # raccourci, comme OVH dont le nom du serveur résout déjà). Lève
  # `NotFound` sans IP publique, `Adapter::Error` si l'API échoue.
  #
  # La zone est capitale chez Scaleway : sans elle, l'appel suivant
  # repartirait sur la zone par défaut et échouerait en 404 si le serveur
  # est ailleurs (constaté sur chouquette, zone pl-waw-3).
  def self.resolve(host_name : String, adapter : Beryl::Adapter::Abstract) : Resolved?
    return unless compute = adapter.as?(Beryl::Adapter::Compute)
    return unless ref = compute.ref_from_id(host_name)
    adapter.guard do
      ref = compute.located(ref)
      ip = compute.inventory(ref).ipv4 ||
           raise NotFound.new(I18n.t("provider-shortcut.no_ip", provider: adapter.display_name, id: host_name))
      {ip: ip, server_id: ref.value, zone: ref.zone}
    end
  end

  # Ligne de journal d'une résolution.
  def self.message(adapter : Beryl::Adapter::Abstract, id : String, resolved : Resolved) : String
    I18n.t("provider-shortcut.resolved", provider: adapter.name, id: id, ip: resolved[:ip], zone: resolved[:zone].try { |z| " (zone #{z})" } || "")
  end
end
