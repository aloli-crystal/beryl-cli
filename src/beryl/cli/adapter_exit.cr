require "../adapter"
require "../i18n"

# Erreurs d'adaptateur d'hébergeur → message et code de sortie, communs aux
# commandes qui passent par `Beryl::Server` (rescue, boot-hd, reboot,
# bootstrap). Les codes sont ceux que ces commandes utilisaient déjà.
module Beryl::CLI::AdapterExit
  BAD_CREDS      = 4
  BAD_PROVIDER   = 5
  MISSING_CONFIG = 6
  API_ERROR      = 7
  TASK_FAILED    = 9

  # Code de sortie d'une erreur d'adaptateur. Pur.
  def self.code(ex : Beryl::Adapter::Error) : Int32
    case ex
    when Beryl::Adapter::AuthError                               then BAD_CREDS
    when Beryl::Adapter::MissingRef, Beryl::Adapter::InvalidRef  then MISSING_CONFIG
    when Beryl::Adapter::ApiError                                then API_ERROR
    when Beryl::Adapter::TaskFailed, Beryl::Adapter::TaskTimeout then TASK_FAILED
    else                                                              BAD_PROVIDER
    end
  end

  # Écrit le message sur STDERR et rend le code de sortie.
  def self.report(ex : Beryl::Adapter::Error) : Int32
    STDERR.puts I18n.t("common.error", message: ex.message)
    code(ex)
  end
end
