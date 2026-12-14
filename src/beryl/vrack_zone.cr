require "./config"
require "./i18n"

# DNS interne du vRack, lu dans les fiches (SEULE source de vérité, comme le
# plan d'adressage) : chaque host qui a une IP vRack y a un nom
# `<court>.<zone>` (zone `vrack.zone` du merge, `vrack.internal` par défaut,
# domaine réservé à l'usage privé). Les bastions du vRack (`vrack.bastion:
# true`) servent la zone (recette `unbound-vrack`) ; chaque host l'interroge
# par son résolveur local (recette `vrack-resolver`).
#
# `beryl sync` en fait des variables built-in (`vrack_zone`,
# `vrack_local_data`, `vrack_stub_addrs`, `vrack_reverse_zone`) : la zone est
# écrite PAR la recette, à chaque apply, sans étape à part.
module Beryl::VrackZone
  extend self

  DEFAULT_ZONE = "vrack.internal"

  # Nom de SERVICE des bastions : un A par bastion (`bastions.<zone>`), sans
  # PTR (l'inverse reste le nom du host). Les clients des services communs
  # (cache de paquets, clamd, sources des ports) le visent : unbound répond
  # dans un ordre tournant et le client passe au suivant si l'un ne répond
  # pas (bastion verrouillé).
  BASTIONS_NAME = "bastions"

  # Alias vRack refusé (format, nom réservé ou déjà pris).
  class InvalidAlias < Exception
  end

  # `aliases` : noms de service du host (`vrack.aliases`), publiés en A sans
  # PTR — l'inverse reste son nom.
  record Peer, name : String, ip : String, bastion : Bool, aliases : Array(String) = [] of String

  ALIAS_FORMAT = /\A[a-z0-9]([a-z0-9-]*[a-z0-9])?\z/

  # Hosts du même vRack (`vrack.name`) qui ont une IP vRack, triés par nom.
  # Pendant une rotation (`beryl vrack`, liste d'IP), l'adresse active. Pur.
  def peers(hosts : Array(Beryl::Config::ResolvedHost), vrack : String?) : Array(Peer)
    hosts.compact_map do |h|
      next unless h.vrack_name == vrack
      next unless ip = h.vrack_ip
      Peer.new(h.short_name, ip, h.bastion?, h.vrack_aliases)
    end.uniq(&.name).sort_by(&.name)
  end

  # Alias des pairs, vérifiés : format d'étiquette DNS, jamais `bastions`,
  # jamais le nom ni l'alias d'un AUTRE host (deux A différents pour un même
  # nom feraient un tourniquet involontaire). L'alias égal au nom du host
  # lui-même est ignoré : on peut le déclarer AVANT de renommer le host, le
  # nom de service ne disparaît pas au renommage. Lève `InvalidAlias` (tous
  # les problèmes d'un coup). Pur.
  def check_aliases!(peers : Array(Peer)) : Nil
    owners = peers.to_h { |p| {p.name, p.name} }
    errors = [] of String
    peers.each do |p|
      p.aliases.each do |a|
        next if a == p.name
        if !a.matches?(ALIAS_FORMAT)
          errors << I18n.t("vrack.alias.invalid", host: p.name, alias: a)
        elsif a == BASTIONS_NAME
          errors << I18n.t("vrack.alias.reserved", host: p.name, alias: a)
        elsif (owner = owners[a]?) && owner != p.name
          errors << I18n.t("vrack.alias.conflict", host: p.name, alias: a, owner: owner)
        else
          owners[a] = p.name
        end
      end
    end
    raise InvalidAlias.new(errors.join("\n")) unless errors.empty? # i18n: messages déjà traduits
  end

  # `local-data` unbound (A + PTR) de la zone, puis les alias des hosts (A
  # seul, triés) et le nom de service des bastions (`BASTIONS_NAME`). Pur.
  def local_data(peers : Array(Peer), zone : String) : String
    String.build do |io|
      peers.each do |p|
        fqdn = "#{p.name}.#{zone}"
        io << "    local-data: \"#{fqdn}. IN A #{p.ip}\"\n"
        io << "    local-data-ptr: \"#{p.ip} #{fqdn}.\"\n"
      end
      peers.flat_map { |p| (p.aliases - [p.name]).map { |a| {a, p.ip} } }.sort.each do |a, ip|
        io << "    local-data: \"#{a}.#{zone}. IN A #{ip}\"\n"
      end
      peers.select(&.bastion).each do |p|
        io << "    local-data: \"#{BASTIONS_NAME}.#{zone}. IN A #{p.ip}\"\n"
      end
    end.rstrip("\n")
  end

  # `stub-addr` des bastions (serveurs de la zone), un par ligne. Pur.
  def stub_addrs(peers : Array(Peer)) : String
    peers.select(&.bastion).map { |p| "    stub-addr: #{p.ip}" }.join("\n")
  end

  # Zone inverse d'un réseau découpé à l'octet (`/8`, `/16`, `/24`), sinon nil.
  # Ex. `192.168.42.0/24` → `42.168.192.in-addr.arpa`. Pur.
  def reverse_zone(cidr : String?) : String?
    return unless cidr
    base, _, bits = cidr.partition('/')
    octets = base.split('.')
    n = bits.to_i?
    return unless octets.size == 4 && n && {8, 16, 24}.includes?(n)
    "#{octets.first(n // 8).reverse.join('.')}.in-addr.arpa"
  end
end
