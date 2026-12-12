require "../server"

# Actions d'hébergeur des commandes (rescue, boot-hd, bootstrap) : attente
# d'une tâche, une ligne de journal par état, et reprise d'un redémarrage
# déjà en cours (`Adapter::Busy`).
#
# Délai : 15 min. Les ADV-3 OVH (EPYC 4465P, carte ASRock) mettent 6 à 9 min
# à finir leur redémarrage (constaté le 23 oct. 2026, onze serveurs lancés
# ensemble) : avec 5 min, beryl abandonnait alors que le redémarrage
# aboutissait chez l'hébergeur.
module Beryl::CLI::ServerTask
  TIMEOUT       = 15.minutes
  POLL_INTERVAL = 10.seconds

  alias Logger = Proc(String, Nil)
  alias Sleeper = Proc(Time::Span, Nil)

  DEFAULT_SLEEPER = ->(span : Time::Span) { sleep(span); nil }

  # Lance `action`. Si l'hébergeur répond qu'un redémarrage est déjà en
  # cours, attend ce redémarrage puis relance `action` une fois.
  def self.unless_busy(server : Beryl::Server, log : Logger, sleeper : Sleeper = DEFAULT_SLEEPER,
                       & : -> Beryl::Adapter::Task) : Beryl::Adapter::Task
    yield
  rescue ex : Beryl::Adapter::Busy
    log.call(I18n.t("server-task.busy", provider: server.adapter.display_name, id: ex.task.id))
    wait(server, ex.task, log, sleeper: sleeper)
    yield
  end

  # Attend la fin de `task`, une ligne par état. Lève `TaskFailed` ou
  # `TaskTimeout` (le redémarrage continue chez l'hébergeur : relancer la
  # commande reprend la tâche en cours).
  def self.wait(server : Beryl::Server, task : Beryl::Adapter::Task, log : Logger,
                timeout : Time::Span = TIMEOUT, sleeper : Sleeper = DEFAULT_SLEEPER) : Nil
    started = Time.instant
    task.wait!(timeout: timeout, interval: POLL_INTERVAL, sleeper: sleeper, on_state: ->(state : Beryl::Adapter::TaskState) {
      log.call(I18n.t("server-task.state", provider: server.adapter.display_name, id: task.id,
        state: state.to_s.downcase, seconds: (Time.instant - started).total_seconds.to_i))
    })
  end
end
