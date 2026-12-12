module Beryl::Adapter
  # Référence d'un serveur chez son hébergeur, telle que l'adaptateur la
  # comprend : `service_name` OVH, UUID Scaleway, entier Dedibox mis en
  # chaîne… `value` est opaque pour le reste de beryl. `zone` sert aux
  # hébergeurs qui l'exigent en plus de l'identifiant (Scaleway).
  record ServerRef, adapter : String, value : String, zone : String? = nil do
    def to_s(io : IO) : Nil
      io << adapter << ':' << value
      if z = zone
        io << " (" << z << ')'
      end
    end
  end

  # Référence d'une clé SSH du panel, telle que l'adaptateur l'attend pour
  # un rescue : label OVH, UUID Scaleway…
  record SshKeyRef, value : String

  # État d'une tâche asynchrone de l'hébergeur (rescue, reboot…), ramené à
  # quatre valeurs par l'adaptateur.
  enum TaskState
    Done
    Failed
    Pending
    Running

    def terminal? : Bool
      done? || failed?
    end
  end

  # Prix de renouvellement déclaré par l'hébergeur. `currency` : nil si
  # l'API ne la donne pas (devise du compte).
  record Price, amount : Float64, currency : String?, period_months : Int32

  # État du pare-feu amont de l'hébergeur pour une IP. `rules` : texte
  # lisible, pour l'affichage seulement.
  record FirewallState, enabled : Bool, rules : Array(String) = [] of String

  # Ce que l'hébergeur déclare d'un serveur, au format neutre. Un champ que
  # l'hébergeur ne fournit pas reste à nil : jamais de valeur inventée.
  record Inventory,
    commercial_range : String? = nil,
    datacenter : String? = nil,
    disks : Beryl::DiskInventory? = nil,
    display_name : String? = nil,
    hardware : Beryl::HardwareSpec? = nil,
    ipv4 : String? = nil,
    ipv6 : String? = nil,
    ipv6_block : String? = nil,
    ipv6_gateway : String? = nil,
    price : Price? = nil,
    rack : String? = nil

  # Tâche lancée chez l'hébergeur. `wait!` interroge l'adaptateur jusqu'à
  # un état terminal. `sleeper` est remplaçable dans les specs.
  #
  # `context` : donnée propre à l'adaptateur, opaque pour beryl (état
  # attendu, file de tâches à interroger…).
  class Task
    getter adapter : Compute
    getter context : String?
    getter id : String
    getter ref : ServerRef

    def initialize(@adapter : Compute, @id : String, @ref : ServerRef, @context : String? = nil)
    end

    # État de la tâche ; une erreur d'API devient `ApiError`.
    def state : TaskState
      a = @adapter
      a.is_a?(Abstract) ? a.guard { a.task_state(self) } : a.task_state(self)
    end

    # Attend la fin de la tâche. Lève `TaskFailed` si l'hébergeur la
    # déclare en échec, `TaskTimeout` au-delà de `timeout`. `on_state` est
    # appelé à chaque changement d'état, le premier compris (journal).
    def wait!(
      timeout : Time::Span = 15.minutes,
      interval : Time::Span = 10.seconds,
      sleeper : Proc(Time::Span, Nil) = ->(span : Time::Span) { sleep(span); nil },
      on_state : Proc(TaskState, Nil)? = nil,
    ) : self
      deadline = Time.instant + timeout
      last = nil
      loop do
        current = state
        on_state.try(&.call(current)) if current != last
        last = current
        return self if current.done?
        raise TaskFailed.new(self) if current.failed?
        raise TaskTimeout.new(self, timeout) if Time.instant >= deadline
        sleeper.call(interval)
      end
    end
  end
end
