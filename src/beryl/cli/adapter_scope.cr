require "../config"
require "../server"
require "../adapters"

# Serveurs d'une portée, pour les commandes qui parcourent le parc par
# l'adaptateur de chaque hébergeur (`monitoring`, `terminate`…).
#
# Les adaptateurs du registre sont uniques et gardent leur client : un
# client construit avec les identifiants d'un compte servirait ensuite les
# serveurs des autres. `each_server` charge donc les identifiants de chaque
# compte, puis prend un adaptateur neuf par compte et par hébergeur.
module Beryl::CLI::AdapterScope
  alias Fresh = Proc(Beryl::Adapter::Abstract, Beryl::Adapter::Abstract)

  # Adaptateur neuf de la même classe : son client lira les identifiants
  # du compte chargé.
  FRESH = ->(adapter : Beryl::Adapter::Abstract) { adapter.class.new.as(Beryl::Adapter::Abstract) }

  # Vrai si l'hôte a un adaptateur qui sait faire `verb` et, si le verbe la
  # demande (`needs_ref`), une référence de serveur dans sa fiche. Sans
  # appel à l'API.
  def self.capable?(host : Beryl::Config::ResolvedHost, verb : String, needs_ref : Bool = true) : Bool
    server = Beryl::Server.for(host)
    server.supports?(verb) && (!needs_ref || !server.ref?.nil?)
  rescue Beryl::Adapter::Error
    false
  end

  # Référence du serveur chez son hébergeur, telle que la fiche la donne
  # (`ovh.service_name`, `scaleway.server_id`…) ; nil sans adaptateur ou
  # sans référence. Sans appel à l'API : pour l'affichage.
  def self.ref_value(host : Beryl::Config::ResolvedHost) : String?
    Beryl::Server.for(host).ref?.try(&.value)
  rescue Beryl::Adapter::Error
    nil
  end

  # Rend chaque hôte de `hosts` en `Beryl::Server`, compte par compte.
  # `fresh` remplace la construction de l'adaptateur (specs : faux client).
  def self.each_server(root : Beryl::Config::Root, hosts : Array(Beryl::Config::ResolvedHost), fresh : Fresh = FRESH, & : Beryl::Server ->) : Nil
    hosts.group_by(&.account_name).each do |account, group|
      root.env_file.apply_all_to_env(account.to_s, overwrite: true) if account
      adapters = {} of String => Beryl::Adapter::Abstract
      group.each do |host|
        registered = Beryl::Server.for(host).adapter
        adapter = adapters[registered.name] ||= fresh.call(registered)
        yield Beryl::Server.new(host, adapter)
      end
    end
  end
end
