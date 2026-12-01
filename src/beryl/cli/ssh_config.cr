require "./scope"
require "option_parser"
require "./option_errors"
require "../config"
require "../ssh_config"
require "../i18n"

# Sous-commande `beryl ssh-config` : écrit un fichier par société,
# `~/.ssh/beryl--<société>.conf`, avec TOUS ses hosts (FQDN et nom court ;
# hosts cachés derrière le vRack par leurs bastions, avec replis — voir
# `Beryl::SshConfig`), et les inclut en tête de `~/.ssh/config`. Sans
# argument, toutes les sociétés ; `beryl ssh-config <société>…` limite
# l'écriture à leurs fichiers (calculés sur tout le parc, un bastion pouvant
# servir plusieurs sociétés). Un argument qui n'est pas une société connue
# est refusé : auparavant ignoré sans message (27 oct. 2026), il laissait
# croire à une écriture limitée. Chaque fichier est regénéré en entier. L'ancien fichier
# unique `~/.ssh/beryl.conf` (0.6.124) est retiré. Essai à blanc par défaut
# (contenu affiché) ; `--apply` écrit.
module Beryl::CLI::SshConfig
  EXIT_OK    = 0
  EXIT_USAGE = 1

  def self.run(config_root : String, args : Array(String)) : Int32
    dry_run = true
    ssh_dir = File.join(Path.home.to_s, ".ssh")

    parser = OptionParser.new do |p|
      p.banner = I18n.t("ssh-config.usage", prefix: Beryl::SshConfig::FILE_PREFIX, include_line: Beryl::SshConfig::INCLUDE_LINE) + "\n"
      p.on("--apply", I18n.t("ssh-config.option.apply")) { dry_run = false }
      p.on("--ssh-dir=DIR", I18n.t("ssh-config.option.ssh-dir")) { |v| ssh_dir = v }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)

    scope, _ = Beryl::CLI::Scope.args("ssh-config", args) || return EXIT_USAGE
    accounts = scope ? Beryl::CLI::Scope.parts(scope) : [] of String
    root = Beryl::Config::Root.load(config_root)
    if (unknown = accounts - root.account_names).present?
      STDERR.puts I18n.t("ssh-config.unknown_account", names: unknown.join(", "), known: root.account_names.join(", "))
      return EXIT_USAGE
    end
    hosts = root.all_hosts_by_fqdn.keys.compact_map do |fqdn|
      root.resolve(fqdn)
    rescue
      nil
    end
    files = Beryl::SshConfig.render(hosts)
    files = files.select { |account, _| accounts.includes?(account) } unless accounts.empty?
    counts = hosts.select(&.ssh_config?).group_by(&.account_name).transform_values(&.size)
    skipped = hosts.reject(&.ssh_config?).group_by(&.account_name).transform_values(&.size)
    main = File.join(ssh_dir, "config")
    current = File.exists?(main) ? File.read(main) : ""
    included = Beryl::SshConfig.with_include(current)
    legacy = File.join(ssh_dir, Beryl::SshConfig::LEGACY_FILE)
    remove_legacy = File.exists?(legacy) && Beryl::SshConfig.legacy_generated?(File.read(legacy))

    if dry_run
      files.each do |account, content|
        puts "──── #{File.join(ssh_dir, Beryl::SshConfig.file_name(account))} ────" # i18n: format
        puts content
        puts
      end
    else
      Dir.mkdir_p(ssh_dir, 0o700)
    end
    files.each do |account, content|
      path = File.join(ssh_dir, Beryl::SshConfig.file_name(account))
      tally = I18n.t("ssh-config.tally.hosts", count: counts[account])
      if n = skipped[account]?
        tally += I18n.t("ssh-config.tally.skipped", count: n)
      end
      if File.exists?(path) && File.read(path) == content
        STDERR.puts I18n.t("ssh-config.up_to_date", path: path, tally: tally)
        next
      end
      File.write(path, content, perm: 0o600) unless dry_run
      STDERR.puts dry_run ? I18n.t("ssh-config.would_write", path: path, tally: tally) : I18n.t("ssh-config.written", path: path, tally: tally)
    end
    if included
      unless dry_run
        File.copy(main, "#{main}.beryl-avant") if File.exists?(main)
        File.write(main, included, perm: 0o600)
      end
      replacing = current.includes?(Beryl::SshConfig::LEGACY_INCLUDE) ? I18n.t("ssh-config.include.replacing", legacy: Beryl::SshConfig::LEGACY_INCLUDE) : ""
      STDERR.puts dry_run ? I18n.t("ssh-config.include.would_add", line: Beryl::SshConfig::INCLUDE_LINE, main: main, replacing: replacing) : I18n.t("ssh-config.include.added", line: Beryl::SshConfig::INCLUDE_LINE, main: main, replacing: replacing)
    end
    if remove_legacy
      File.delete(legacy) unless dry_run
      STDERR.puts dry_run ? I18n.t("ssh-config.legacy.would_remove", path: legacy) : I18n.t("ssh-config.legacy.removed", path: legacy)
    end
    STDERR.puts I18n.t("ssh-config.dry_run_hint") if dry_run
    EXIT_OK
  end
end
