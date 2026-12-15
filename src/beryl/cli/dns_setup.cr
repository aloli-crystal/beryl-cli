require "../apply/primitives/netif6"

# Aides pures du nommage d'un serveur : plan affiché (`Plan`), adresse
# IPv6 usuelle d'un bloc.
#
# La détection des adresses (`inventory:` de la fiche, sinon l'hébergeur),
# le forward et le reverse passent par les adaptateurs : voir
# `Beryl::CLI::DnsApply`.
module Beryl::CLI::DnsSetup
  # Infos d'un serveur (IPs) calculées par les flux de `scan`
  # (Scaleway, Dedibox) pour alimenter le nommage. Exposé pour
  # affichage à l'opérateur avant confirmation.
  struct Plan
    getter service_name : String
    getter fqdn : String       # ex. loulou.example.net
    getter short_name : String # ex. loulou
    getter zone : String       # ex. example.net
    getter ipv4 : String
    getter ipv6 : String?
    # Bloc IPv6 TEL QUE DÉCLARÉ par l'hébergeur (`…::/64`, ou `…::1/128` sur
    # une Kimsufi qui n'a qu'une adresse) : c'est lui le « service IP » du
    # reverse. nil → demandé à l'hébergeur.
    getter ipv6_block : String?

    def initialize(@service_name, @fqdn, @short_name, @zone, @ipv4, @ipv6, @ipv6_block : String? = nil)
    end
  end

  # À partir d'un bloc CIDR IPv6 (ex. "2001:41d0:2:6e01::/64"), déduit
  # l'adresse usable habituelle chez OVH : base + "::1". Vaut pour tout bloc
  # jusqu'au /64 : les ADV récents reçoivent un /56 ("…:6600::/56"), dont
  # l'adresse « :: » est le réseau (anycast routeur), jamais le serveur.
  def self.derive_ipv6_address(base : String, cidr : String) : String
    prefix = cidr.split('/')[1]?.try(&.to_i?)
    if prefix && prefix <= 64 && base.ends_with?("::")
      base + "1"
    else
      base
    end
  end
end
