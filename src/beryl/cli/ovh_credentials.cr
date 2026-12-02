require "option_parser"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "../i18n"

# Sous-commande `beryl ovh-credentials <société>[,…] [--apply]` : révoque
# chez OVH les anciennes clés (consumer keys) de beryl, toutes sauf celle du
# coffre de la société.
#
# Seules les clés de l'APPLICATION de beryl sont regardées
# (`GET /me/api/credential?applicationId=…`, l'application de la clé du
# coffre) : celles d'autres applications du compte (scripts, outils) ne sont
# jamais touchées. La clé du coffre est lue chez OVH
# (`GET /auth/currentCredential`), jamais devinée.
#
# Essai à blanc par défaut (liste ce qui serait révoqué), `--apply` pour
# révoquer (`DELETE /me/api/credential/{id}`).
module Beryl::CLI::OvhCredentials
  extend self

  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_API_ERROR = 7

  # Une clé de l'application, telle qu'OVH la décrit (dates ISO 8601 ;
  # nil : champ absent de la réponse).
  record Credential, id : Int64, status : String, creation : String?, last_use : String?, expiration : String?

  # Autres clés de l'application de `current` sur le compte, par numéro
  # croissant, avec leur détail.
  def others(client : OvhApi::Client, current : OvhApi::Endpoints::CredentialInfo) : Array(Credential)
    ids = client.call("GET", "/me/api/credential", query: {"applicationId" => current.application_id.to_s})
      .try(&.as_a?).try(&.compact_map(&.as_i64?)) || [] of Int64
    (ids - [current.credential_id]).sort.map { |id| detail(client, id) }
  end

  def detail(client : OvhApi::Client, id : Int64) : Credential
    r = client.call("GET", "/me/api/credential/#{id}")
    field = ->(name : String) { r.try(&.[name]?.try(&.as_s?)) }
    Credential.new(id, field.call("status") || "?", field.call("creation"), field.call("lastUse"), field.call("expiration"))
  end

  # « 123456 : validated, créée le 2026-10-01, dernier usage le 2026-11-30,
  # expire le 2027-10-01 ». Pur.
  def describe(c : Credential) : String
    I18n.t("ovh-credentials.line",
      id: c.id.to_s,
      status: c.status,
      creation: day(c.creation),
      last_use: c.last_use ? day(c.last_use) : I18n.t("ovh-credentials.never"),
      expiration: c.expiration ? day(c.expiration) : I18n.t("ovh-credentials.unlimited"))
  end

  # Jour d'une date ISO 8601 (`2026-10-01T…` → `2026-10-01`). Pur.
  def day(iso : String?) : String
    iso ? iso[0, 10] : "?"
  end

  def run(config_root : String, args : Array(String)) : Int32
    dry_run = true
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("ovh-credentials.usage")
      p.on("--apply", I18n.t("ovh-credentials.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, _ = Beryl::CLI::Scope.args("ovh-credentials", positional) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("ovh-credentials.missing_scope")
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    accounts = Beryl::CLI::Scope.parts(scope)
    unknown = accounts.reject { |a| root.account_names.includes?(a) }
    unless unknown.empty?
      STDERR.puts I18n.t("ovh-credentials.unknown_account", names: unknown.join(","), known: root.account_names.join(","))
      return EXIT_USAGE
    end

    code = EXIT_OK
    accounts.each do |account|
      code = EXIT_API_ERROR unless revoke_account(root, account, dry_run)
    end
    puts "\n#{I18n.t("ovh-credentials.apply_hint", scope: scope)}" if dry_run
    code
  end

  # Une société : clé du coffre gardée, les autres révoquées (ou listées en
  # essai à blanc). Faux sur erreur.
  private def revoke_account(root : Beryl::Config::Root, account : String, dry_run : Bool) : Bool
    root.env_file.apply_all_to_env(account, overwrite: true)
    client = Beryl::CLI::Credentials.ovh_client
    current = client.auth.current_credential
    puts I18n.t("ovh-credentials.kept", account: account, id: current.credential_id.to_s, application: current.application_id.to_s)
    old = others(client, current)
    if old.empty?
      puts I18n.t("ovh-credentials.none", account: account)
      return true
    end
    ok = true
    old.each do |c|
      line = describe(c)
      if dry_run
        puts I18n.t("ovh-credentials.would_revoke", line: line)
        next
      end
      begin
        client.call("DELETE", "/me/api/credential/#{c.id}")
        puts I18n.t("ovh-credentials.revoked", line: line)
      rescue ex : OvhApi::Error
        STDERR.puts I18n.t("ovh-credentials.revoke_failed", line: line, message: ex.message)
        ok = false
      end
    end
    ok
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("ovh-credentials.no_key", account: account, message: ex.message)
    false
  rescue ex : OvhApi::Error
    STDERR.puts I18n.t("ovh-credentials.api_error", account: account, message: ex.message)
    STDERR.puts I18n.t("ovh-credentials.regen_hint", account: account) if ex.message.to_s.includes?("not been granted")
    false
  end
end
