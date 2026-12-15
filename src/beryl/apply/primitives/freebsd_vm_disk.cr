require "../primitive"
require "../../bootstrap/mfsbsd_release"
require "../../bootstrap/vm_disk"

module Beryl::Apply
  # Primitive `freebsd-vm-disk` : crée le disque d'une machine virtuelle
  # FreeBSD installée comme un serveur beryl, en pkgbase (sets `minimal` +
  # `base` + noyau, sans `-dbg`, `lib32` ni `tests`). Hôte Linux : QEMU/KVM
  # (disque qcow2) ; hôte FreeBSD : bhyve (disque brut), avec en plus le
  # réseau fixe de l'invité (`bridge`, `address`, `gateway`, `nameservers`).
  # Voir `Beryl::Bootstrap::VmDisk` pour le déroulé.
  #
  # Idempotence : un disque déjà présent n'est jamais touché (`skipped`),
  # même si les paramètres ont changé ; le système de l'invité se met
  # ensuite à jour de l'intérieur (`beryl os-upgrade`).
  #
  # Image d'installation : la plus récente de `mfsbsd_repo` qui répond à
  # `mfsbsd_version`, cherchée seulement si le disque est à créer.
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
  #         mfsbsd_repo: initech/mfsbsd-se
  #         mfsbsd_version: "15"
  #         owner: freebsdvm:kvm
  #         memory: 4G
  #         cpus: "2"
  #         # hôte FreeBSD (bhyve) seulement :
  #         bridge: bridge0
  #         address: 10.100.0.2/24
  #         gateway: 10.100.0.1
  #         nameservers: "213.186.33.99"
  class FreebsdVmDisk < Primitive
    alias Images = Beryl::Bootstrap::MfsBSDRelease

    # `fetcher` : lecture de l'API GitHub, injectable pour les specs.
    def initialize(@fetcher : Images::Fetcher = ->Images.default_fetch(String))
    end

    def name : String
      "freebsd-vm-disk"
    end

    def systems : Array(String)
      [FREEBSD, LINUX]
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      bhyve = context.os == FREEBSD
      disk = Beryl::Bootstrap::VmDisk.new(
        path: required_string(params, "path"),
        size: required_string(params, "size"),
        release: required_string(params, "release"),
        hostname: required_string(params, "hostname"),
        user: required_string(params, "user"),
        key: required_string(params, "key").strip,
        owner: required_string(params, "owner"),
        memory: required_string(params, "memory"),
        cpus: required_string(params, "cpus"),
        bridge: bhyve ? required_string(params, "bridge") : nil,
        address: bhyve ? required_string(params, "address") : nil,
        gateway: bhyve ? required_string(params, "gateway") : nil,
        nameservers: bhyve ? required_string(params, "nameservers") : nil,
      )
      image_repo = required_string(params, "mfsbsd_repo")
      image_version = required_string(params, "mfsbsd_version")
      errors = disk.errors
      return StepResult.failed("freebsd-vm-disk : #{errors.join(" ; ")}") unless errors.empty?

      path = disk.path
      if shell.exec("test -e #{Process.quote(path)}", raise_on_error: false).success?
        return StepResult.skipped("#{path} déjà présent (créé une seule fois)")
      end

      begin
        image = Images.latest(image_repo, image_version, @fetcher)
      rescue ex : Images::DetectionFailed
        return StepResult.failed("freebsd-vm-disk : #{ex.message}")
      end
      disk.mfsbsd_url = image.image_url
      disk.mfsbsd_sha256 = image.sha256

      msg = "#{path} : FreeBSD #{disk.release} installé en pkgbase (#{disk.size}, compte #{disk.user}, mfsBSD #{image.version})"
      return StepResult.applied("#{msg} (dry-run)") if dry_run

      install = "#{path}.install-pkgbase.sh"
      driver = "#{path}.install-driver.sh"
      shell.write_file(install, disk.render_install, "0600")
      shell.write_file(driver, disk.render_driver(install), "0700")
      result = shell.exec(
        "#{bhyve ? "sh" : "bash"} #{Process.quote(driver)}; rc=$?; rm -f #{Process.quote(driver)} #{Process.quote(install)}; exit $rc",
        raise_on_error: false,
      )
      return StepResult.applied(msg) if result.success?

      detail = (result.stdout + result.stderr).strip.lines.map(&.strip).reject(&.empty?).last(8).join(" | ")
      StepResult.failed("#{path} : installation en échec (code #{result.exit_code}) : #{detail}")
    end
  end

  Primitive.register(FreebsdVmDisk.new)
end
