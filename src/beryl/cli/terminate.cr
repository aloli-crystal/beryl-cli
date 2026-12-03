require "option_parser"
require "./scope"
require "./option_errors"
require "api-ovh/ovh_api"
require "../config"
require "./credentials"
require "./info"
require "../providers/ovh"
require "../i18n"

# Sous-commande `beryl terminate <portée> [--apply] [--undo]` : arrête la
# facturation de serveurs dédiés OVH rendus (anciens serveurs effacés par
# `beryl wipe`).
#
# Le serveur n'est plus renouvelé : OVH le SUPPRIME à sa date d'échéance
# (`renew.deleteAtExpiration` de `/dedicated/server/{sn}/serviceInfos`).
# Rien n'est remboursé : la période en cours, et un engagement éventuel
# (`engagedUpTo`), restent dus. Réversible jusqu'à l'échéance : `--undo`.
#
# Pas la résiliation « formelle » (`POST …/terminate`) : même effet, mais un
# courriel à jeton par serveur, à recopier dans `POST …/confirmTermination`.
#
# * sans `--apply` : état de chaque serveur (échéance, engagement, prix,
#   renouvellement) et ce qui changerait — lecture seule ;
# * `--apply` : demande de taper OUI (liste des serveurs rappelée), puis agit ;
# * `--undo --apply` : rétablit le renouvellement (sans confirmation).
#
# Portée : un serveur, une liste `a,b`, un groupe, un domaine ou une société,
# comme `beryl monitoring`. Seuls les serveurs OVH (avec `ovh.service_name`)
# sont concernés. Couvert par les droits `GET`/`PUT /dedicated/server/*` de
# la clé API (pas de régénération).
module Beryl::CLI::Terminate
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_CANCELLED = 2
  EXIT_API_ERROR = 7

  # État de facturation d'un serveur, lu dans `serviceInfos`.
  record Billing,
    expiration : String?,
    engaged_up_to : String?,
    automatic : Bool?,
    delete_at_expiration : Bool,
    can_delete_at_expiration : Bool,
    status : String?

  def self.run(config_root : String, args : Array(String), confirm_io : IO = STDIN) : Int32
    dry_run = true
    undo = false
    positional = [] of String
    parser = OptionParser.new do |p|
      p.banner = I18n.t("terminate.usage")
      p.on("--apply", I18n.t("terminate.option.apply")) { dry_run = false }
      p.on("--undo", I18n.t("terminate.option.undo")) { undo = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, _ = Beryl::CLI::Scope.args("terminate", positional) || return EXIT_USAGE
    unless scope
      STDERR.puts I18n.t("terminate.missing_scope")
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    none = I18n.t("terminate.no_ovh_server")
    hosts = Beryl::CLI::Scope.hosts("terminate", root, scope, none) { |h| h.provider == "ovh" && !h.ovh_service_name.nil? } || return EXIT_USAGE

    # 1. Lecture de l'état de chaque serveur (rien n'est modifié).
    code = EXIT_OK
    todo = [] of {String, OvhApi::Client, String}
    hosts.group_by(&.account_name).each do |account, group|
      root.env_file.apply_all_to_env(account.to_s, overwrite: true) if account
      client = Beryl::CLI::Credentials.ovh_client
      group.each do |h|
        sn = h.ovh_service_name.not_nil!
        begin
          billing = read(client, sn)
          price = Beryl::Providers::Ovh.new(client).monthly_price(sn)
          puts "#{h.fqdn} (#{sn})"                 # i18n: format
          puts "  #{billing_text(billing, price)}" # i18n: format
          action = action_text(billing, undo, today)
          puts "  → #{action[:text]}" # i18n: format
          todo << {h.fqdn, client, sn} if action[:change]
        rescue ex : OvhApi::Error
          STDERR.puts I18n.t("terminate.api_error", host: h.fqdn, message: ex.message)
          code = EXIT_API_ERROR
        end
      end
    end

    if todo.empty?
      puts "\n#{I18n.t("terminate.nothing_to_change")}"
      return code
    end
    if dry_run
      puts "\n#{I18n.t("terminate.apply_hint", count: todo.size, scope: scope, undo: undo ? " --undo" : "")}"
      return code
    end

    # 2. Résiliation : confirmation explicite, serveurs rappelés.
    unless undo
      puts
      puts "================================================================" # i18n: format
      puts I18n.t("terminate.confirm.warning", count: todo.size)
      todo.each { |fqdn, _, sn| puts "  - #{fqdn} (#{sn})" } # i18n: format
      puts I18n.t("terminate.confirm.reversible", scope: scope)
      puts "================================================================" # i18n: format
      print "#{I18n.t("terminate.confirm.prompt")} "
      STDOUT.flush
      answer = confirm_io.gets.try(&.strip) || ""
      unless answer == "OUI" || answer == "YES"
        STDERR.puts I18n.t("terminate.cancelled", answer: answer.inspect)
        return EXIT_CANCELLED
      end
    end

    todo.each do |fqdn, client, sn|
      code = EXIT_API_ERROR unless change(fqdn, client, sn, undo)
    end
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  # Résilie (ou rétablit, `undo`) un serveur, puis relit son état pour
  # vérifier qu'OVH a pris le changement. Vrai si c'est le cas.
  private def self.change(fqdn : String, client : OvhApi::Client, sn : String, undo : Bool) : Bool
    set_delete_at_expiration(client, sn, !undo)
    billing = read(client, sn)
    if billing.delete_at_expiration == !undo
      puts "#{fqdn} : #{done_text(billing, undo)}" # i18n: format
      true
    else
      STDERR.puts I18n.t("terminate.change_failed", host: fqdn, billing: billing_text(billing, nil))
      false
    end
  rescue ex : OvhApi::Error
    STDERR.puts I18n.t("terminate.api_error", host: fqdn, message: ex.message)
    false
  end

  # État de facturation du serveur `sn`.
  def self.read(client : OvhApi::Client, sn : String) : Billing
    parse(client.call("GET", "/dedicated/server/#{sn}/serviceInfos"))
  end

  # Réponse de `serviceInfos` → Billing. Pur.
  def self.parse(json : JSON::Any?) : Billing
    renew = json.try(&.["renew"]?)
    Billing.new(
      expiration: json.try(&.["expiration"]?).try(&.as_s?),
      engaged_up_to: json.try(&.["engagedUpTo"]?).try(&.as_s?),
      automatic: renew.try(&.["automatic"]?).try(&.as_bool?),
      delete_at_expiration: renew.try(&.["deleteAtExpiration"]?).try(&.as_bool?) || false,
      # Champ absent (ancienne réponse) : on laisse OVH trancher au PUT.
      can_delete_at_expiration: json.try(&.["canDeleteAtExpiration"]?).try(&.as_bool?) != false,
      status: json.try(&.["status"]?).try(&.as_s?),
    )
  end

  # Pose `renew.deleteAtExpiration` : l'objet `renew` lu est renvoyé tel
  # quel, ce seul champ changé (OVH attend l'objet entier).
  def self.set_delete_at_expiration(client : OvhApi::Client, sn : String, value : Bool) : Nil
    info = client.call("GET", "/dedicated/server/#{sn}/serviceInfos")
    renew = info.try(&.["renew"]?).try(&.as_h?).try(&.dup) || {} of String => JSON::Any
    renew["deleteAtExpiration"] = JSON::Any.new(value)
    client.call("PUT", "/dedicated/server/#{sn}/serviceInfos", body: {"renew" => renew})
  end

  # Ligne d'état d'un serveur. Pur.
  def self.billing_text(b : Billing, price : String?) : String
    parts = [I18n.t("terminate.billing.expiration", date: I18n.date(b.expiration))]
    parts << I18n.t("terminate.billing.engaged", date: I18n.date(b.engaged_up_to)) if b.engaged_up_to
    parts << I18n.t("terminate.billing.price", price: price) if price
    parts << if b.delete_at_expiration
      I18n.t("terminate.billing.terminated")
    elsif b.automatic == false
      I18n.t("terminate.billing.manual_renewal")
    else
      I18n.t("terminate.billing.automatic_renewal")
    end
    parts << I18n.t("terminate.billing.status", status: b.status) if b.status && b.status != "ok"
    parts.join(", ")
  end

  # Ce que la commande ferait sur ce serveur, et s'il y a un changement. Pur.
  def self.action_text(b : Billing, undo : Bool, today : String) : {text: String, change: Bool}
    if undo
      return {text: I18n.t("terminate.plan.already_renewed"), change: false} unless b.delete_at_expiration
      # Échéance passée : OVH refuse le PUT (HTTP 460 « This service is
      # expired », qui et ren, 3 déc. 2026) ; seul le manager renouvelle,
      # contre un nouveau paiement.
      return {text: I18n.t("terminate.plan.expired", date: I18n.date(b.expiration)), change: false} if b.status == "expired"
      return {text: I18n.t("terminate.plan.would_restore", date: I18n.date(b.expiration)), change: true}
    end
    return {text: I18n.t("terminate.plan.already_terminated", date: I18n.date(b.expiration)), change: false} if b.delete_at_expiration
    unless b.can_delete_at_expiration
      return {text: I18n.t("terminate.plan.refused"), change: false}
    end
    engaged = b.engaged_up_to
    if engaged && engaged > today
      return {
        text:   I18n.t("terminate.plan.would_terminate_engaged", date: I18n.date(b.expiration), engaged: I18n.date(engaged)),
        change: true,
      }
    end
    {text: I18n.t("terminate.plan.would_terminate", date: I18n.date(b.expiration)), change: true}
  end

  # Ligne après un changement réussi. Pur.
  def self.done_text(b : Billing, undo : Bool) : String
    undo ? I18n.t("terminate.done.restored", date: I18n.date(b.expiration)) : I18n.t("terminate.done.terminated", date: I18n.date(b.expiration))
  end

  # Date du jour (AAAA-MM-JJ), comparée aux dates OVH, du même format.
  private def self.today : String
    Time.local.to_s("%F")
  end
end
