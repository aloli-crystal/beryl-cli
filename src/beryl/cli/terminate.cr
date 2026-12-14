require "option_parser"
require "./scope"
require "./option_errors"
require "../config"
require "./adapter_scope"
require "./credentials"
require "./info"
require "../i18n"

# Sous-commande `beryl terminate <portée> [--apply] [--undo]` : arrête la
# facturation de serveurs rendus (anciens serveurs effacés par `beryl wipe`).
#
# Le serveur n'est plus renouvelé : l'hébergeur le SUPPRIME à son échéance.
# Rien n'est remboursé : la période en cours, et un engagement éventuel,
# restent dus. Réversible jusqu'à l'échéance : `--undo`.
#
# * sans `--apply` : état de chaque serveur (échéance, engagement, prix,
#   renouvellement) et ce qui changerait — lecture seule ;
# * `--apply` : demande de taper OUI (liste des serveurs rappelée), puis agit ;
# * `--undo --apply` : rétablit le renouvellement (sans confirmation).
#
# Portée : un serveur, une liste `a,b`, un groupe, un domaine ou une société,
# comme `beryl monitoring`. Seuls les serveurs dont l'adaptateur sait
# résilier (`billing`, `terminate!`) sont concernés.
module Beryl::CLI::Terminate
  EXIT_OK        = 0
  EXIT_USAGE     = 1
  EXIT_CANCELLED = 2
  EXIT_API_ERROR = 7

  def self.run(config_root : String, args : Array(String), confirm_io : IO = STDIN,
               fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH) : Int32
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
    hosts = Beryl::CLI::Scope.hosts("terminate", root, scope, I18n.t("terminate.out_of_scope")) { |h| Beryl::CLI::AdapterScope.capable?(h, "terminate!") } || return EXIT_USAGE

    # 1. Lecture de l'état de chaque serveur (rien n'est modifié).
    code = EXIT_OK
    todo = [] of Beryl::Server
    Beryl::CLI::AdapterScope.each_server(root, hosts, fresh) do |server|
      billing = server.billing
      provider = server.adapter.display_name
      puts "#{server.fqdn} (#{server.ref.value})" # i18n: format
      puts "  #{billing_text(billing)}"           # i18n: format
      action = action_text(billing, undo, today, provider)
      puts "  → #{action[:text]}" # i18n: format
      todo << server if action[:change]
    rescue ex : Beryl::Adapter::Error
      STDERR.puts I18n.t("terminate.api_error", host: server.fqdn, message: ex.message)
      code = EXIT_API_ERROR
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
      todo.each { |s| puts "  - #{s.fqdn} (#{s.ref.value}, #{s.adapter.display_name})" } # i18n: format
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

    todo.each do |server|
      code = EXIT_API_ERROR unless change(server, undo)
    end
    code
  rescue ex : Beryl::CLI::Credentials::MissingCredentials
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  end

  # Résilie (ou rétablit, `undo`) un serveur, puis relit son état pour
  # vérifier que l'hébergeur a pris le changement. Vrai si c'est le cas.
  private def self.change(server : Beryl::Server, undo : Bool) : Bool
    undo ? server.cancel_termination! : server.terminate!
    billing = server.billing
    provider = server.adapter.display_name
    if billing.terminating == !undo
      puts "#{server.fqdn} : #{done_text(billing, undo, provider)}" # i18n: format
      true
    else
      STDERR.puts I18n.t("terminate.change_failed", host: server.fqdn, provider: provider, billing: billing_text(billing))
      false
    end
  rescue ex : Beryl::Adapter::Error
    STDERR.puts I18n.t("terminate.api_error", host: server.fqdn, message: ex.message)
    false
  end

  # Ligne d'état d'un serveur. Pur.
  def self.billing_text(b : Beryl::Adapter::Billing) : String
    parts = [I18n.t("terminate.billing.expiration", date: I18n.date(b.expiration))]
    parts << I18n.t("terminate.billing.engaged", date: I18n.date(b.engaged_up_to)) if b.engaged_up_to
    if price = b.price
      parts << I18n.t("terminate.billing.price", price: price_text(price))
    end
    parts << if b.terminating
      I18n.t("terminate.billing.terminated")
    elsif b.automatic_renewal == false
      I18n.t("terminate.billing.manual_renewal")
    else
      I18n.t("terminate.billing.automatic_renewal")
    end
    parts << I18n.t("terminate.billing.status", status: b.status) if b.status
    parts.join(", ")
  end

  # Ce que la commande ferait sur ce serveur, et s'il y a un changement. Pur.
  def self.action_text(b : Beryl::Adapter::Billing, undo : Bool, today : String, provider : String) : {text: String, change: Bool}
    if undo
      return {text: I18n.t("terminate.plan.already_renewed"), change: false} unless b.terminating
      return {text: I18n.t("terminate.plan.expired", date: I18n.date(b.expiration), provider: provider), change: false} if b.expired
      return {text: I18n.t("terminate.plan.would_restore", date: I18n.date(b.expiration)), change: true}
    end
    return {text: I18n.t("terminate.plan.already_terminated", date: I18n.date(b.expiration)), change: false} if b.terminating
    unless b.can_terminate
      return {text: I18n.t("terminate.plan.refused", provider: provider), change: false}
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
  def self.done_text(b : Beryl::Adapter::Billing, undo : Bool, provider : String) : String
    if undo
      I18n.t("terminate.done.restored", date: I18n.date(b.expiration))
    else
      I18n.t("terminate.done.terminated", date: I18n.date(b.expiration), provider: provider)
    end
  end

  # Prix tel que facturé, « par mois » quand la période est d'un mois. Pur.
  def self.price_text(price : Beryl::Adapter::Price) : String
    price.period_months > 1 ? price.to_s : I18n.t("terminate.billing.per_month", price: price.to_s)
  end

  # Date du jour (AAAA-MM-JJ), comparée aux dates de l'hébergeur, du même
  # format.
  private def self.today : String
    Time.local.to_s("%F")
  end
end
