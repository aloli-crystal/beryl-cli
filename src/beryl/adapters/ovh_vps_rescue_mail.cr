require "html"
require "uri"
require "../adapter"
require "../providers/ovh"
require "../i18n"

# Mot de passe root du rescue d'un VPS OVH, tiré du courriel d'OVH
# « [<service>] Redémarrage en mode rescue [<compte>] ».
#
# Le courriel ne contient pas le mot de passe, mais un lien qui l'affiche.
# beryl n'ouvre jamais ce lien : il en extrait l'identifiant du secret et
# le donne à l'API d'OVH (`POST /secret/retrieve`). Un lien forgé dans un
# courriel ne peut donc pas l'envoyer ailleurs.
class Beryl::Adapter::OvhVpsRescueMail
  # Nombre de courriels récents relus quand le VPS était déjà en rescue.
  RECENT = 50

  # Paramètres d'URL pouvant porter l'identifiant du secret.
  ID_PARAMS = %w[id secretId secret_id secret token]

  OVH_HOST = /(?:\A|\.)(?:ovh\.(?:ca|com|net)|ovhcloud\.com)\z/i
  TOKEN    = /\A[A-Za-z0-9_\-]{16,}\z/
  URL      = /https?:\/\/[^\s"'<>]+/

  @known : Set(Int64)? = nil
  @seen = Set(Int64).new

  def initialize(@provider : Beryl::Providers::Ovh, @service : String)
  end

  # Retient les courriels déjà envoyés : seul un courriel postérieur
  # comptera. À appeler avant de demander le rescue ; un droit d'API
  # manquant est ainsi signalé avant tout redémarrage.
  def remember_existing : Nil
    @known = email_ids.to_set
  end

  # Mot de passe du rescue, ou nil si le courriel n'est pas encore arrivé.
  def password : String?
    mail = find_mail
    return unless mail
    id = OvhVpsRescueMail.secret_id(mail[:body])
    unless id
      raise RescueFailed.new(I18n.t("rescue.vps.link_unknown", links: OvhVpsRescueMail.masked_links(mail[:body]).join(", ").presence || "-"))
    end
    begin
      secret = @provider.retrieve_secret(id)
    rescue OvhApi::Error
      # Message de l'API écarté : il pourrait reprendre l'identifiant.
      secret = nil
    end
    secret || raise RescueFailed.new(I18n.t("rescue.vps.secret_unavailable", service: @service))
  end

  # Identifiant du secret dans le premier lien OVH qui en porte un.
  def self.secret_id(body : String) : String?
    ovh_links(body).each do |link|
      next unless link.downcase.includes?("secret")
      id = id_from_params(link) || id_from_path(link)
      return id if id
    end
    nil
  end

  # Liens OVH du courriel, sans valeur secrète : pour le message d'erreur,
  # qui part aussi dans le journal.
  def self.masked_links(body : String) : Array(String)
    ovh_links(body).map do |link|
      link.gsub(/=[^&#]*/, "=…").gsub(/[A-Za-z0-9_\-]{16,}/, "…")
    end.uniq!
  end

  private def self.ovh_links(body : String) : Array(String)
    HTML.unescape(body).scan(URL).map(&.[0].rstrip(".,;:)]")).select do |link|
      URI.parse(link).host.try(&.matches?(OVH_HOST))
    rescue URI::Error
      false
    end
  end

  # Paramètres de la requête, ou du fragment (`…/#/secret?id=…`).
  private def self.id_from_params(link : String) : String?
    link.split('?').skip(1).each do |query|
      params = URI::Params.parse(query.split('#').first)
      ID_PARAMS.each do |name|
        value = params[name]?
        return value if value.presence
      end
    end
    nil
  end

  private def self.id_from_path(link : String) : String?
    link.split('?').first.split(/[\/#]/).reverse.find(&.matches?(TOKEN))
  end

  private def find_mail : NamedTuple(body: String, date: String, subject: String)?
    ids = email_ids
    if known = @known
      ids = ids.reject { |id| known.includes?(id) }
    else
      ids = ids.sort.last(RECENT)
    end
    mails = ids.reject { |id| @seen.includes?(id) }.compact_map do |id|
      mail = @provider.email(id)
      @seen << id
      mail if mail[:subject].includes?("[#{@service}]") && mail[:subject].downcase.includes?("rescue")
    end
    mails.max_by? { |mail| Time.parse_rfc3339(mail[:date]) }
  end

  private def email_ids : Array(Int64)
    @provider.email_ids
  rescue OvhApi::AuthenticationError
    raise RescueFailed.new(I18n.t("rescue.vps.mail_forbidden"))
  end
end
