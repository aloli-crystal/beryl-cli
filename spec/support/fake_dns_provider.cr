# Adaptateur DNS factice, en mémoire, pour les specs de `beryl dns record`,
# `import`, `export`, `purge`, `host` : enregistré sous le nom d'un vrai
# adaptateur (`ovh`) le temps d'un test, puis le vrai est remis
# (`with_fake_dns`).
require "../../src/beryl/adapters"

class FakeDnsAdapter < Beryl::Adapter::Abstract
  include Beryl::Adapter::Dns

  getter records : Array(Beryl::DnsEntry)
  getter replaced = [] of {String, String, Array(String), Int32?}
  getter refreshed = 0

  # Pas de macro `adapter` : elle enregistrerait l'instance dès la
  # définition de la classe, à la place du vrai `ovh`.
  def initialize(@records = [] of Beryl::DnsEntry, @name = "ovh")
  end

  def name : String
    @name
  end

  def display_name : String
    "Factice"
  end

  def provider_name : String
    @name
  end

  def machine_kind : String?
    nil
  end

  def credentials : Array(Beryl::EnvVarSpec)
    [] of Beryl::EnvVarSpec
  end

  def records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
    @records.select { |e| (name.nil? || e.name == name) && (type.nil? || e.type == type) }
  end

  def refresh_zone!(zone : String) : Nil
    @refreshed += 1
  end

  def replace_rrset!(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
    @replaced << {name, type, values, ttl}
    @records.reject! { |e| e.name == name && e.type == type }
    values.each { |v| @records << Beryl::DnsEntry.new(name, type, v, ttl) }
  end
end

# Joue le bloc avec `fake` à la place de l'adaptateur de même nom (`ovh`,
# `gandi`…), puis remet le vrai.
def with_fake_dns(fake : Beryl::Adapter::Abstract, &)
  real = Beryl::Adapter.find(fake.name)
  Beryl::Adapter.register(fake)
  begin
    yield
  ensure
    real ? Beryl::Adapter.register(real) : Beryl::Adapter.unregister(fake.name)
  end
end
