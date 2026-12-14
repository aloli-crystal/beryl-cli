# Faux hébergeur « fakecloud » : un client d'API en mémoire et son
# adaptateur. Sert à éprouver le contrat lui-même (macros, Server, Task),
# indépendamment des vrais hébergeurs.

module FakeCloud
  class Error < Exception
  end

  class Client
    getter calls = [] of String
    property next_state : Beryl::Adapter::TaskState = Beryl::Adapter::TaskState::Done
    property fail_next = false
    # Prochaine action refusée : redémarrage déjà en cours (`Busy`).
    property busy_next = false
    # Moyen d'entrer porté par la tâche de rescue (nil : root par clé).
    property rescue_access : Beryl::Adapter::RescueAccess? = nil
    # Faux : l'état de la tâche ne prouve pas le redémarrage.
    property confirms_reboot = true

    def call(what : String) : String
      if @fail_next
        @fail_next = false
        raise Error.new("HTTP 500 sur #{what}")
      end
      @calls << what
      "task-#{@calls.size}"
    end
  end
end

class Beryl::Adapter::FakeCloud < Beryl::Adapter::Abstract
  include Beryl::Adapter::Compute

  adapter :fakecloud, "Fake Cloud"
  api_error ::FakeCloud::Error
  client(::FakeCloud::Client) { ::FakeCloud::Client.new }
  credential :token, env: "FAKECLOUD_TOKEN", help: "Jeton d'API", secret: true
  credential :region, env: "FAKECLOUD_REGION", help: "Région", optional: true
  help_url "https://console.fakecloud.example/api"
  server_ref :server_id

  def boot_disk!(ref : ServerRef) : Task
    unless_busy(ref) { task(ref, client.call("boot_disk #{ref.value}")) }
  end

  def inventory(ref : ServerRef) : Inventory
    client.call("inventory #{ref.value}")
    Inventory.new(datacenter: "par1", ipv4: "192.0.2.10")
  end

  def reboot!(ref : ServerRef, hard : Bool) : Task
    task(ref, client.call("reboot #{ref.value} hard=#{hard}"))
  end

  def rescue!(ref : ServerRef, ssh_key : SshKeyRef) : Task
    unless_busy(ref) { task(ref, client.call("rescue #{ref.value} key=#{ssh_key.value}"), access: client.rescue_access) }
  end

  def confirms_reboot? : Bool
    client.confirms_reboot
  end

  def reverse_dns!(ref : ServerRef, ip : String, fqdn : String, block : String? = nil) : Nil
    client.call("reverse #{ip} #{fqdn}")
  end

  def ssh_keys : Array(Beryl::SshKeyInfo)
    [Beryl::SshKeyInfo.new("k1", "admin", "ssh-ed25519 AAAA admin@initech.example")]
  end

  def task_state(task : Task) : TaskState
    client.next_state
  end

  private def unless_busy(ref : ServerRef, &) : Task
    if client.busy_next
      client.busy_next = false
      raise Busy.new(task(ref, "pending"))
    end
    yield
  end
end

class FakeCloudHarness < AdapterHarness
  getter fake = FakeCloud::Client.new

  def adapter : Beryl::Adapter::Abstract
    a = Beryl::Adapter::FakeCloud.new
    a.client = @fake
    a
  end

  def ref_block : String
    "fakecloud:\n  server_id: 4242\n  ssh_key_name: admin\n"
  end

  def expected_ref : String
    "4242"
  end

  def next_task_state(state : Beryl::Adapter::TaskState) : Nil
    @fake.next_state = state
  end

  def fail_next_call : Nil
    @fake.fail_next = true
  end

  def full_env : Hash(String, String)
    {"FAKECLOUD_TOKEN" => "t0k3n"}
  end
end
