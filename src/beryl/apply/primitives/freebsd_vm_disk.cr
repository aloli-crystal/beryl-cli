require "../primitive"
require "../../bootstrap/vm_disk"

module Beryl::Apply
  # Primitive `freebsd-vm-disk` (hôte Linux) : crée le disque d'une machine
  # virtuelle FreeBSD installée comme un serveur beryl, en pkgbase (sets
  # `minimal` + `base` + noyau, sans `-dbg`, `lib32` ni `tests`). Voir
  # `Beryl::Bootstrap::VmDisk` pour le déroulé.
  #
  # Idempotence : un disque déjà présent n'est jamais touché (`skipped`),
  # même si les paramètres ont changé ; le système de l'invité se met
  # ensuite à jour de l'intérieur (`beryl os-upgrade`).
  #
  # Step YAML :
  #
  #     - freebsd-vm-disk:
  #         path: /var/lib/freebsd-vm/disk.qcow2
  #         size: 100G
  #         release: "15.1"
  #         hostname: freebsd-vm
  #         user: admin
  #         key: "ssh-ed25519 AAAA… admin"
  #         mfsbsd_url: https://…/mfsbsd-se-15.1-RELEASE-amd64.iso
  #         mfsbsd_sha256: 0123…
  #         owner: freebsdvm:kvm
  #         memory: 4G
  #         cpus: "2"
  class FreebsdVmDisk < Primitive
    def name : String
      "freebsd-vm-disk"
    end

    def systems : Array(String)
      [LINUX]
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      disk = Beryl::Bootstrap::VmDisk.new(
        path: required_string(params, "path"),
        size: required_string(params, "size"),
        release: required_string(params, "release"),
        hostname: required_string(params, "hostname"),
        user: required_string(params, "user"),
        key: required_string(params, "key").strip,
        mfsbsd_url: required_string(params, "mfsbsd_url"),
        mfsbsd_sha256: required_string(params, "mfsbsd_sha256"),
        owner: required_string(params, "owner"),
        memory: required_string(params, "memory"),
        cpus: required_string(params, "cpus"),
      )
      errors = disk.errors
      return StepResult.failed("freebsd-vm-disk : #{errors.join(" ; ")}") unless errors.empty?

      path = disk.path
      if shell.exec("test -e #{Process.quote(path)}", raise_on_error: false).success?
        return StepResult.skipped("#{path} déjà présent (créé une seule fois)")
      end

      msg = "#{path} : FreeBSD #{disk.release} installé en pkgbase (#{disk.size}, compte #{disk.user})"
      return StepResult.applied("#{msg} (dry-run)") if dry_run

      install = "#{path}.install-pkgbase.sh"
      driver = "#{path}.install-driver.sh"
      shell.write_file(install, disk.render_install, "0600")
      shell.write_file(driver, disk.render_driver(install), "0700")
      result = shell.exec(
        "bash #{Process.quote(driver)}; rc=$?; rm -f #{Process.quote(driver)} #{Process.quote(install)}; exit $rc",
        raise_on_error: false,
      )
      return StepResult.applied(msg) if result.success?

      detail = (result.stdout + result.stderr).strip.lines.map(&.strip).reject(&.empty?).last(8).join(" | ")
      StepResult.failed("#{path} : installation en échec (code #{result.exit_code}) : #{detail}")
    end
  end

  Primitive.register(FreebsdVmDisk.new)
end
