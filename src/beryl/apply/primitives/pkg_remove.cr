require "../primitive"

module Beryl::Apply
  # Primitive `pkg-remove` : garantit que les packages listés sont
  # absents via `pkg delete -y`.
  #
  # Idempotence : lecture de `pkg info` avant action, seuls les
  # packages réellement présents sont supprimés. Si aucun n'est
  # installé → `skipped`.
  #
  # Dépendants : `pkg delete` retire aussi, sans le dire, tout paquet qui
  # dépend de ceux qu'on lui donne (1er déc. 2026 : retirer
  # shared-mime-info a emporté LibreOffice, puis pkg-autoremove ses 82
  # dépendances). Les dépendants installés sont lus (`pkg query %rn`)
  # avant toute action, essai à blanc compris ; un dépendant que la liste
  # ne nomme pas → échec, rien n'est retiré.
  #
  # Step YAML :
  #
  #     - pkg-remove:
  #         packages: [sendmail, telnet]
  class PkgRemove < Primitive
    def name : String
      "pkg-remove"
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      packages = string_array(params, "packages")
      return StepResult.skipped("aucun package déclaré") if packages.empty?

      installed = installed_packages(shell)
      present = packages.select { |p| installed.includes?(p) }

      if present.empty?
        return StepResult.skipped("#{packages.size} package(s) déjà absent(s)")
      end

      others = dependents(shell, present) - present
      unless others.empty?
        return StepResult.failed(
          "#{present.join(", ")} : requis par #{others.join(", ")} — pkg delete les retirerait aussi ; " \
          "rien n'est retiré (nommez-les dans `packages`, ou retirez d'abord la recette qui les installe)"
        )
      end

      msg = "-#{present.size} package(s) : #{present.join(", ")}"
      return StepResult.applied("#{msg} (dry-run)") if dry_run

      shell.exec("pkg delete -y #{present.map { |p| Process.quote(p) }.join(" ")}")
      StepResult.applied(msg)
    end

    private def installed_packages(shell : Shell) : Set(String)
      shell.exec(
        "pkg info -q 2>/dev/null | sed 's/-[0-9].*$//' | sort -u",
        raise_on_error: false,
      ).stdout.lines.map(&.strip).reject(&.empty?).to_set
    end

    # Paquets installés qui dépendent d'un des paquets donnés, triés.
    private def dependents(shell : Shell, packages : Array(String)) : Array(String)
      shell.exec(
        "pkg query '%rn' #{packages.map { |p| Process.quote(p) }.join(" ")}",
        raise_on_error: false,
      ).stdout.lines.map(&.strip).reject(&.empty?).uniq.sort
    end
  end

  Primitive.register(PkgRemove.new)
end
