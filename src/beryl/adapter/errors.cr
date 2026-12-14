module Beryl::Adapter
  # Ancêtre commun : une commande peut tout attraper d'une seule branche.
  class Error < Exception
  end

  # Erreur d'API de l'hébergeur, enveloppée par `Abstract#guard`. L'erreur
  # d'origine reste dans `cause`, pour le journal.
  class ApiError < Error
    getter adapter : String

    # `message` : texte d'une sous-classe ; par défaut, celui d'une erreur
    # d'API quelconque.
    def initialize(@adapter : String, detail : String?, cause : Exception? = nil, message : String? = nil)
      super(message || I18n.t("adapter.api_error", adapter: @adapter, detail: detail || "?"), cause)
    end
  end

  # L'hébergeur refuse l'appel : la clé d'API n'a pas les droits
  # nécessaires (à régénérer, cf. `beryl add-provider --regen-credentials`).
  class Forbidden < ApiError
    def initialize(adapter : String, detail : String?, cause : Exception? = nil)
      super(adapter, detail, cause, I18n.t("adapter.forbidden", adapter: adapter, detail: detail || "?"))
    end
  end

  # Identifiants absents ou refusés.
  class AuthError < Error
    def initialize(adapter : String, variable : String)
      super(I18n.t("adapter.auth_error", adapter: adapter, variable: variable))
    end
  end

  # La référence du serveur n'a pas la forme attendue par l'hébergeur
  # (ex. `dedibox.server_id` non entier).
  class InvalidRef < Error
    def initialize(adapter : String, field : String, value : String)
      super(I18n.t("adapter.bad_ref", adapter: adapter, field: "#{adapter}.#{field}", value: value))
    end
  end

  # La fiche ne donne pas la référence du serveur chez l'hébergeur.
  class MissingRef < Error
    def initialize(adapter : String, field : String, fqdn : String)
      super(I18n.t("adapter.missing_ref", adapter: adapter, field: "#{adapter}.#{field}", fqdn: fqdn))
    end
  end

  # La fiche ne déclare pas `provider:`.
  class NotDeclared < Error
    def initialize(fqdn : String)
      super(I18n.t("adapter.not_declared", fqdn: fqdn))
    end
  end

  # L'hébergeur refuse : un redémarrage du serveur est déjà en cours
  # (commande relancée trop tôt). `task` est ce redémarrage : l'attendre,
  # puis redemander.
  class Busy < Error
    getter task : Task

    def initialize(@task : Task)
      super(I18n.t("adapter.busy", adapter: @task.adapter.name, id: @task.id))
    end
  end

  # L'hébergeur ne sait pas faire ce que la fiche demande (disques d'une
  # installation…) ; le message, déjà traduit, dit pourquoi.
  class Refused < Error
  end

  # Le rescue est démarré mais on ne peut pas y entrer (mot de passe
  # introuvable, clé locale absente des clés que l'hébergeur y pose…).
  class RescueFailed < Error
  end

  # Tâche déclarée en échec par l'hébergeur.
  class TaskFailed < Error
    getter task : Task

    # `comment` : celui de l'hébergeur, cité tel quel s'il en donne un.
    def initialize(@task : Task, comment : String? = nil)
      super(comment ? I18n.t("adapter.task_failed_comment", adapter: @task.adapter.name, id: @task.id, ref: @task.ref.value, comment: comment) : I18n.t("adapter.task_failed", adapter: @task.adapter.name, id: @task.id, ref: @task.ref.value))
    end
  end

  # Tâche toujours en cours au bout du délai.
  class TaskTimeout < Error
    getter task : Task

    def initialize(@task : Task, timeout : Time::Span)
      super(I18n.t("adapter.task_timeout", adapter: @task.adapter.name, id: @task.id, minutes: timeout.total_minutes.to_i))
    end
  end

  # `provider:` nomme un adaptateur que ce build de beryl ne connaît pas.
  class UnknownAdapter < Error
    def initialize(name : String, known : Array(String))
      super(I18n.t("adapter.unknown", name: name, known: known.join(", ")))
    end
  end

  # L'hébergeur est connu, mais aucun adaptateur ne sert cette sorte de
  # machine (`kind:`).
  class UnsupportedKind < Error
    def initialize(provider : String, kind : String, fqdn : String)
      super(I18n.t("adapter.unsupported_kind", provider: provider, kind: kind, fqdn: fqdn))
    end
  end

  # Verbe absent de l'adaptateur.
  class Unsupported < Error
    getter adapter : String
    getter verb : String

    def initialize(@adapter : String, @verb : String)
      super(I18n.t("adapter.unsupported", adapter: @adapter, verb: @verb))
    end
  end
end
