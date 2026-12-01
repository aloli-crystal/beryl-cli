require "option_parser"
require "./scope"
require "./option_errors"
require "../apply"
require "../build_report"
require "../i18n"
require "../bench_report"
require "./account_utils"
require "./ssh_probe"

# `beryl build-status <hôte>` — état LISIBLE des builds de paquets d'un
# builder poudriere géré par la primitive `poudriere-build` : en cours /
# succès / échec / jamais construit, compteurs, paquets en construction,
# ÉCHECS en tête (avec le journal poudriere de chaque paquet), paquets
# construits triés par durée, dernier build réussi et commits des overlays.
#
# LECTURE SEULE, une connexion SSH par lecture : un script composé
# (`Beryl::BuildReport.remote_script`) rassemble dates des fichiers,
# `.overlays`, lignes utiles du journal et `poudriere status`. Escalade sudo
# comme `apply` (les fichiers du dépôt appartiennent à root).
#
# Remplace la commande tapée à la main :
#
#     ssh admin@pkg.example.net sudo sh -c "'cd /usr/local/poudriere/data/packages && ls -l .beryl-build-15.*; …'"
#
# `--bench` : bancs d'essai poudriere (primitive `poudriere-testport`,
# recette poudriere-bench) au lieu des builds de production : passage en
# cours, builds poudriere du banc, résultats par branche ; code 1 si un
# banc au repos a des échecs dans son dernier résumé.
#
# Codes de sortie : 0 succès / en cours / jamais construit, 1 dernier build
# en échec, 2 SSH ou usage.
module Beryl::CLI::BuildStatus
  EXIT_OK     = 0
  EXIT_FAILED = 1
  EXIT_USAGE  = 2

  # Intervalle de rafraîchissement de `--follow`.
  FOLLOW_INTERVAL = 30.seconds

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    major : String? = nil
    pkgdir = Beryl::Apply::PoudriereBuild::DEFAULT_PKGDIR
    all = false
    bench = false
    follow = false
    json = false
    sort = "duration"
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("build-status.usage")
      p.on("--major=N", I18n.t("build-status.option.major")) { |v| major = v }
      p.on("--all", I18n.t("build-status.option.all", top: Beryl::BuildReport::TOP)) { all = true }
      p.on("--sort=ORDRE", I18n.t("build-status.option.sort")) { |v| sort = v }
      p.on("--bench", I18n.t("build-status.option.bench")) { bench = true }
      p.on("--follow", I18n.t("build-status.option.follow", follow_interval: FOLLOW_INTERVAL.total_seconds.to_i)) { follow = true }
      p.on("--json", I18n.t("build-status.option.json")) { json = true }
      p.on("--pkgdir=DIR", I18n.t("build-status.option.pkgdir", default_pkgdir: Beryl::Apply::PoudriereBuild::DEFAULT_PKGDIR)) { |v| pkgdir = v }
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("build-status", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts I18n.t("build-status.missing_host")
      return EXIT_USAGE
    end
    if (m = major) && !m.matches?(/\A\d+\z/)
      STDERR.puts I18n.t("build-status.major_invalid", value: m.inspect)
      return EXIT_USAGE
    end
    unless {"duration", "name"}.includes?(sort)
      STDERR.puts I18n.t("build-status.sort_invalid", value: sort.inspect)
      return EXIT_USAGE
    end

    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]
    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(parsed[:host], account_hint: account_hint, domain_hint: domain_hint)
    log I18n.t("build-status.reading", target: Beryl.format_ssh_target(host))

    user, probe = Beryl::CLI::SshProbe.reachable(host, "echo ok")
    unless user
      STDERR.puts I18n.t("build-status.unreachable", host: host.fqdn, users: host.connect_users.join(", "),
        error: Beryl::CLI::SshProbe.compact_error(probe.stderr, probe.exit_code))
      return EXIT_USAGE
    end
    # Peu d’ppels par lecture, et `--follow` laisse la session muette entre
    # deux lectures : un ssh par commande suffit.
    shell = Beryl::Apply.root_shell(host.connection(user), user, persistent: false)

    return follow_bench(shell, host.fqdn, follow, json, all, sort) if bench

    loop do
      # --json --follow : progression en texte sur stderr, JSON final seul sur stdout.
      code, reports = show(shell, host.fqdn, pkgdir, major, all, sort, json && !follow, json && follow ? STDERR : STDOUT)
      return code if code == EXIT_USAGE
      unless follow && reports.any?(&.running?)
        puts Beryl::BuildReport.to_json(host.fqdn, pkgdir, reports) if json && follow
        return code
      end
      log I18n.t("build-status.follow_wait", seconds: FOLLOW_INTERVAL.total_seconds.to_i)
      sleep FOLLOW_INTERVAL
    end
  rescue ex : OptionParser::Exception
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost | Beryl::Config::Root::UnknownDomain
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : SSH::CommandFailed
    STDERR.puts I18n.t("build-status.ssh_failed", message: ex.message)
    EXIT_USAGE
  rescue ex
    STDERR.puts I18n.t("common.unexpected_error", class: ex.class, message: ex.message)
    EXIT_USAGE
  end

  # Une lecture + affichage (texte, ou JSON si `json`). Renvoie le code de
  # sortie et les rapports (pour `--follow`). Testable avec un `FakeShell`.
  def self.show(shell : Beryl::Apply::Shell, label : String, pkgdir : String, major : String?,
                all : Bool, sort : String, json : Bool, io : IO) : {Int32, Array(Beryl::BuildReport::Report)}
    res = shell.exec(Beryl::BuildReport.remote_script(pkgdir, major), raise_on_error: false)
    remote = Beryl::BuildReport.parse_remote(res.stdout)
    if !res.success? && res.stdout.strip.empty?
      STDERR.puts I18n.t("build-status.read_failed", host: label, code: res.exit_code,
        message: res.stderr.strip.lines.first? || I18n.t("build-status.no_message"))
      return {EXIT_USAGE, [] of Beryl::BuildReport::Report}
    end
    if remote.pkgdir_missing
      STDERR.puts I18n.t("build-status.pkgdir_missing", pkgdir: pkgdir, host: label)
      return {EXIT_USAGE, [] of Beryl::BuildReport::Report}
    end
    reports = Beryl::BuildReport.reports(remote, major, pkgdir)
    if json
      io.puts Beryl::BuildReport.to_json(label, pkgdir, reports)
    else
      io.print Beryl::BuildReport.render(label, pkgdir, reports, all, sort)
    end
    {Beryl::BuildReport.exit_code(reports), reports}
  end

  # `--bench` : lecture répétée tant qu'un passage tourne (si `follow`).
  private def self.follow_bench(shell : Beryl::Apply::Shell, label : String, follow : Bool, json : Bool,
                                all : Bool, sort : String) : Int32
    loop do
      code, benches = show_bench(shell, label, json && !follow, json && follow ? STDERR : STDOUT, all, sort)
      return code if code == EXIT_USAGE
      unless follow && benches.any?(&.running?)
        puts Beryl::BenchReport.to_json(label, Time.utc.to_unix, benches) if json && follow
        return code
      end
      log I18n.t("build-status.bench.follow_wait", seconds: FOLLOW_INTERVAL.total_seconds.to_i)
      sleep FOLLOW_INTERVAL
    end
  end

  # Une lecture des bancs + affichage (texte, ou JSON si `json`). Renvoie le
  # code de sortie (1 si un banc au repos a des échecs) et les bancs.
  # Testable avec un `FakeShell`.
  def self.show_bench(shell : Beryl::Apply::Shell, label : String, json : Bool,
                      io : IO, all : Bool = false, sort : String = "duration") : {Int32, Array(Beryl::BenchReport::Bench)}
    res = shell.exec(Beryl::BenchReport.remote_script, raise_on_error: false)
    if !res.success? && res.stdout.strip.empty?
      STDERR.puts Beryl::I18n.t("build-status.bench.read_failed", host: label, code: res.exit_code,
        message: res.stderr.strip.lines.first? || "-")
      return {EXIT_USAGE, [] of Beryl::BenchReport::Bench}
    end
    remote = Beryl::BenchReport.parse(res.stdout)
    if json
      io.puts Beryl::BenchReport.to_json(label, remote.now, remote.benches)
    else
      io.print Beryl::BenchReport.render(label, remote.now, remote.benches, all, sort)
    end
    {Beryl::BenchReport.exit_code(remote.benches), remote.benches}
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl build-status")} #{message}" # i18n: format
  end
end
