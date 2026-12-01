module Beryl::Config
  # Transport du vRack d'un host (`vrack.transport`) :
  #
  # * `ovh` : vRack d'OVH, interface physique (recette
  #   `vrack-interface`, commande `beryl vrack`) ;
  # * `wireguard` : réseau privé IMITÉ par un tunnel WireGuard entre les
  #   hosts du même `vrack.name` (recette `vrack-wireguard`), pour des
  #   serveurs sans vRack d'OVH (ex. GAME-1). Toutes les recettes du vRack
  #   (IP, zone DNS, bastions, Tang…) y fonctionnent à l'identique ;
  #   `vrack-interface` est écartée et `beryl vrack` n'a rien à faire.
  #
  # Champs propres à `wireguard` (bloc `vrack:` du host ou du groupe) :
  # `wireguard_public_key` (clé publique du host, affichée par la recette
  # `vrack-wireguard` au premier `sync`) et `wireguard_port` (port UDP,
  # valeur proposée 51820).
  #
  # AUCUN défaut : un host qui a un vRack (`vrack.name` ou `vrack.ip`) écrit
  # son `transport` (en général une fois, au niveau société ou domaine) ; un
  # host WireGuard, son `wireguard_port`.
  class ResolvedHost
    VRACK_TRANSPORTS = {"ovh", "wireguard"}

    class InvalidVrackTransport < Exception
    end

    # Transport du vRack, ou nil pour un host sans vRack.
    def vrack_transport : String?
      v = vrack_field("transport")
      unless v
        return unless vrack_field("name") || vrack_field("ip")
        raise InvalidVrackTransport.new(
          "#{fqdn} : `vrack.transport` manquant (#{VRACK_TRANSPORTS.join(" ou ")}) — " \
          "à écrire dans la fiche, en général une fois au niveau société ou domaine"
        )
      end
      t = v.as_s?
      unless t && VRACK_TRANSPORTS.includes?(t)
        raise InvalidVrackTransport.new(
          "#{fqdn} : `vrack.transport` vaut #{v.raw.inspect} (attendu : #{VRACK_TRANSPORTS.join(", ")})"
        )
      end
      t
    end

    def vrack_wireguard? : Bool
      vrack_transport == "wireguard"
    end

    # Clé publique WireGuard du host (`vrack.wireguard_public_key`), ou nil
    # tant qu'elle n'est pas déclarée.
    def vrack_wireguard_public_key : String?
      vrack_field("wireguard_public_key").try(&.as_s?).try(&.strip).presence
    end

    # Port UDP WireGuard du host (`vrack.wireguard_port`), obligatoire pour
    # un host WireGuard : aucun défaut (valeur proposée : 51820).
    def vrack_wireguard_port : String
      v = vrack_field("wireguard_port")
      (v.try(&.as_i64?).try(&.to_s) || v.try(&.as_s?)).presence ||
        raise InvalidVrackTransport.new("#{fqdn} : `vrack.wireguard_port` manquant (valeur proposée : 51820)")
    end
  end
end
