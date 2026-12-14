require "option_parser"
require "./scope"
require "./option_errors"
require "../apply"
require "../i18n"
require "./account_utils"
require "./ssh_probe"

# `beryl portlint <hôte> <origine>[,<origine>…] [--tree <arbre>] [--new]` —
# lance `portlint` sur un builder poudriere et affiche sa sortie brute, port
# par port, suivie d'une ligne OK / ÉCHEC.
#
# LECTURE SEULE. Même logique que le banc d'essai (primitive
# `poudriere-testport`) : le chemin de l'arbre est lu dans
# `poudriere ports -lq`, puis, pour chaque origine,
#
#     cd <arbre>/<origine> && PORTSDIR=<arbre> portlint -C
#
# `PORTSDIR` est indispensable : sans lui, portlint cherche
# `/usr/ports/Mk/bsd.sites.mk` et échoue. `--new` → `portlint -A` (port
# nouveau, contrôles des nouveaux ports compris).
#
# ÉCHEC = portlint sort en erreur (au moins une erreur FATAL), ou dossier du
# port absent dans l'arbre.
#
# Codes de sortie : 0 tout OK, 1 au moins un ÉCHEC, 2 usage, SSH, arbre
# inconnu ou portlint absent.
module Beryl::CLI::Portlint
  EXIT_OK     = 0
  EXIT_FAILED = 1
  EXIT_USAGE  = 2

  # Arbre de production de poudriere.
  DEFAULT_TREE = "default"

  # `catégorie/port`, ex. `editors/libreoffice` ; `.` et `..` refusés comme port.
  ORIGIN = /\A[a-z0-9_-]+\/(?!\.\.?\z)[A-Za-z0-9._+-]+\z/
  # Nom d'arbre poudriere (`poudriere ports -l`), ex. `bench_globex`.
  TREE = /\A[A-Za-z0-9_.-]+\z/

  # Marque du dossier de port absent, écrite par `lint_command`.
  NO_PORT = "@@NOPORT"

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    tree = DEFAULT_TREE
    new_port = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = I18n.t("portlint.usage")
      p.on("--tree=ARBRE", I18n.t("portlint.option.tree", default_tree: DEFAULT_TREE)) { |v| tree = v }
      p.on("--new", I18n.t("portlint.option.new")) { new_port = true }
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)

    # L'hôte puis UNE liste d'origines à virgules (Scope.args) : tout argument
    # de plus est refusé, jamais ignoré.
    raw, items = Beryl::CLI::Scope.args("portlint", positional, I18n.t("portlint.values_label")) || return EXIT_USAGE
    origins = validate(raw, items, tree) || return EXIT_USAGE
    raw = raw.not_nil!

    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]
    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(parsed[:host], account_hint: account_hint, domain_hint: domain_hint)
    log I18n.t("portlint.reading", target: Beryl.format_ssh_target(host))

    user, probe = Beryl::CLI::SshProbe.reachable(host, "echo ok")
    unless user
      STDERR.puts I18n.t("portlint.unreachable", host: host.fqdn, users: host.connect_users.join(", "),
        error: Beryl::CLI::SshProbe.compact_error(probe.stderr, probe.exit_code))
      return EXIT_USAGE
    end
    # Escalade sudo comme `build-status` : les arbres appartiennent à root.
    shell = Beryl::Apply.root_shell(host.connection(user), user, persistent: false)
    show(shell, host.fqdn, tree, origins, new_port, STDOUT)
  rescue ex : OptionParser::Exception
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost | Beryl::Config::Root::UnknownDomain
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex : SSH::CommandFailed
    STDERR.puts I18n.t("portlint.ssh_failed", message: ex.message)
    EXIT_USAGE
  rescue ex
    STDERR.puts I18n.t("common.unexpected_error", class: ex.class, message: ex.message)
    EXIT_USAGE
  end

  # Contrôle des arguments, avant toute connexion : UN hôte, au moins une
  # origine, toutes valides (refus strict, la liste des fautives est
  # affichée), arbre valide. Origines sans doublon, dans l'ordre donné ; nil
  # après message.
  def self.validate(raw : String?, origins : Array(String), tree : String) : Array(String)?
    unless raw
      STDERR.puts I18n.t("portlint.missing_host")
      return
    end
    if Beryl::CLI::Scope.parts(raw).size > 1
      STDERR.puts I18n.t("portlint.one_host", value: raw)
      return
    end
    if origins.empty?
      STDERR.puts I18n.t("portlint.missing_origin")
      return
    end
    bad = origins.reject { |o| ORIGIN.matches?(o) }
    unless bad.empty?
      STDERR.puts I18n.t("portlint.origin_invalid", values: bad.join(", "))
      return
    end
    unless TREE.matches?(tree)
      STDERR.puts I18n.t("portlint.tree_invalid", value: tree.inspect)
      return
    end
    origins.uniq
  end

  # Commande de lecture du chemin de l'arbre (`poudriere ports -lq`, comme
  # `poudriere-build`). Pur.
  def self.tree_command(tree : String) : String
    "poudriere ports -lq 2>/dev/null | awk -v p=#{Process.quote(tree)} '$1==p{print $NF}'" # i18n: commande shell
  end

  # Commande lancée pour une origine : dossier du port absent → NO_PORT et
  # code 66 ; sinon portlint dans le dossier du port, `PORTSDIR` pointé sur
  # l'arbre. Sortie d'erreur mêlée à la sortie (ordre gardé). Pur.
  def self.lint_command(path : String, origin : String, new_port : Bool) : String
    dir = Process.quote("#{path}/#{origin}")
    "test -d #{dir} || { echo #{NO_PORT}; exit 66; }; " \
    "cd #{dir} && PORTSDIR=#{Process.quote(path)} portlint #{new_port ? "-A" : "-C"} 2>&1"
  end

  # Lecture de l'arbre, contrôle de portlint, puis portlint pour chaque
  # origine, rendu sur `io`. Renvoie le code de sortie. Testable avec un
  # `FakeShell`.
  def self.show(shell : Beryl::Apply::Shell, label : String, tree : String, origins : Array(String),
                new_port : Bool, io : IO) : Int32
    path = shell.exec(tree_command(tree), raise_on_error: false).stdout.strip.lines.first?.try(&.strip)
    unless path && path.starts_with?('/')
      STDERR.puts I18n.t("portlint.tree_unknown", tree: tree, host: label)
      return EXIT_USAGE
    end
    unless shell.exec("command -v portlint", raise_on_error: false).success?
      STDERR.puts I18n.t("portlint.not_installed", host: label)
      return EXIT_USAGE
    end

    flag = new_port ? "-A" : "-C"
    failed = 0
    origins.each_with_index do |origin, i|
      io.puts if i > 0
      io.puts I18n.t("portlint.title", origin: origin, tree: tree)
      res = shell.exec(lint_command(path, origin, new_port), raise_on_error: false)
      if res.stdout.strip == NO_PORT
        io.puts I18n.t("portlint.port_missing", dir: "#{path}/#{origin}")
        io.puts I18n.t("portlint.failed", origin: origin, flag: flag, code: res.exit_code)
        failed += 1
        next
      end
      io.print res.stdout
      io.puts unless res.stdout.empty? || res.stdout.ends_with?('\n')
      io.print res.stderr
      io.puts unless res.stderr.empty? || res.stderr.ends_with?('\n')
      if res.success?
        io.puts I18n.t("portlint.ok", origin: origin, flag: flag)
      else
        io.puts I18n.t("portlint.failed", origin: origin, flag: flag, code: res.exit_code)
        failed += 1
      end
    end
    if origins.size > 1
      io.puts
      io.puts I18n.t("portlint.summary", count: origins.size, ok: origins.size - failed, failed: failed)
    end
    failed > 0 ? EXIT_FAILED : EXIT_OK
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl portlint")} #{message}" # i18n: format
  end
end
