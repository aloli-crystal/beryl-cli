require "./config"

# vRack IMITÉ par WireGuard (`vrack.transport: wireguard`), lu dans les
# fiches comme la zone DNS (`Beryl::VrackZone`) : chaque host du même
# `vrack.name` est un pair des autres (maillage complet). Adresse dans le
# tunnel = son IP vRack ; joint par son IP publique (`inventory.ipv4`) et son port
# (`vrack.wireguard_port`) ; clé publique déclarée dans
# `vrack.wireguard_public_key`.
#
# `beryl sync` en fait des variables built-in (`vrack_wireguard_peers`,
# `vrack_wireguard_peer_ips`, `vrack_wireguard_port`) pour la recette
# `vrack-wireguard`.
module Beryl::VrackWireguard
  extend self

  # Garde au démarrage : NAT ou pare-feu entre les pairs ne ferment pas le
  # tunnel inactif (le Tang doit répondre au premier essai après un reboot).
  KEEPALIVE = 25

  # Adresse pf qui ne laisse rien passer (aucun pair connu) : la règle reste
  # syntaxiquement valide.
  NO_PEER = "127.0.0.1"

  record Member, name : String, ip : String, public_ip : String?, public_key : String?, port : String

  # Hosts WireGuard du même vRack qui ont une IP vRack, triés par nom. Pur
  # vis-à-vis du réseau (lit les fiches seulement).
  def members(hosts : Array(Beryl::Config::ResolvedHost), vrack : String?) : Array(Member)
    hosts.compact_map do |h|
      next unless h.vrack_name == vrack && h.vrack_wireguard?
      next unless ip = h.vrack_ip
      Member.new(h.short_name, ip, h.inventory.ipv4, h.vrack_wireguard_public_key, h.vrack_wireguard_port)
    end.uniq(&.name).sort_by(&.name)
  end

  # Blocs `[Peer]` (format wg-quick) des AUTRES membres, ceux dont la clé
  # publique et l'IP publique sont connues. Vide si aucun. Pur.
  def peers_conf(members : Array(Member), self_name : String) : String
    members.compact_map do |m|
      next if m.name == self_name
      next unless (key = m.public_key) && (pub = m.public_ip)
      <<-PEER
        # #{m.name}
        [Peer]
        PublicKey = #{key}
        AllowedIPs = #{m.ip}/32
        Endpoint = #{pub}:#{m.port}
        PersistentKeepalive = #{KEEPALIVE}
        PEER
    end.join("\n\n")
  end

  # IP publiques des autres membres, en liste pf (`{ a b }`), ou `NO_PEER`.
  # Pur.
  def peer_ips(members : Array(Member), self_name : String) : String
    ips = members.reject { |m| m.name == self_name }.compact_map(&.public_ip).uniq
    ips.empty? ? NO_PEER : "{ #{ips.join(' ')} }"
  end

  # Membres sans clé publique déclarée (hors soi) : leur tunnel ne montera
  # qu'après déclaration. Pur.
  def missing_keys(members : Array(Member), self_name : String) : Array(String)
    members.reject { |m| m.name == self_name || m.public_key }.map(&.name)
  end

  # Longueur de préfixe d'un réseau CIDR (`10.42.0.0/24` → `24`), ou nil.
  def prefix_length(cidr : String?) : String?
    return unless cidr
    bits = cidr.partition('/')[2].to_i?
    bits.to_s if bits && (0..32).includes?(bits)
  end
end
