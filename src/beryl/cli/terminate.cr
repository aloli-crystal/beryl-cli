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
      p.banner = "USAGE : beryl terminate <portée> [--undo] [--apply]\n" \
                 "        Arrête la facturation de serveurs OVH rendus : plus de renouvellement, serveur SUPPRIMÉ par OVH\n" \
                 "        à son échéance (rien de remboursé ; un engagement reste dû). DRY-RUN par défaut, --apply pour agir\n" \
                 "        (confirmation OUI) ; --undo rétablit le renouvellement, jusqu'à l'échéance."
      p.on("--apply", "Applique réellement (sinon : dry-run, affiche ce qui changerait)") { dry_run = false }
      p.on("--undo", "Rétablit le renouvellement (annule une résiliation pas encore échue)") { undo = true }
      p.on("-h", "--help", "Aide") { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    scope, _ = Beryl::CLI::Scope.args("terminate", positional) || return EXIT_USAGE
    unless scope
      STDERR.puts "beryl : portée non précisée. USAGE : beryl terminate <portée> [--undo] [--apply]"
      return EXIT_USAGE
    end

    root = Beryl::Config::Root.load(config_root)
    hosts = Beryl::CLI::Scope.hosts("terminate", root, scope, "aucun serveur OVH") { |h| h.provider == "ovh" && !h.ovh_service_name.nil? } || return EXIT_USAGE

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
          puts "#{h.fqdn} (#{sn})"
          puts "  #{billing_text(billing, price)}"
          action = action_text(billing, undo, today)
          puts "  → #{action[:text]}"
          todo << {h.fqdn, client, sn} if action[:change]
        rescue ex : OvhApi::Error
          STDERR.puts "#{h.fqdn} : erreur API OVH — #{ex.message}"
          code = EXIT_API_ERROR
        end
      end
    end

    if todo.empty?
      puts "\nRien à changer."
      return code
    end
    if dry_run
      puts "\n(dry-run) #{todo.size} serveur(s) à changer. Pour appliquer : beryl terminate #{scope}#{undo ? " --undo" : ""} --apply"
      return code
    end

    # 2. Résiliation : confirmation explicite, serveurs rappelés.
    unless undo
      puts
      puts "================================================================"
      puts "ATTENTION : #{todo.size} serveur(s) ne seront plus renouvelés et"
      puts "seront SUPPRIMÉS par OVH à leur échéance, données comprises :"
      todo.each { |fqdn, _, sn| puts "  - #{fqdn} (#{sn})" }
      puts "Réversible jusqu'à l'échéance : beryl terminate #{scope} --undo --apply"
      puts "================================================================"
      print "Tapez OUI ou YES en toutes lettres pour confirmer : "
      STDOUT.flush
      answer = confirm_io.gets.try(&.strip) || ""
      unless answer == "OUI" || answer == "YES"
        STDERR.puts "beryl : annulé (réponse : #{answer.inspect})"
        return EXIT_CANCELLED
      end
    end

    todo.each do |fqdn, client, sn|
      code = EXIT_API_ERROR unless change(fqdn, client, sn, undo)
    end
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  end

  # Résilie (ou rétablit, `undo`) un serveur, puis relit son état pour
  # vérifier qu'OVH a pris le changement. Vrai si c'est le cas.
  private def self.change(fqdn : String, client : OvhApi::Client, sn : String, undo : Bool) : Bool
    set_delete_at_expiration(client, sn, !undo)
    billing = read(client, sn)
    if billing.delete_at_expiration == !undo
      puts "#{fqdn} : #{done_text(billing, undo)}"
      true
    else
      STDERR.puts "#{fqdn} : ÉCHEC — OVH n'a pas pris le changement (#{billing_text(billing, nil)})"
      false
    end
  rescue ex : OvhApi::Error
    STDERR.puts "#{fqdn} : erreur API OVH — #{ex.message}"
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
    parts = ["échéance #{I18n.date(b.expiration)}"]
    parts << "engagé jusqu'au #{I18n.date(b.engaged_up_to)}" if b.engaged_up_to
    parts << "#{price} €/mois HT" if price
    parts << if b.delete_at_expiration
      "RÉSILIÉ (supprimé à l'échéance)"
    elsif b.automatic == false
      "renouvellement manuel"
    else
      "renouvellement automatique"
    end
    parts << "statut #{b.status}" if b.status && b.status != "ok"
    parts.join(", ")
  end

  # Ce que la commande ferait sur ce serveur, et s'il y a un changement. Pur.
  def self.action_text(b : Billing, undo : Bool, today : String) : {text: String, change: Bool}
    if undo
      return {text: "déjà renouvelé, rien à rétablir", change: false} unless b.delete_at_expiration
      return {text: "renouvellement rétabli (plus de suppression le #{I18n.date(b.expiration)})", change: true}
    end
    return {text: "déjà résilié, supprimé le #{I18n.date(b.expiration)}", change: false} if b.delete_at_expiration
    unless b.can_delete_at_expiration
      return {text: "REFUSÉ par OVH (canDeleteAtExpiration : false) — résiliation par le manager", change: false}
    end
    engaged = b.engaged_up_to
    note = engaged && engaged > today ? " ; engagement dû jusqu'au #{I18n.date(engaged)}" : ""
    {text: "ne serait plus renouvelé : supprimé le #{I18n.date(b.expiration)}#{note}", change: true}
  end

  # Ligne après un changement réussi. Pur.
  def self.done_text(b : Billing, undo : Bool) : String
    undo ? "renouvellement rétabli (échéance #{I18n.date(b.expiration)})" : "résilié, supprimé par OVH le #{I18n.date(b.expiration)}"
  end

  # Date du jour (AAAA-MM-JJ), comparée aux dates OVH, du même format.
  private def self.today : String
    Time.local.to_s("%F")
  end
end
