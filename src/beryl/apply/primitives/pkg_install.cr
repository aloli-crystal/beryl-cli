require "../primitive"
require "../../i18n"

module Beryl::Apply
  # Primitive `pkg-install` : garantit que les packages listés sont
  # installés : `pkg install -y` sous FreeBSD (`-r <dépôt>` choisi par pkg,
  # cf. `Primitive.pkg_install`) ; sous Linux, zypper (SUSE) ou apt
  # (Debian, Ubuntu), selon celui que le serveur possède.
  #
  # Idempotence : lecture de l'état réel (`pkg info`, `rpm -qa`,
  # `dpkg-query`) avant action, seul le delta manquant est installé. Si
  # tout est déjà présent → `skipped`. En `dry_run`, le delta est calculé
  # mais rien n'est installé.
  #
  # Step YAML :
  #
  #     - pkg-install:
  #         packages: [bash, git, curl]
  #
  # Noms différents d'un gestionnaire à l'autre : une liste par
  # gestionnaire (`apt`, `pkg`, `zypper`) ; celui du serveur choisit la
  # sienne, et son absence fait échouer l'étape.
  #
  #     - pkg-install:
  #         packages:
  #           apt: [qemu-system-x86, qemu-utils]
  #           zypper: [qemu-img, qemu-x86]
  class PkgInstall < Primitive
    MANAGERS = %w[apt pkg zypper]

    def name : String
      "pkg-install"
    end

    # Portable : FreeBSD et Linux.
    def systems : Array(String)
      [FREEBSD, LINUX]
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      manager = context.os == LINUX ? linux_manager(shell) : "pkg"
      packages = packages_for(params, manager)
      return StepResult.skipped("aucun package déclaré") if packages.empty?

      installed = installed_packages(shell, manager)
      missing = packages.reject { |p| installed.includes?(p) }

      if missing.empty?
        return StepResult.skipped("#{packages.size} package(s) déjà installé(s)")
      end

      msg = "+#{missing.size} package(s) : #{missing.join(", ")}"
      return StepResult.applied("#{msg} (dry-run)") if dry_run

      list = missing.map { |p| Process.quote(p) }.join(" ")
      case manager
      when "zypper"
        shell.exec("zypper --non-interactive install --no-recommends #{list}")
      when "apt"
        # Catalogue rafraîchi d'abord : celui d'une installation neuve peut
        # être vide ou périmé.
        shell.exec("export DEBIAN_FRONTEND=noninteractive; apt-get update -q && apt-get install -y -q --no-install-recommends #{list}")
      else
        Primitive.pkg_install(shell, missing)
      end
      StepResult.applied(msg)
    end

    # Gestionnaire de paquets d'un serveur Linux : zypper (SUSE), sinon apt
    # (Debian, Ubuntu).
    private def linux_manager(shell : Shell) : String
      return "zypper" if Primitive.probe?(shell, "command -v zypper >/dev/null 2>&1")
      return "apt" if Primitive.probe?(shell, "command -v apt-get >/dev/null 2>&1")
      raise PrimitiveError.new(I18n.t("pkg-install.no_manager"))
    end

    # Paquets de `packages` pour `manager` : la liste telle quelle, ou celle
    # de son gestionnaire quand `packages` en donne une par gestionnaire.
    private def packages_for(params : Hash(String, YAML::Any), manager : String) : Array(String)
      by_manager = params["packages"]?.try(&.as_h?)
      return string_array(params, "packages") unless by_manager
      lists = {} of String => YAML::Any
      by_manager.each { |k, v| lists[k.as_s? || ""] = v }
      unknown = lists.keys - MANAGERS
      unless unknown.empty?
        raise PrimitiveError.new(I18n.t("pkg-install.unknown_managers", unknown: unknown.join(", "), expected: MANAGERS.join(", ")))
      end
      unless lists.has_key?(manager)
        raise PrimitiveError.new(I18n.t("pkg-install.no_list", manager: manager, given: lists.keys.join(", ")))
      end
      string_array(lists, manager)
    end

    # Ensemble des noms de packages installés (sans la version). On lit
    # tout en une seule commande pour limiter les allers-retours SSH —
    # `pkg info -q` liste `<nom>-<version>`, on retire le suffixe de
    # version pour comparer par nom. `rpm -qa` donne les noms seuls ;
    # `dpkg-query` aussi, avec l'état (« ii » = installé).
    private def installed_packages(shell : Shell, manager : String) : Set(String)
      command =
        case manager
        when "zypper" then "rpm -qa --qf '%{NAME}\\n' 2>/dev/null | sort -u"
        when "apt"    then "dpkg-query -W -f '${db:Status-Abbrev} ${Package}\\n' 2>/dev/null | sed -n 's/^ii  *//p' | sort -u"
        else               "pkg info -q 2>/dev/null | sed 's/-[0-9].*$//' | sort -u"
        end
      out = shell.exec(command, raise_on_error: false).stdout
      out.lines.map(&.strip).reject(&.empty?).to_set
    end
  end

  Primitive.register(PkgInstall.new)
end
