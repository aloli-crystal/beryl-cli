module Beryl::Adapter
  # Capacité « zone DNS ». Choisie par `dns_provider:` (ADR-014), qui peut
  # différer de l'hébergeur des serveurs.
  #
  # L'unité de travail est le RRSET, comme dans `Beryl::DnsZone` : toutes
  # les valeurs d'un couple (nom, type). Gandi LiveDNS raisonne ainsi
  # nativement ; chez OVH, un rrset est l'ensemble des enregistrements
  # (subDomain, fieldType). Comparer, valider, lire ou écrire un fichier de
  # zone reste dans `DnsZone` (pur) : l'adaptateur ne fait que lire et
  # remplacer.
  module Dns
    # Enregistrements de la zone, filtrés par nom ("" = sommet) et/ou type
    # si donnés. Valeurs telles que l'hébergeur les rend (comparaison :
    # `Beryl::DnsZone.same?`).
    abstract def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)

    # Remplace le rrset (nom, type) par EXACTEMENT `values` (vide = rrset
    # supprimé), sans toucher aux valeurs déjà en place qui y figurent.
    # `ttl` nil = TTL par défaut. Rafraîchir la zone ensuite.
    abstract def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil

    # Propage la zone ; sans effet chez qui n'en a pas besoin.
    def refresh_zone!(zone : String) : Nil
    end
  end
end
