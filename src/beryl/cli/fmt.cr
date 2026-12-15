require "option_parser"
require "./option_errors"
require "./scope"
require "yaml-tidy"
require "../i18n"
require "../config/inventory_migration"

module Beryl::CLI
  # `beryl fmt [host|société|domaine] [--apply]` : normalise les fichiers de
  # config beryl — `*.host.yml`, `_default.yml`, `*.domain.yml`,
  # `_account.yml` : clés triées alpha (récursif) ET éléments des listes en bloc
  # (`- …`, yaml-tidy >= 0.1.5), commentaires préservés ; un
  # `*.host.yml` reçoit en plus son FQDN en 1ʳᵉ ligne, et son inventaire
  # rangé dans `inventory:` (`Config::InventoryMigration`).
  #
  # Comme les autres commandes qui modifient : SIMULATION par défaut (liste
  # `≠ …` des fichiers à normaliser, sans rien écrire, code de sortie
  # EXIT_PENDING s'il en reste) ; `--apply` écrit (`✓ …`). `--check`, ancien
  # nom de la simulation, reste accepté.
  #
  # NE TOUCHE PAS aux secrets (`.env*`, `*.sample`). N'a PAS besoin du coffre :
  # c'est de la lecture/écriture de fichiers, aucune résolution de config.
  module Fmt
    EXIT_OK      = 0
    EXIT_USAGE   = 1
    EXIT_PENDING = 3 # simulation : des fichiers restent à normaliser

    CONFIG_BASENAMES = {"_defaults.yml", "_default.yml", "_account.yml"}
    CONFIG_SUFFIXES  = {".host.yml", ".domain.yml"}

    def self.run(config_root : String, args : Array(String)) : Int32
      apply = false
      check = false
      positional = [] of String
      parser = OptionParser.new do |p|
        p.banner = "USAGE : beryl fmt [host|société|domaine|a,b,…] [--apply]"
        p.on("--apply", I18n.t("fmt.option.apply")) { apply = true }
        p.on("--check", I18n.t("fmt.option.check")) { check = true }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)
      if apply && check
        STDERR.puts I18n.t("fmt.apply_and_check")
        return EXIT_USAGE
      end

      scope, _ = Beryl::CLI::Scope.args("fmt", positional) || return EXIT_USAGE
      files = config_files(config_root)
      if scope
        # Liste `a,b` : chaque élément doit désigner au moins un fichier.
        elements = Beryl::CLI::Scope.parts(scope)
        if (unknown = elements.reject { |e| files.any? { |f| in_scope?(f, config_root, e) } }).present?
          STDERR.puts I18n.t("fmt.scope_refused", names: unknown.join(", "))
          return EXIT_USAGE
        end
        files = files.select { |f| elements.any? { |e| in_scope?(f, config_root, e) } }
      end

      changed = 0
      files.sort.each do |path|
        before = File.read(path)
        after = normalize(path, before)
        next if before == after
        changed += 1
        label = path.lchop("#{config_root}/")
        if apply
          File.write(path, after)
          puts "✓ #{label}" # i18n: format
        else
          puts "≠ #{label}" # i18n: format
        end
      end

      total = files.size
      if changed.zero?
        puts I18n.t("fmt.all_normalized", count: total)
      elsif apply
        puts I18n.t("fmt.normalized", changed: changed, count: total)
      else
        puts I18n.t("fmt.to_normalize", changed: changed, count: total, scope: positional.first? || "").squeeze(' ')
        return EXIT_PENDING
      end
      EXIT_OK
    end

    # Fichiers de config beryl sous config_root — PAS les secrets (`.env*`).
    # Écrit un fichier de config beryl DÉJÀ rangé comme `beryl fmt` (clés
    # triées alpha à tous les niveaux, FQDN en tête d'un host.yml) : toute
    # commande qui écrit un host.yml, un _default.yml… passe par ici.
    def self.write(path : String, content : String) : Nil
      File.write(path, normalize(path, content))
    end

    # Contenu rangé : inventaire d'une fiche d'hôte migré vers `inventory:`,
    # puis clés triées et FQDN en tête.
    def self.normalize(path : String, content : String) : String
      fqdn = host_fqdn(path)
      content = Beryl::Config::InventoryMigration.migrate(content) if path.ends_with?(".host.yml")
      YamlTidy.tidy(content, header: fqdn)
    end

    def self.config_files(config_root : String) : Array(String)
      Dir.glob(File.join(config_root, "**", "*.yml")).select do |p|
        base = File.basename(p)
        next false if base.starts_with?(".env") || base.ends_with?(".sample")
        CONFIG_BASENAMES.includes?(base) || CONFIG_SUFFIXES.any? { |s| base.ends_with?(s) }
      end
    end

    # FQDN d'un `*.host.yml` (depuis le chemin : `<short>.host.yml` sous le
    # dossier `<domaine>/`, ou sous `<domaine>/<groupe>/` — un groupe n'a pas de
    # point, un domaine en a un ; le groupe n'entre pas dans le FQDN). nil pour les
    # fichiers structurels (pas d'en-tête FQDN).
    def self.host_fqdn(path : String) : String?
      base = File.basename(path)
      return unless base.ends_with?(".host.yml")
      dir = File.dirname(path)
      parent = File.dirname(dir)
      domain = File.basename(dir).includes?('.') ? File.basename(dir) : File.basename(parent)
      "#{base.rchop(".host.yml")}.#{domain}"
    end

    # Le fichier est-il dans le périmètre (société / domaine / host court / fqdn) ?
    def self.in_scope?(path : String, config_root : String, scope : String) : Bool
      parts = path.lchop("#{config_root}/").split("/")
      tokens = Set(String).new
      parts[0...-1].each { |d| tokens << d } # société + domaine (dossiers)
      base = parts[-1]
      if base.ends_with?(".host.yml")
        tokens << base.rchop(".host.yml")
        host_fqdn(path).try { |f| tokens << f }
      elsif base.ends_with?(".domain.yml")
        tokens << base.rchop(".domain.yml")
      end
      tokens.includes?(scope)
    end
  end
end
