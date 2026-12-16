require "./bootstrap"
require "../apply/shell"
require "../apply/persistent_shell"
require "../bootstrap/vm_disk"
require "../vm_plan"

# `beryl bootstrap` d'une machine virtuelle (`kind: vm`, fiche créée par
# `beryl vm add`). Ni rescue ni API d'hébergeur : tout se joue sur le porteur
# (recette `bhyve-host`), par SSH et sudo.
#
#   1  préparation : porteur, réponses de la fiche, image mfsBSD, version ;
#   2  dossier de la VM sur le porteur ;
#   3  installation de FreeBSD dans une VM provisoire (`VmDisk`) ;
#   4  démarrage de la VM définitive, attente SSH, clé d'hôte ;
#   5  recettes (`beryl sync` enchaîné).
#
# Une installation interrompue APRÈS la mise en place du disque (étape 4)
# reprend là où elle en était : la fiche porte encore `installed: false`.
module Beryl::CLI::Bootstrap
  # Attente du premier SSH de la VM installée.
  VM_SSH_TIMEOUT  = 5.minutes
  VM_SSH_INTERVAL = 5.seconds
  # mfsBSD tourne en mémoire : la VM provisoire en reçoit au moins autant,
  # la VM définitive n'a que celle de sa fiche.
  VM_INSTALL_MEMORY_MB = 4096

  # État du porteur, relevé par `vm_carrier_script`.
  record CarrierState, ready : Bool, bridge : String, root : String, nameservers : Array(String), disk : Bool

  # Installation d'une VM refusée ou en échec (message déjà traduit).
  class VmFailed < Exception
    getter code : Int32

    def initialize(message : String, @code : Int32 = EXIT_USAGE)
      super(message)
    end
  end

  private def self.run_vm(config_root : String, root : Beryl::Config::Root, host : Beryl::Config::ResolvedHost,
                          version : String?, dry_run : Bool, chain_apply : Bool, rerun : String) : Int32
    carrier, spec = vm_request(root, host)
    users = extract_users(host)
    admin = users.find { |u| u.name == host.connect_user }
    raise VmFailed.new(I18n.t("bootstrap.vm.no_admin", host: host.fqdn)) unless admin
    users.each(&.validate!)

    conn = carrier.host.connection
    shell = Beryl::Apply.root_shell(conn, carrier.host.connect_user, persistent: false)
    state = vm_carrier_state(shell, carrier, spec.name)
    raise VmFailed.new(I18n.t("bootstrap.vm.no_nameserver", host: carrier.name)) if state.nameservers.empty?
    dir = File.join(state.root, spec.name)
    raise VmFailed.new(I18n.t("bootstrap.vm.already_installed", host: host.fqdn, path: "#{carrier.name}:#{dir}")) if state.disk && host.installed?

    image = Beryl::Bootstrap::MfsBSDRelease.latest(host.mfsbsd_repo, host.mfsbsd_version)
    release = version || Beryl::Bootstrap.pkgbase_target(image.version, vm_latest_releases)
    key = Beryl::HostKey.generate("root@#{host.fqdn}")
    disk = Beryl::Bootstrap::VmDisk.new(
      path: File.join(dir, "disk.img"),
      size: spec.disk,
      release: release,
      hostname: host.fqdn,
      user: admin.name,
      key: admin.ssh_keys.first,
      owner: "root:wheel",
      memory: vm_install_memory(spec.memory),
      cpus: spec.cpus,
      mfsbsd_url: image.image_url,
      mfsbsd_sha256: image.sha256,
      bridge: state.bridge,
      address: "#{spec.ip}/#{carrier.subnet.partition('/').last}",
      gateway: carrier.gateway,
      nameservers: state.nameservers.join(' '),
      guest: Beryl::Bootstrap::VmDisk::Guest.new(
        users: users,
        packages: host.freebsd_string_array("packages"),
        sudoers: host.freebsd_string_array("sudoers"),
        timezone: host.freebsd_string("timezone") || "Europe/Paris",
        host_key: key,
      ),
    )
    errors = disk.errors
    raise VmFailed.new(I18n.t("bootstrap.vm.invalid", host: host.fqdn, errors: errors.join(" ; "))) unless errors.empty?

    vm_log(1, I18n.t("bootstrap.vm.plan.vm", host: host.fqdn, carrier: carrier.name, cpus: spec.cpus,
      memory: spec.memory, disk: spec.disk, ip: spec.ip))
    vm_log(1, I18n.t("bootstrap.vm.plan.system", release: release, image: image.version, users: users.map(&.name).join(", ")))
    vm_log(1, I18n.t("bootstrap.vm.plan.network", gateway: carrier.gateway, nameservers: state.nameservers.join(", ")))
    vm_log(1, I18n.t("bootstrap.vm.resumed", path: disk.path)) if state.disk
    if dry_run
      STDERR.puts I18n.t("bootstrap.vm.dry_run", command: rerun)
      return EXIT_OK
    end

    unless state.disk
      vm_log(2, I18n.t("bootstrap.vm.directory", path: "#{carrier.name}:#{dir}"))
      shell.exec(vm_directory_script(state.root, spec.name))
      install_vm_disk(shell, disk)
    end
    shell.write_file(File.join(dir, "vm.conf"), vm_conf(spec), "0644")
    vm_log(4, I18n.t("bootstrap.vm.start", name: spec.name))
    shell.exec(vm_start_script(spec.name))
    wait_vm_ssh(shell, host, spec.name)

    Beryl::CLI::HostKeys.forget(host, "bootstrap")
    if state.disk
      # Clé d'hôte posée par le premier passage : à relire sur la VM.
      vm_log(4, I18n.t("bootstrap.vm.host_key", host: host.short_name))
    else
      publish_host_key(config_root, host, key)
    end
    mark_installed(host)
    finish_vm(config_root, host, chain_apply)
  rescue ex : VmFailed
    STDERR.puts I18n.t("bootstrap.vm.refused", message: ex.message)
    ex.code
  rescue ex : Beryl::Bootstrap::MfsBSDRelease::DetectionFailed
    STDERR.puts I18n.t("bootstrap.image.failed", message: ex.message)
    EXIT_USAGE
  end

  # État du porteur ; refus s'il ne répond pas ou ne peut pas porter de VM.
  def self.vm_carrier_state(shell : Beryl::Apply::Shell, carrier : Beryl::VmPlan::Carrier, name : String) : CarrierState
    survey = shell.exec(vm_carrier_script(name), raise_on_error: false)
    unless survey.success?
      raise VmFailed.new(I18n.t("bootstrap.vm.carrier_unreachable", host: carrier.name, error: survey.stderr.strip.lines.last? || ""), EXIT_SSH_FAILED)
    end
    state = parse_carrier_state(survey.stdout)
    raise VmFailed.new(I18n.t("bootstrap.vm.carrier_not_ready", host: carrier.name)) unless state.ready
    state
  end

  # Porteur et réponses de la fiche, contrôlés sans connexion.
  def self.vm_request(root : Beryl::Config::Root, host : Beryl::Config::ResolvedHost) : {Beryl::VmPlan::Carrier, Beryl::VmPlan::Spec}
    name = host.vm_carrier || raise VmFailed.new(I18n.t("bootstrap.vm.no_carrier", host: host.fqdn))
    carrier_host = root.resolve(name, account_hint: host.account_name)
    carrier = Beryl::VmPlan.carrier(carrier_host) ||
              raise VmFailed.new(I18n.t("bootstrap.vm.not_a_carrier", host: carrier_host.fqdn, recipe: Beryl::VmPlan::CARRIER_RECIPE))
    # Un pool déclaré (chiffrement, données…) ne serait pas suivi : refusé.
    raise VmFailed.new(I18n.t("bootstrap.vm.zfs", host: host.fqdn)) unless host.freebsd_zfs_hash.empty?
    spec = Beryl::VmPlan.spec(host, carrier)
    bad = Beryl::VmPlan.spec_errors(spec, carrier)
    raise VmFailed.new(I18n.t("bootstrap.vm.bad_fields", host: host.fqdn, fields: bad.map { |f| "`bhyve.#{f}`" }.join(", "))) unless bad.empty?
    {carrier, spec}
  end

  # Mémoire de la VM provisoire : celle de la fiche, au moins
  # `VM_INSTALL_MEMORY_MB`. Pur.
  def self.vm_install_memory(memory : String) : String
    megabytes = memory.rchop.to_i * (memory.ends_with?('G') ? 1024 : 1)
    megabytes < VM_INSTALL_MEMORY_MB ? "#{VM_INSTALL_MEMORY_MB}M" : memory
  end

  # Relevé du porteur (lecture seule), une ligne `clé=valeur` par réponse.
  # Serveurs DNS : ceux du porteur, sans ceux qui n'écoutent que chez lui.
  def self.vm_carrier_script(name : String) : String
    <<-SH
      root=$(sysrc -n bhyve_vm_root 2>/dev/null)
      echo "root=$root"
      echo "bridge=$(sysrc -n bhyve_vm_bridge 2>/dev/null)"
      [ -x /usr/local/sbin/bhyve-vm-run ] && [ -n "$root" ] && zfs list -H -o name "$root" >/dev/null 2>&1 && echo ready=yes
      [ -e "$root/#{name}/disk.img" ] && echo disk=yes
      awk '$1 == "nameserver" && $2 ~ /^[0-9.]+$/ && $2 !~ /^127\\./ { printf "nameserver=%s\\n", $2 }' /etc/resolv.conf
      SH
  end

  def self.parse_carrier_state(output : String) : CarrierState
    pairs = output.lines.map(&.strip.partition('=')).map { |k, _, v| {k, v} }
    value = ->(key : String) { pairs.find { |k, _| k == key }.try(&.[1]) || "" }
    root = value.call("root")
    bridge = value.call("bridge")
    CarrierState.new(
      ready: value.call("ready") == "yes" && !root.empty? && !bridge.empty?,
      bridge: bridge,
      root: root,
      nameservers: pairs.select { |k, _| k == "nameserver" }.map(&.[1]),
      disk: value.call("disk") == "yes",
    )
  end

  # Un dataset par VM, sous celui des VM (donc chiffré s'il l'est).
  def self.vm_directory_script(root : String, name : String) : String
    "test -d #{Process.quote(File.join(root, name))} || zfs create \"$(zfs list -H -o name #{Process.quote(root)})/#{name}\""
  end

  def self.vm_conf(spec : Beryl::VmPlan::Spec) : String
    <<-CONF
      # Géré par beryl (`beryl bootstrap #{spec.name}`), lu par bhyve-vm-run.
      CPUS="#{spec.cpus}"
      MEMORY="#{spec.memory}"

      CONF
  end

  # VM ajoutée à celles que le porteur démarre avec lui, puis démarrée.
  def self.vm_start_script(name : String) : String
    <<-SH
      set -e
      sysrc -n bhyve_vm_list 2>/dev/null | tr ' ' '\\n' | grep -qx #{name} || sysrc bhyve_vm_list+=#{name}
      test -e /dev/vmm/#{name} || service bhyve_vm start
      SH
  end

  private def self.install_vm_disk(shell : Beryl::Apply::Shell, disk : Beryl::Bootstrap::VmDisk) : Nil
    result = Beryl.log_step("beryl bootstrap", I18n.t("bootstrap.vm.install", release: disk.release)) { disk.install(shell) }
    return if result.success?
    tail = (result.stdout + result.stderr).strip.lines.last(30).join("\n")
    STDERR.puts tail
    raise VmFailed.new(I18n.t("bootstrap.vm.install_failed", code: result.exit_code), EXIT_UNEXPECTED)
  end

  # Attend que la VM réponde en SSH, par son porteur. Au terme du délai, la
  # fin du journal de sa console aide à comprendre.
  def self.wait_vm_ssh(shell : Beryl::Apply::Shell, host : Beryl::Config::ResolvedHost, name : String,
                       command : String = "beryl bootstrap", step : Int32? = 4) : Nil
    conn = host.connection
    last = ""
    ok = Beryl.log_step(command, I18n.t("bootstrap.vm.wait_ssh", step: step ? "#{step} " : "", user: conn.user, ip: conn.host)) do
      deadline = Time.instant + VM_SSH_TIMEOUT
      loop do
        begin
          answer = conn.exec("uname -s", raise_on_error: false)
          break true if answer.success? && answer.stdout.strip == "FreeBSD"
          last = answer.stderr.strip.lines.last? || ""
        rescue ex
          # sshd pas encore lancé, délai de connexion dépassé…
          last = ex.message.to_s.lines.last? || ""
        end
        break false if Time.instant >= deadline
        sleep VM_SSH_INTERVAL
      end
    end
    return if ok
    console = shell.exec("tail -n 20 /var/log/bhyve-vm-#{name}.log", raise_on_error: false).stdout
    STDERR.puts console
    raise VmFailed.new(I18n.t("bootstrap.vm.no_ssh", host: host.fqdn, minutes: VM_SSH_TIMEOUT.total_minutes.to_i, error: last), EXIT_SSH_FAILED)
  end

  # Étape 5 : recettes de la fiche, sauf `--skip-recipes` ou un
  # `installed: false` hérité, que beryl ne retire pas.
  private def self.finish_vm(config_root : String, host : Beryl::Config::ResolvedHost, chain_apply : Bool) : Int32
    ref = Beryl::CLI::AccountUtils.host_ref(host)
    vm_log(4, I18n.t("bootstrap.vm.done", host: host.fqdn))
    inherited = Beryl::Config::Root.load(config_root)
      .resolve(host.short_name, account_hint: host.account_name, domain_hint: host.domain_name)
    if origin = inherited_not_installed(inherited)
      STDERR.puts I18n.t("bootstrap.vm.inherited", file: origin[0], scope: origin[1], ref: ref)
      return chain_apply ? Beryl::CLI::Apply::EXIT_NOT_INSTALLED : EXIT_OK
    end
    return EXIT_OK unless chain_apply
    vm_log(5, I18n.t("bootstrap.vm.sync", ref: ref))
    Beryl::CLI::Apply.run(config_root, ["#{host.account_name}/#{host.domain_name}/#{host.short_name}", "--apply"])
  end

  # Dernières versions par branche ; sans réseau, celle de l'image suffit.
  private def self.vm_latest_releases : Hash(Int32, String)
    Beryl::FreebsdRelease.latest_by_branch
  rescue
    {} of Int32 => String
  end

  private def self.vm_log(step : Int32, message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl bootstrap")} #{Beryl.format_step("#{step} #{message}")}" # i18n: gabarit
  end
end
