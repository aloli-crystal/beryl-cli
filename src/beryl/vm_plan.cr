require "./config"

# Machines virtuelles : serveurs porteurs du parc, adresses libres, contrôle
# des réponses et fiche d'une VM (`beryl vm add`).
#
# Un porteur est un serveur dont la fiche déclare la recette `bhyve-host` ;
# le réseau de ses VM est celui de cette recette (`address`, `subnet`). Une
# VM nomme son porteur dans sa fiche (`bhyve.host`).
module Beryl::VmPlan
  extend self

  # Recette qui fait d'un serveur un porteur de VM.
  CARRIER_RECIPE = "bhyve-host"

  CPUS   = /\A[1-9]\d{0,2}\z/
  MEMORY = /\A[1-9]\d*[MG]\z/
  NAME   = /\A[a-z]([a-z0-9-]{0,61}[a-z0-9])?\z/
  SIZE   = /\A[1-9]\d*[GT]\z/

  # Serveur porteur et réseau de ses VM : `gateway` (adresse du porteur sur
  # le pont) et `subnet` (CIDR).
  record Carrier, host : Beryl::Config::ResolvedHost, gateway : String, subnet : String do
    def name : String
      host.short_name
    end
  end

  # Réponses retenues pour une VM.
  record Spec, name : String, carrier : String, cpus : String, memory : String, disk : String, ip : String

  # Porteurs parmi `hosts`, triés par nom.
  def carriers(hosts : Array(Beryl::Config::ResolvedHost)) : Array(Carrier)
    hosts.compact_map { |h| carrier(h) }.sort_by!(&.name)
  end

  # Porteur décrit par une fiche, ou nil si elle ne déclare pas la recette
  # avec son réseau.
  def carrier(host : Beryl::Config::ResolvedHost) : Carrier?
    recipes = host.merged[YAML::Any.new("apply_recipes")]?.try(&.as_a?) || return
    args = recipes.compact_map { |r| r.as_h?.try(&.[YAML::Any.new(CARRIER_RECIPE)]?).try(&.as_h?) }.first? || return
    gateway = args[YAML::Any.new("address")]?.try(&.as_s?).try(&.partition('/').first) || return
    subnet = args[YAML::Any.new("subnet")]?.try(&.as_s?) || return
    Carrier.new(host, gateway, subnet)
  end

  # Réponses lues dans la fiche d'une VM ; "" pour un champ absent.
  def spec(host : Beryl::Config::ResolvedHost, carrier : Carrier) : Spec
    block = host.merged[YAML::Any.new("bhyve")]?.try(&.as_h?) || {} of YAML::Any => YAML::Any
    field = ->(name : String) { block[YAML::Any.new(name)]?.try(&.raw.to_s) || "" }
    Spec.new(host.short_name, carrier.name, field.call("cpus"), field.call("memory"), field.call("disk"), field.call("ip"))
  end

  # Champs de `bhyve:` absents ou mal formés, triés. Pur.
  def spec_errors(spec : Spec, carrier : Carrier) : Array(String)
    bad = [] of String
    bad << "cpus" unless CPUS.matches?(spec.cpus)
    bad << "disk" unless SIZE.matches?(spec.disk)
    bad << "ip" unless usable_ip?(spec.ip, carrier.subnet, carrier.gateway)
    bad << "memory" unless MEMORY.matches?(spec.memory)
    bad
  end

  # Adresses déjà données aux VM de `carrier`.
  def taken(carrier : Carrier, hosts : Array(Beryl::Config::ResolvedHost)) : Array(String)
    hosts.select { |h| h.vm_carrier == carrier.host.fqdn }.compact_map(&.vm_ip)
  end

  # Première adresse libre du réseau (ni réseau, ni diffusion, ni porteur),
  # ou nil s'il est plein ou illisible. Pur.
  def free_ip(subnet : String, gateway : String, taken : Array(String)) : String?
    first, last = bounds(subnet) || return
    address = first + 1
    while address < last
      ip = to_ip(address)
      return ip unless ip == gateway || taken.includes?(ip)
      address += 1
    end
    nil
  end

  # `ip` donnable à une VM : une adresse du réseau, ni réseau, ni diffusion,
  # ni celle du porteur. Pur.
  def usable_ip?(ip : String, subnet : String, gateway : String) : Bool
    first, last = bounds(subnet) || return false
    address = to_i(ip) || return false
    first < address < last && ip != gateway
  end

  # Fiche d'une VM. `installed: false` : les commandes de flotte la sautent
  # tant que FreeBSD n'y est pas installé.
  def render(spec : Spec) : String
    <<-YAML
      # Machine virtuelle FreeBSD portée par #{spec.carrier} (bhyve), créée par `beryl vm add`.
      # Jointe en SSH par rebond sur #{spec.carrier}, à l'adresse `bhyve.ip`.

      bhyve:
        cpus: #{spec.cpus}
        disk: #{spec.disk}
        host: #{Beryl::CLI::Scan.yaml_scalar(spec.carrier)}
        ip: #{spec.ip}
        memory: #{spec.memory}

      installed: false # retiré par `beryl bootstrap`

      kind: vm

      provider: bhyve

      YAML
  end

  # Première et dernière adresses d'un réseau IPv4 (réseau et diffusion).
  private def bounds(subnet : String) : {UInt32, UInt32}?
    base, _, bits = subnet.partition('/')
    address = to_i(base) || return
    prefix = bits.to_i? || return
    return unless 8 <= prefix <= 30
    size = 1_u32 << (32 - prefix)
    first = address & ~(size - 1)
    {first, first + (size - 1)}
  end

  private def to_i(ip : String) : UInt32?
    return unless Socket::IPAddress.valid_v4?(ip)
    ip.split('.').reduce(0_u32) { |acc, part| (acc << 8) | part.to_u32 }
  end

  private def to_ip(address : UInt32) : String
    {24, 16, 8, 0}.map { |shift| (address >> shift) & 255 }.join('.')
  end
end
