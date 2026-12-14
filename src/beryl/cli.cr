require "option_parser"
require "./cli/option_errors"
require "./cli/hoist_globals"
require "../beryl"
require "./cli/prep_rescue"
require "./cli/bake_seed"
require "./cli/rescue"
require "./cli/boot_hd"
require "./cli/wipe"
require "./cli/apply"
require "./cli/rotate_key"
require "./cli/vrack"
require "./cli/scan"
require "./cli/info"
require "./cli/fmt"
require "./cli/dns_commands"
require "./cli/init"
require "./cli/add_provider"
require "./cli/add_domain"
require "./cli/bootstrap"
require "./cli/follow_install"
require "./cli/scaleway_reinstall"
require "./cli/lock"
require "./cli/unlock"
require "./cli/reboot"
require "./cli/status"
require "./cli/tang_enroll"
require "./cli/zpool_create"
require "./cli/env"
require "./cli/firewall"
require "./cli/keys"
require "./cli/headscale_authkey"
require "./cli/ssh_config"
require "./cli/host_keys_import"
require "./cli/pkg_ops"
require "./cli/os_install"
require "./cli/os_upgrade"
require "./cli/build_status"
require "./cli/pg_upgrade"
require "./cli/session_log"
require "./cli/monitoring"
require "./cli/ovh_credentials"
require "./cli/terminate"
require "./i18n"

# Point d'entrée CLI de beryl.
#
# Tous les chemins de configuration partent de `$XDG_CONFIG_HOME/beryl/`
# (= `~/.config/beryl/` par défaut, conforme à la
# https://specifications.freedesktop.org/basedir-spec/basedir-spec-latest.html[spec
# XDG Base Directory]). `-c PATH` override explicitement, typiquement
# pour des tests. Structure figée (voir
# `docs/adr/ADR-014-beryl-config-tree.adoc`) :
#
#   ~/.config/beryl/
#     _default.yml          # socle FreeBSD (sans clés SSH)
#     .env.yml              # credentials providers par domaine
#     <domaine>.yml         # identité d'un domaine (clés SSH, ovh.ssh_key_name)
#     <domaine>/            # contenu du domaine (hosts directs, groupes)
#       <host>.yml          # → <host>.<domaine>
#       <groupe>.yml + <groupe>/<host>.yml
#
# *Migration depuis v0.2.0* : avant le 8 mai 2026, beryl utilisait
# +~/.beryl/+ (non-XDG). Pour migrer : `mv ~/.beryl ~/.config/beryl`.
module Beryl::CLI
  # Racine de config par défaut (dynamique : honore `$XDG_CONFIG_HOME`
  # si défini au runtime). Voir `Beryl::Xdg.config_dir`.
  def self.default_config_root : String
    Beryl::Xdg.config_dir
  end

  def self.run(argv : Array(String) = ARGV) : Int32
    config_root = default_config_root
    # `--no-log` vaut partout sur la ligne : retiré avant tout analyseur.
    argv, no_log = Beryl::CLI::SessionLog.strip_flag(argv)
    # `--transport`, `-c`/`--config` valent eux aussi partout : ramenés devant la sous-commande.
    argv = hoist_globals(argv)

    # Sépare les options globales (avant la sous-commande) du reste.
    split_at = 0
    while split_at < argv.size
      arg = argv[split_at]
      break unless arg.starts_with?("-")
      if GLOBAL_FLAGS_WITH_VALUE.includes?(arg)
        split_at += 2
      else
        split_at += 1
      end
    end
    global_args = argv[0...split_at]
    rest = argv[split_at..]

    global_parser = OptionParser.new do |p|
      p.banner = usage_banner
      p.on("-c PATH", "--config=PATH", I18n.t("cli.option.config")) { |v| config_root = File.expand_path(v, home: true) }
      p.on("--transport=MODE", I18n.t("cli.option.transport")) do |v|
        case v
        when "public"
          Beryl.transport_mode = :public
        when "overlay"
          Beryl.transport_mode = :overlay
        when "direct"
          Beryl.transport_mode = :direct
        else
          STDERR.puts I18n.t("cli.transport_invalid", value: v)
          exit 64
        end
      end
      # Pour l'aide seulement : `--no-log` est déjà retiré d'argv (cf. plus haut).
      p.on("--no-log", I18n.t("cli.option.no-log")) { }
      p.on("-h", "--help", I18n.t("common.option.help")) do
        puts p
        exit(0)
      end
      # Convention beryl (feedback_cli_short_flags) : la version est
      # `-V` (majuscule) / `--version`, `-v` minuscule restant réservé
      # à « verbose ». On garde `-v` comme alias de compat (beryl
      # l'utilisait historiquement) pour ne casser personne.
      p.on("-V", "--version", I18n.t("cli.option.version")) do
        puts "beryl #{Beryl::VERSION}"
        exit(0)
      end
      p.on("-v", I18n.t("cli.option.v")) do
        puts "beryl #{Beryl::VERSION}"
        exit(0)
      end
    end
    Beryl::CLI.handle_option_errors(global_parser).parse(global_args)

    subcommand = rest.first?
    sub_args = rest[1..]? || [] of String

    # Résolution des alias courts vers leur nom long. Règle mémoire
    # beryl (feedback_cli_short_flags) : chaque sous-commande a un
    # alias court.
    resolved = resolve_alias(subcommand)

    # Journal de session (défaut) : beryl se relance sous journal, cf.
    # `Beryl::CLI::SessionLog`. Sous-commande inconnue (faute de frappe) :
    # pas de journal, juste l'aide.
    if (cmd = resolved) && known_subcommand?(cmd) &&
       Beryl::CLI::SessionLog.wanted?(cmd, sub_args, no_log, ENV.has_key?(Beryl::CLI::SessionLog::ENV_ACTIVE))
      return Beryl::CLI::SessionLog.run(argv, Beryl::CLI::SessionLog.path(cmd, sub_args, Time.local))
    end

    case resolved
    when nil                        then show_usage(global_parser); 1
    when "help"                     then cmd_help(global_parser, config_root, sub_args)
    when "init"                     then Beryl::CLI::Init.run(config_root, sub_args)
    when "add-provider"             then Beryl::CLI::AddProvider.run(config_root, sub_args)
    when "add-domain"               then Beryl::CLI::AddDomain.run(config_root, sub_args)
    when "list-hosts"               then cmd_list_hosts(config_root)
    when "show"                     then cmd_show(config_root, sub_args)
    when "rescue"                   then Beryl::CLI::Rescue.run(config_root, sub_args)
    when "boot-hd"                  then Beryl::CLI::BootHd.run(config_root, sub_args)
    when "wipe"                     then Beryl::CLI::Wipe.run(config_root, sub_args)
    when "terminate"                then Beryl::CLI::Terminate.run(config_root, sub_args)
    when "bootstrap"                then Beryl::CLI::Bootstrap.run(config_root, sub_args)
    when "build-status"             then Beryl::CLI::BuildStatus.run(config_root, sub_args)
    when "follow-install"           then Beryl::CLI::FollowInstall.run(config_root, sub_args)
    when "scan"                     then Beryl::CLI::Scan.run(config_root, sub_args)
    when "info"                     then Beryl::CLI::Info.run(config_root, sub_args)
    when "fmt"                      then Beryl::CLI::Fmt.run(config_root, sub_args)
    when "dns"                      then Beryl::CLI::DnsCommands.run(config_root, sub_args)
    when "sync"                     then Beryl::CLI::Apply.run(config_root, sub_args)
    when "rotate-key"               then Beryl::CLI::RotateKey.run(config_root, sub_args)
    when "vrack"                    then Beryl::CLI::Vrack.run(config_root, sub_args)
    when "prep-rescue"              then Beryl::CLI::PrepRescue.run(sub_args)
    when "bake-seed"                then Beryl::CLI::BakeSeed.run(sub_args)
    when "scaleway-reinstall"       then Beryl::CLI::ScalewayReinstall.run(config_root, sub_args)
    when "lock"                     then Beryl::CLI::Lock.run(config_root, sub_args)
    when "unlock"                   then Beryl::CLI::Unlock.run(config_root, sub_args)
    when "reboot"                   then Beryl::CLI::Reboot.run(config_root, sub_args)
    when "monitoring"               then Beryl::CLI::Monitoring.run(config_root, sub_args)
    when "firewall", "ovh-firewall" then Beryl::CLI::Firewall.run(config_root, sub_args)
    when "ssh-config"               then Beryl::CLI::SshConfig.run(config_root, sub_args)
    when "host-keys"                then Beryl::CLI::HostKeysImport.run(config_root, sub_args)
    when "status"                   then Beryl::CLI::Status.run(config_root, sub_args)
    when "tang-enroll"              then Beryl::CLI::TangEnroll.run(config_root, sub_args)
    when "zpool-create"             then Beryl::CLI::ZpoolCreate.run(config_root, sub_args)
    when "env"                      then Beryl::CLI::Env.run(config_root, sub_args)
    when "keys"                     then Beryl::CLI::Keys.run(config_root, sub_args)
    when "headscale-authkey"        then Beryl::CLI::HeadscaleAuthkey.run(config_root, sub_args)
    when "update"                   then Beryl::CLI::Update.run(config_root, sub_args)
    when "upgrade"                  then Beryl::CLI::Upgrade.run(config_root, sub_args)
    when "os-install"               then Beryl::CLI::OsInstall.run(config_root, sub_args)
    when "os-upgrade"               then Beryl::CLI::OsUpgrade.run(config_root, sub_args)
    when "ovh-credentials"          then Beryl::CLI::OvhCredentials.run(config_root, sub_args)
    when "pg-upgrade"               then Beryl::CLI::PgUpgrade.run(config_root, sub_args)
    when "version"                  then puts "beryl #{Beryl::VERSION}"; 0
    else
      STDERR.puts I18n.t("cli.unknown_subcommand", name: subcommand)
      show_usage(global_parser)
      1
    end
  end

  # Source UNIQUE des sous-commandes : {nom, alias court ("" si aucun),
  # description, texte de locales/*.yml}. TRIÉE PAR NOM (on garde l'ordre
  # alphabétique en insérant). L'aide ET les alias en sont dérivés → ils
  # restent triés et cohérents automatiquement.
  SUBCOMMANDS = [
    {"add-domain", "ad", I18n.t("cli.subcommand.add-domain")},
    {"add-provider", "ap", I18n.t("cli.subcommand.add-provider")},
    {"bake-seed", "bs", I18n.t("cli.subcommand.bake-seed")},
    {"boot-hd", "bh", I18n.t("cli.subcommand.boot-hd")},
    {"bootstrap", "b", I18n.t("cli.subcommand.bootstrap")},
    {"build-status", "bst", I18n.t("cli.subcommand.build-status")},
    {"dns", "", I18n.t("cli.subcommand.dns")},
    {"env", "e", I18n.t("cli.subcommand.env")},
    {"firewall", "", I18n.t("cli.subcommand.firewall")},
    {"fmt", "", I18n.t("cli.subcommand.fmt")},
    {"follow-install", "fi", I18n.t("cli.subcommand.follow-install")},
    {"headscale-authkey", "hak", I18n.t("cli.subcommand.headscale-authkey")},
    {"help", "h", I18n.t("cli.subcommand.help")},
    {"host-keys", "", I18n.t("cli.subcommand.host-keys")},
    {"info", "nf", I18n.t("cli.subcommand.info")},
    {"init", "i", I18n.t("cli.subcommand.init")},
    {"keys", "k", I18n.t("cli.subcommand.keys")},
    {"list-hosts", "ls", I18n.t("cli.subcommand.list-hosts")},
    {"lock", "l", I18n.t("cli.subcommand.lock")},
    {"monitoring", "mo", I18n.t("cli.subcommand.monitoring")},
    {"os-install", "", I18n.t("cli.subcommand.os-install")},
    {"os-upgrade", "", I18n.t("cli.subcommand.os-upgrade")},
    {"ovh-credentials", "", I18n.t("cli.subcommand.ovh-credentials")},
    {"pg-upgrade", "", I18n.t("cli.subcommand.pg-upgrade")},
    {"prep-rescue", "pr", I18n.t("cli.subcommand.prep-rescue")},
    {"reboot", "rb", I18n.t("cli.subcommand.reboot")},
    {"rescue", "r", I18n.t("cli.subcommand.rescue")},
    {"rotate-key", "", I18n.t("cli.subcommand.rotate-key")},
    {"scaleway-reinstall", "", I18n.t("cli.subcommand.scaleway-reinstall")},
    {"scan", "s", I18n.t("cli.subcommand.scan")},
    {"show", "sh", I18n.t("cli.subcommand.show")},
    {"ssh-config", "", I18n.t("cli.subcommand.ssh-config")},
    {"status", "st", I18n.t("cli.subcommand.status")},
    {"sync", "sy", I18n.t("cli.subcommand.sync")},
    {"tang-enroll", "te", I18n.t("cli.subcommand.tang-enroll")},
    {"terminate", "", I18n.t("cli.subcommand.terminate")},
    {"unlock", "u", I18n.t("cli.subcommand.unlock")},
    {"update", "", I18n.t("cli.subcommand.update")},
    {"upgrade", "", I18n.t("cli.subcommand.upgrade")},
    {"version", "v", I18n.t("cli.subcommand.version")},
    {"vrack", "", I18n.t("cli.subcommand.vrack")},
    {"wipe", "w", I18n.t("cli.subcommand.wipe")},
    {"zpool-create", "", I18n.t("cli.subcommand.zpool-create")},
  ]

  # Sous-commande (nom long) connue ? Pur.
  def self.known_subcommand?(name : String) : Bool
    SUBCOMMANDS.any? { |c| c[0] == name }
  end

  # Alias courts → nom long, DÉRIVÉS de SUBCOMMANDS (source unique).
  SUBCOMMAND_ALIASES = SUBCOMMANDS.each_with_object({} of String => String) do |(name, short, _desc), h|
    h[short] = name unless short.empty?
  end

  # Anciens noms gardés comme alias : `apply` (et `a`) est devenu `sync` —
  # tâches planifiées, scripts et habitudes continuent de marcher.
  LEGACY_ALIASES = {"apply" => "sync", "a" => "sync"}

  private def self.resolve_alias(name : String?) : String?
    return name unless name
    SUBCOMMAND_ALIASES[name]? || LEGACY_ALIASES[name]? || name
  end

  # Affiche l'aide globale (sans topic) ou l'aide d'une sous-commande
  # nommée. `beryl help init` équivaut à `beryl init --help` mais plus
  # naturel à taper et cohérent avec git/systemctl/etc.
  private def self.cmd_help(global_parser : OptionParser, config_root : String, args : Array(String)) : Int32
    topic = args.first?
    unless topic
      show_usage(global_parser)
      return 0
    end
    # Dispatche vers la sous-commande avec --help. Les sous-commandes
    # réagissent au flag en imprimant leur aide puis `exit 0`.
    case topic
    when "help"         then show_usage(global_parser); 0
    when "init"         then Beryl::CLI::Init.run(config_root, ["--help"])
    when "add-provider" then Beryl::CLI::AddProvider.run(config_root, ["--help"])
    when "add-domain"   then Beryl::CLI::AddDomain.run(config_root, ["--help"])
    when "list-hosts"
      puts I18n.t("cli.help.list-hosts", root: config_root)
      0
    when "show"
      puts I18n.t("cli.help.show")
      0
    when "rescue"                   then Beryl::CLI::Rescue.run(config_root, ["--help"])
    when "boot-hd"                  then Beryl::CLI::BootHd.run(config_root, ["--help"])
    when "wipe"                     then Beryl::CLI::Wipe.run(config_root, ["--help"])
    when "bootstrap"                then Beryl::CLI::Bootstrap.run(config_root, ["--help"])
    when "build-status"             then Beryl::CLI::BuildStatus.run(config_root, ["--help"])
    when "follow-install"           then Beryl::CLI::FollowInstall.run(config_root, ["--help"])
    when "scan"                     then Beryl::CLI::Scan.run(config_root, ["--help"])
    when "info"                     then Beryl::CLI::Info.run(config_root, ["--help"])
    when "fmt"                      then Beryl::CLI::Fmt.run(config_root, ["--help"])
    when "dns"                      then Beryl::CLI::DnsCommands.run(config_root, ["--help"])
    when "sync"                     then Beryl::CLI::Apply.run(config_root, ["--help"])
    when "prep-rescue"              then Beryl::CLI::PrepRescue.run(["--help"])
    when "bake-seed"                then Beryl::CLI::BakeSeed.run(["--help"])
    when "lock"                     then Beryl::CLI::Lock.run(config_root, ["--help"])
    when "unlock"                   then Beryl::CLI::Unlock.run(config_root, ["--help"])
    when "reboot"                   then Beryl::CLI::Reboot.run(config_root, ["--help"])
    when "monitoring"               then Beryl::CLI::Monitoring.run(config_root, ["--help"])
    when "firewall", "ovh-firewall" then Beryl::CLI::Firewall.run(config_root, ["--help"])
    when "ssh-config"               then Beryl::CLI::SshConfig.run(config_root, ["--help"])
    when "host-keys"                then Beryl::CLI::HostKeysImport.run(config_root, ["--help"])
    when "status"                   then Beryl::CLI::Status.run(config_root, ["--help"])
    when "tang-enroll"              then Beryl::CLI::TangEnroll.run(config_root, ["--help"])
    when "terminate"                then Beryl::CLI::Terminate.run(config_root, ["--help"])
    when "zpool-create"             then Beryl::CLI::ZpoolCreate.run(config_root, ["--help"])
    when "env"                      then Beryl::CLI::Env.run(config_root, ["--help"])
    when "keys"                     then Beryl::CLI::Keys.run(config_root, ["--help"])
    when "os-upgrade"               then Beryl::CLI::OsUpgrade.run(config_root, ["--help"])
    when "ovh-credentials"          then Beryl::CLI::OvhCredentials.run(config_root, ["--help"])
    when "pg-upgrade"               then Beryl::CLI::PgUpgrade.run(config_root, ["--help"])
    when "version"
      puts I18n.t("cli.help.version")
      0
    else
      STDERR.puts I18n.t("cli.help.no_topic", topic: topic)
      STDERR.puts "        " + I18n.t("cli.help.known_subcommands", list: SUBCOMMANDS.map(&.first).join(", "))
      1
    end
  end

  # Listing des sous-commandes pour l'aide, généré depuis SUBCOMMANDS (déjà
  # trié) → reste alphabétique automatiquement.
  private def self.subcommand_listing : String
    SUBCOMMANDS.map do |name, short, desc|
      al = short.empty? ? "" : "[#{short}]"
      "  #{name.ljust(18)} #{al.ljust(5)} #{desc}"
    end.join("\n")
  end

  private def self.usage_banner : String
    I18n.t("cli.usage", version: Beryl::VERSION, listing: subcommand_listing)
  end

  private def self.show_usage(parser : OptionParser) : Nil
    puts parser
  end

  # ---------- list-hosts ----------

  private def self.cmd_list_hosts(config_root : String) : Int32
    root = Beryl::Config::Root.load(config_root)
    all = root.all_hosts_by_fqdn
    if all.empty?
      puts I18n.t("cli.list_hosts.empty", root: config_root)
      return 0
    end

    # Colonnes : FQDN, provider, groupe, service_name/id.
    rows = all.keys.sort.map do |fqdn|
      info = all[fqdn]
      rh = root.resolve(fqdn)
      [
        fqdn,
        rh.provider || "-",
        rh.group_name || "-",
        rh.ovh_service_name || rh.scaleway_server_id || "-",
      ]
    end
    widths = (0...rows.first.size).map { |i| rows.map(&.[i].size).max }
    rows.each do |r|
      puts r.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.to_a.join("  ")
    end
    0
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts I18n.t("common.error", message: ex.message)
    1
  end

  # ---------- show ----------

  private def self.cmd_show(config_root : String, args : Array(String)) : Int32
    positional = args.reject(&.starts_with?("-"))
    flags = args - positional
    if positional.size > 1 || flags.any? { |f| !f.starts_with?("--domain=") && !f.starts_with?("--account=") }
      STDERR.puts I18n.t("cli.show.bad_args", args: (positional[1..]? || [] of String).+(flags.reject { |f| f.starts_with?("--domain=") || f.starts_with?("--account=") }).join(" "))
      return 1
    end
    raw = positional.first?
    unless raw
      STDERR.puts I18n.t("cli.show.usage")
      return 1
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    root = Beryl::Config::Root.load(config_root)
    rh = root.resolve(
      parsed[:host],
      account_hint: parsed[:account] || extract_account_flag(args),
      domain_hint: parsed[:domain] || extract_domain_flag(args),
    )

    puts "name:           #{rh.fqdn}"
    puts "account:        #{rh.account_name}"
    puts "domain:         #{rh.domain_name}"
    puts "group:          #{rh.group_name || "-"}"
    puts "role:           #{rh.role || "-"}"
    puts "provider:       #{rh.provider || "-"}"
    puts "dns_provider:   #{rh.dns_provider || "-"}"
    puts "os:             #{rh.os}"
    puts "ssh_host:       #{rh.ssh_host}"
    puts "port:           #{rh.port}"
    puts "user:           #{rh.user}"
    puts "virtual:        #{rh.virtual}"
    if notes = rh.notes
      puts "notes:"
      notes.each_line { |l| puts "  #{l}" }
    end
    puts I18n.t("cli.show.files_title")
    puts "  _default.yml"
    puts "  #{rh.domain.source_path}"
    if g = rh.group
      puts "  #{g.source_path}" if g.source_path
    end
    puts "  #{rh.node.source_path}" unless rh.virtual
    puts
    puts I18n.t("cli.show.config_title")
    puts "─" * 60
    # Sérialisation YAML du merge complet (ce que `bootstrap` / `apply`
    # consomment réellement). Permet de voir comment les ssh_keys
    # domaine sont injectées dans chaque user, quels packages/sudoers
    # héritent, etc.
    puts rh.merged.to_yaml
    puts "─" * 60
    0
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts I18n.t("common.error", message: ex.message)
    1
  rescue ex : Beryl::Config::Root::AmbiguousHost
    STDERR.puts I18n.t("common.error", message: ex.message)
    1
  rescue ex : Beryl::Config::Root::UnknownDomain
    STDERR.puts I18n.t("common.error", message: ex.message)
    1
  end

  # Extrait `--domain=X` d'un tableau d'arguments sans le consommer
  # (helper pour les sous-commandes qui veulent y accéder avant le
  # parser OptionParser complet). Version très simple, limitée à
  # `--domain=X` pour l'instant.
  def self.extract_domain_flag(args : Array(String)) : String?
    args.each do |a|
      if a.starts_with?("--domain=")
        return a[9..]
      end
    end
    nil
  end

  # Même idée pour `--account=X`. Utilisé par `show` qui ne passe pas
  # par un OptionParser dédié.
  def self.extract_account_flag(args : Array(String)) : String?
    args.each do |a|
      if a.starts_with?("--account=")
        return a[10..]
      end
    end
    nil
  end
end

exit Beryl::CLI.run
