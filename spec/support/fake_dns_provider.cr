# Fournisseur DNS factice, en mémoire, pour les specs de `beryl dns record`,
# `import`, `export` : enregistré sous le nom d'un vrai fournisseur (`ovh`)
# le temps d'un test, puis le vrai est remis (`with_fake_dns`).
require "../../src/beryl/providers"

class FakeDnsProvider < Beryl::Provider
  include Beryl::DnsProvider

  getter records : Array(Beryl::DnsEntry)
  getter replaced = [] of {String, String, Array(String), Int32?}
  getter refreshed = 0

  def initialize(@records = [] of Beryl::DnsEntry, @name = "ovh")
  end

  def name : String
    @name
  end

  def display_name : String
    "Factice"
  end

  def capabilities : Array(Symbol)
    [:dns]
  end

  def available? : Bool
    true
  end

  def list_ssh_keys : Array(Beryl::SshKeyInfo)
    [] of Beryl::SshKeyInfo
  end

  def ssh_key_yaml_fragment(key_id : String) : Hash(String, String | Array(String))
    {} of String => String | Array(String)
  end

  def credentials_env_vars : Array(Beryl::EnvVarSpec)
    [] of Beryl::EnvVarSpec
  end

  def credentials_help_url : String
    ""
  end

  def ensure_record(zone : String, field_type : String, sub_domain : String, target : String) : Nil
    replace_rrset(zone, sub_domain, field_type, [target])
  end

  def refresh_zone(zone : String) : Nil
    @refreshed += 1
  end

  def set_reverse(ip : String, reverse : String, block : String? = nil) : Nil
  end

  def zone_records(zone : String, name : String? = nil, type : String? = nil) : Array(Beryl::DnsEntry)
    @records.select { |e| (name.nil? || e.name == name) && (type.nil? || e.type == type) }
  end

  def replace_rrset(zone : String, name : String, type : String, values : Array(String), ttl : Int32? = nil) : Nil
    @replaced << {name, type, values, ttl}
    @records.reject! { |e| e.name == name && e.type == type }
    values.each { |v| @records << Beryl::DnsEntry.new(name, type, v, ttl) }
  end
end

# Joue le bloc avec `fake` à la place du fournisseur `ovh`, puis remet le vrai.
def with_fake_dns(fake : FakeDnsProvider, &)
  Beryl::Providers.register(fake)
  yield
ensure
  Beryl::Providers.register(Beryl::Providers::Ovh.new)
end
