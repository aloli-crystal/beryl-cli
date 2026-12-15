require "option_parser"
require "./scope"
require "./option_errors"
require "./fmt"
require "socket"
require "../config"
require "ssh"
require "./account_utils"
require "./dns_apply"
require "./provider_shortcut"
require "./adapter_scope"
require "./config_git"
require "./raid_controller"
require "../i18n"

# Sous-commande `beryl scan <host>` : se connecte au rescue Linux,
# détecte les disques, propose un YAML pour le fichier host.
#
# Forme typique :
#   beryl scan ns3156789.ip-51-83-6.eu --domain=example.net --apply
#
# Après l'écriture de la fiche, PROPOSE de poser les records DNS (forward
# via le dns_provider de la zone) + le reverse IPv4/IPv6 (question, oui par
# défaut), pour ne pas l'oublier (idempotent : un nouveau scan d'un host en
# place ne change rien).
# `--no-dns` s'en passe ; `--dns` reste accepté.
# Défaut : dry-run (affiche le YAML sans rien écrire). Avec `--apply` :
# écrit ~/.config/beryl/<domaine>/<nom>.yml (nom court
# demandé interactivement ou via --hostname).
module Beryl::CLI::Scan
  EXIT_OK           =  0
  EXIT_USAGE        =  1
  EXIT_SSH_FAILED   =  2
  EXIT_UNEXPECTED   =  3
  EXIT_BAD_CREDS    =  4
  EXIT_API_ERROR    =  7
  EXIT_NO_DISKS     = 15
  EXIT_ABORTED      = 16
  EXIT_INSUFFICIENT = 17

  # Un disque physique détecté sur la cible (lsblk -b -d).
  struct Disk
    getter name : String
    getter size_bytes : Int64
    getter model : String
    getter is_ssd : Bool
    getter transport : String

    # Expressions entières : « disk » ou « volume » seuls reconnaîtraient à
    # tort un disque ordinaire (« QEMU HARDDISK » d'un VPS).
    HARDWARE_RAID_MODELS = [
      "adaptec", "avago", "broadcom", "logical volume", "lsi", "megaraid", "microsemi",
      "perc", "smart array", "smartarray", "smartraid", "virtual disk",
    ]

    def initialize(@name, @size_bytes, @model, @is_ssd, @transport)
    end

    def dev_path : String
      "/dev/#{@name}"
    end

    def human_size : String
      case @size_bytes
      when .>= 1_000_000_000_000 then "%.2f TB" % (@size_bytes / 1_000_000_000_000.0)
      when .>= 1_000_000_000     then "%.2f GB" % (@size_bytes / 1_000_000_000.0)
      when .>= 1_000_000         then "%.2f MB" % (@size_bytes / 1_000_000.0)
      else                            "#{@size_bytes} B"
      end
    end

    def kind : String
      @is_ssd ? "SSD/NVMe" : "HDD"
    end

    # Vrai si ce « disque » est en réalité un volume logique présenté par un
    # contrôleur RAID MATÉRIEL (MegaRAID/PERC/Smart Array…), qui masque les
    # disques physiques. L'OS voit alors MOINS de disques que l'inventaire
    # provider — c'est normal (redondance gérée par la carte), pas une panne.
    def hardware_raid? : Bool
      m = @model.downcase
      return true if m =~ /\bmr\d/ # MegaRAID MR9361/MR9363…
      HARDWARE_RAID_MODELS.any? { |s| m.includes?(s) }
    end
  end

  class Aborted < Exception
  end

  # Un pool ZFS déclaré par l'opérateur : nom ZFS, disques alloués,
  # niveau RAID numérique (0|1|5|6|7|10), et `boot: true` pour
  # exactement UN pool (le zroot, pool système — `mountpoint` nil).
  #
  # Convention beryl pour les pools data : l'opérateur tape un nom
  # court (`data`, `cache`, `backup`…), beryl en déduit :
  # - nom ZFS : `z<court>`    (ex: zdata)
  # - mountpoint : `/<court>` (ex: /data)
  #
  # Cette convention élimine le besoin de deux prompts séparés
  # (nom pool + mountpoint) et aligne le nom ZFS sur le mountpoint
  # pour un debug plus facile (`zpool list` ↔ `df -h`).
  record PoolSpec,
    name : String,
    disks : Array(Disk),
    raid : Int32,
    boot : Bool,
    mountpoint : String? = nil do
    # Constructeur « pool data » : nom court → pool `z<court>` +
    # mountpoint `/<court>`, `boot: false`.
    def self.data(short_name : String, disks : Array(Disk), raid : Int32) : PoolSpec
      new(
        name: "z#{short_name}",
        disks: disks,
        raid: raid,
        boot: false,
        mountpoint: "/#{short_name}",
      )
    end

    # Constructeur « pool boot zroot » : nom fixe, pas de mountpoint
    # (pool système, l'installeur gère le root-fs).
    def self.zroot(disks : Array(Disk), raid : Int32) : PoolSpec
      new(name: "zroot", disks: disks, raid: raid, boot: true)
    end
  end

  def self.run(config_root : String, args : Array(String)) : Int32
    write_auto = false
    write_path : String? = nil
    disks_flag : String? = nil
    raid_flag : String? = nil
    # Pools additionnels en ligne de commande (répétable). Format :
    # `NAME:DISKS:RAID` — ex : `--pool=zdata:sda,sdb,sdc,sdd:10`.
    # Le zroot reste piloté par `--disks` + `--raid` (rétrocompat).
    pool_specs = [] of String
    hostname_flag : String? = nil
    zone_flag : String? = nil
    provider_override : String? = nil
    server_id_flag : String? = nil
    dns_setup = true
    dry_run = true
    account_hint : String? = nil
    domain_hint : String? = nil
    non_interactive = false
    no_commit = false
    discover = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl scan <host> [options]"
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-P NAME", "--provider=NAME", I18n.t("common.option.provider")) { |v| provider_override = v }
      p.on("-I ID", "--server-id=ID", I18n.t("scan.option.server-id")) { |v| server_id_flag = v }
      p.on("--apply", I18n.t("scan.option.apply")) { dry_run = false; write_auto = true }
      p.on("-W PATH", "--write-to=PATH", I18n.t("scan.option.write-to")) { |v| write_path = File.expand_path(v, home: true); dry_run = false }
      p.on("-k LIST", "--disks=LIST", I18n.t("scan.option.disks")) { |v| disks_flag = v }
      p.on("-r N", "--raid=N", I18n.t("scan.option.raid")) { |v| raid_flag = v }
      p.on("--pool=SPEC", I18n.t("scan.option.pool")) { |v| pool_specs << v }
      p.on("-H NAME", "--hostname=NAME", I18n.t("scan.option.hostname")) { |v| hostname_flag = v }
      p.on("--host=NAME", I18n.t("scan.option.host")) { |v| hostname_flag = v }
      p.on("-z ZONE", "--zone=ZONE", I18n.t("scan.option.zone")) { |v| zone_flag = v }
      p.on("-D", "--dns", I18n.t("scan.option.dns")) { dns_setup = true }
      p.on("--no-dns", I18n.t("scan.option.no-dns")) { dns_setup = false }
      p.on("-N", "--non-interactive", I18n.t("scan.option.non-interactive")) { non_interactive = true }
      p.on("--no-commit", I18n.t("scan.option.no-commit")) { no_commit = true }
      p.on("--discover", I18n.t("scan.option.discover")) { discover = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    unless discover
      if code = Beryl::CLI::Scope.fan_out("scan", config_root, all_args, positional) { |a| run(config_root, a) }
        return code
      end
    end

    # `--discover <société>` : découverte de parc OVH → squelettes host.yml.
    # Court-circuite le flux normal (qui exige un <host> + rescue).
    if discover
      account = account_hint || positional.first?
      unless account
        STDERR.puts "beryl : `--discover` exige une société (positionnel « <société> » ou --account=NOM)."
        return EXIT_USAGE
      end
      return discover_servers(Beryl::Config::Root.load(config_root), config_root, account, domain_hint, non_interactive, dry_run)
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl scan <host>"
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)

    # Raccourci UX : `beryl scan acme/<ID> --provider=<name>`. Même
    # logique que `beryl rescue` — voir src/beryl/cli/provider_shortcut.cr.
    #
    # On mémorise la zone Scaleway découverte par le shortcut pour
    # l'écrire dans le YAML : sinon le fichier sortirait avec
    # `scaleway.server_id` mais sans `scaleway.zone`, et tout appel
    # ultérieur retomberait sur la zone par défaut du shard
    # (fr-par-2) → 404 si le serveur est ailleurs.
    shortcut_zone : String? = nil
    if (po = provider_override) && (acct = account_hint)
      root.env_file.apply_all_to_env(acct, overwrite: true)
      registered = Beryl::Adapter.find(po) || raise Beryl::Adapter::UnknownAdapter.new(po, Beryl::Adapter.names)
      shortcut = registered.class.new
      resolved = Beryl::CLI::ProviderShortcut.resolve(host_name, shortcut)
      if resolved
        log Beryl::CLI::ProviderShortcut.message(shortcut, host_name, resolved)
        host_name = resolved[:ip]
        server_id_flag ||= resolved[:server_id]
        shortcut_zone = resolved[:zone]
      end
    end

    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)

    Beryl.log_host = host.short_name
    host.apply_all_credentials_to_env!

    effective_provider = provider_override || host.provider
    # Référence du serveur chez son hébergeur (fiche, --server-id, sinon
    # recherche par son IP publique) et son inventaire (gamme, matériel),
    # AVANT le scan des disques : une référence introuvable se demande
    # tout de suite. INDISPENSABLE : sans référence, le bootstrap ne peut
    # pas repasser le serveur sur son disque → il revient en rescue (cf.
    # garde-fou bootstrap).
    scan_ref, scan_inventory = provider_facts(host, provider_override, server_id_flag, shortcut_zone)
    unless scan_ref
      asked = ask_ref(host, provider_override, non_interactive)
      return EXIT_USAGE if asked == false
      scan_ref = asked.as?(Beryl::Adapter::ServerRef)
    end

    # Scan disques. En simulation, la lecture est la même (ssh en lecture
    # seule, sans question ni known_hosts), mais elle ne fait JAMAIS
    # échouer la commande : rescue injoignable → on le dit, et le reste de
    # la simulation s'affiche (cf. `preview_disks`).
    disks = [] of Disk
    unless dry_run
      conn = host.rescue_connection
      # On affiche la clé privée qui sera tentée : quand SSH échoue
      # en « Permission denied (publickey) », l'opérateur doit pouvoir
      # vérifier d'un coup d'œil que la clé publique correspondante
      # est bien déposée côté provider (projet Scaleway, clé SSH OVH,
      # slot IAM Dedibox…).
      key = host.identity_file || "(aucune, résolution échouera)"
      log "1 connexion SSH à #{Beryl.format_ssh_target(host)} (user=#{conn.user}, port=#{conn.port}, key=#{key})..."
      disks = read_disks(conn)
      system = read_system_disks(conn)
      show_disks(host, disks, system, scan_inventory)

      # RAID matériel : proposer (option 2/3) de (re)configurer la carte —
      # MÊME quand l'OS ne présente AUCUN disque (disques en « Unconfigured
      # Good » après une reconfig interrompue → un VD ou un JBOD les
      # réexpose). Reconfig + reboot auto → re-scan → `disks` reflète le
      # nouveau layout. Refus du reboot auto → nil → arrêt (reboot manuel).
      reconfigured = maybe_reconfigure_raid(conn, host, disks, non_interactive)
      return EXIT_OK unless reconfigured
      # Après un redémarrage du rescue, les noms ont pu changer.
      system = read_system_disks(conn) if reconfigured != disks
      disks = installable_disks(reconfigured, system)

      if disks.empty?
        STDERR.puts "beryl : aucun disque physique détecté sur #{host.fqdn}"
        return EXIT_NO_DISKS
      end
    end

    # Nom court du host : le DNS (posé après l'écriture) reprend CE nom, la
    # fiche et les records portent donc le même. (Copie locale : `hostname_flag`,
    # capturé par le parseur, ne se restreint pas à String.)
    flag_short = hostname_flag
    short = flag_short || default_hostname(host.fqdn)

    # En dry-run, on s'arrête ici : disques lus si le rescue répond, plan
    # DNS si --dns, puis ce que ferait `--apply`. La simulation LIT et
    # EXPLIQUE, elle n'écrit rien (ni fiche, ni DNS).
    if dry_run
      target = resolve_write_target(write_path, write_auto, config_root, host.account_name, host.domain_name, short,
        existing: host.virtual ? nil : host.node.source_path)
      effective_provider = provider_override || host.provider
      preview_disks(host, scan_inventory)
      # Plan DNS (aucun appel d'API en dry-run).
      run_dns(host, short, zone_flag, true, non_interactive, scan_ref) if dns_setup
      STDERR.puts
      STDERR.puts "DRY-RUN : actions `beryl scan` prévues :"
      STDERR.puts "  - Provider résolu : #{effective_provider || "(non résolu)"}"
      STDERR.puts "  - Hostname cible : #{short}.#{host.domain_name}"
      STDERR.puts "  - RAID : #{raid_flag || "demandé interactivement"}"
      if target
        STDERR.puts "  - Écriture YAML dans : #{target}"
      else
        STDERR.puts "  - YAML affiché à l'écran (dry-run — --apply ou --write-to pour écrire)"
      end
      STDERR.puts "  - DNS : proposé après l'écriture (question ; forward, reverse, rename)" if dns_setup
      STDERR.puts "DRY-RUN : aucune action exécutée."
      # Afficher la commande à relancer avec --hostname=<short> pour
      # éviter le prompt interactif au 2e lancement.
      extras = [] of String
      unless all_args.any? { |a| a.starts_with?("--hostname") || a == "-H" }
        extras << "--hostname=#{short}"
      end
      STDERR.puts "Pour exécuter : #{Beryl.rerun_hint("scan", all_args, extras, replace_host: {raw, Beryl::CLI::AccountUtils.host_ref(host)})}"
      return EXIT_OK
    end

    # Construction multi-pool :
    #   1. zroot (obligatoire) : soit `--disks` + `--raid`, soit prompt.
    #   2. Pools additionnels : soit `--pool=NAME:DISKS:RAID` répétés,
    #      soit boucle interactive tant qu'il reste des disques.
    remaining = disks.dup
    zroot_disks = pick_disks_for("zroot", remaining, disks_flag, non_interactive)
    zroot_raid = pick_raid_for("zroot", zroot_disks.size, raid_flag, non_interactive)
    pools = [PoolSpec.zroot(zroot_disks, zroot_raid)]
    remaining = remaining.reject { |d| zroot_disks.includes?(d) }

    if !pool_specs.empty?
      # Mode non-interactif (ou complémentaire) : parse les --pool CLI.
      # Format : SHORTNAME:DISKS:RAID → pool z<short>, mountpoint /<short>.
      pool_specs.each do |spec|
        parsed = parse_pool_spec(spec, remaining)
        pools << parsed
        remaining = remaining.reject { |d| parsed.disks.includes?(d) }
      end
    elsif !non_interactive
      # Mode interactif : tant qu'il reste des disques, propose un pool.
      # L'opérateur tape un nom court (`data`, `cache`…) et beryl en
      # déduit le pool ZFS (`zdata`) + le mountpoint (`/data`).
      # La convention est rappelée à CHAQUE itération (pas seulement
      # la première) pour qu'elle reste sous les yeux de l'opérateur.
      while !remaining.empty?
        STDERR.puts
        STDERR.puts "Pool de données ZFS additionnel :"
        STDERR.puts "  Convention beryl : le nom que vous tapez (ex: data) sera utilisé"
        STDERR.puts "  pour créer le pool ZFS `zdata` monté sur `/data`. De même pour"
        STDERR.puts "  `cache` → `zcache` sur `/cache`, `backup` → `zbackup` sur `/backup`."
        STDERR.puts
        STDERR.puts "Disques non affectés à un pool :"
        STDERR.puts disks_table(remaining)
        STDERR.puts
        declared = pools.map(&.name)
        pool_short = ask_pool_short_name(declared)
        break unless pool_short
        chosen = pick_disks_for("z#{pool_short}", remaining, nil, false)
        raid = pick_raid_for("z#{pool_short}", chosen.size, nil, false)
        pools << PoolSpec.data(pool_short, chosen, raid)
        remaining = remaining.reject { |d| chosen.includes?(d) }
      end
    end

    # Miroirs : modèles de disques alternés (RAID 10) et miroirs d'un seul
    # modèle signalés, cf. `mix_models`.
    pools = mix_models(pools, disks)

    yaml = render_yaml(host, short, pools,
      provider_override: provider_override, ref: scan_ref, inventory: scan_inventory, auto_disk: host.vps? && disks.size == 1)
    target = resolve_write_target(write_path, write_auto, config_root, host.account_name, host.domain_name, short,
      existing: host.virtual ? nil : host.node.source_path)

    if target
      if File.exists?(target)
        # Fusion plutôt qu'écrasement : scan ne possède QUE
        # provider/service_name/disques/raid ; on préserve le
        # reste (apply_recipes, proxy_jump, ssh_host, freebsd.users…).
        merged = begin
          merge_scan_into(File.read(target), yaml)
        rescue
          nil # YAML existant illisible → on retombe sur l'écrasement explicite
        end
        if merged.nil?
          if non_interactive
            STDERR.puts "beryl : #{target} existe et n'est pas un YAML lisible (refus en --non-interactive)"
            return EXIT_USAGE
          end
          ans = ask("#{target} existe (illisible en YAML). Écraser ENTIÈREMENT ? [o/N] : ", default: "N")
          unless ans.downcase.starts_with?("o") || ans.downcase.starts_with?("y")
            STDERR.puts "beryl : abandon, fichier conservé"
            return EXIT_ABORTED
          end
        else
          dropped = dropped_pools(File.read(target), pools)
          STDERR.puts I18n.t("scan.disks.pools_dropped", names: dropped.join(", ")) unless dropped.empty?
          unless non_interactive
            ans = ask("#{target} existe — mettre à jour (fusion ; vos apply_recipes/proxy_jump sont préservés) ? [O/n] : ", default: "O")
            if ans.downcase.starts_with?("n")
              STDERR.puts "beryl : abandon, fichier conservé"
              return EXIT_ABORTED
            end
          end
          yaml = merged
        end
      end
      Dir.mkdir_p(File.dirname(target))
      Beryl::CLI::Fmt.write(target, yaml)
      log "2 YAML écrit dans #{target}"
      zroot_raid = pools.find(&.boot).try(&.raid) || 0
      Beryl::CLI::ConfigGit.commit(
        [target],
        "scan : #{short}.#{host.domain_name} (#{pools.sum(&.disks.size)} disques, zroot raid#{zroot_raid})",
        no_commit,
      )
      if dns_setup && dns_wanted?("#{short}.#{host.domain_name}", non_interactive)
        run_dns(host, short, zone_flag, false, non_interactive, scan_ref)
      end
      log "Prochaine étape : beryl bootstrap #{host.account_name}/#{short}.#{host.domain_name}"
    else
      STDERR.puts "--- YAML suggéré (placez dans #{config_root}/#{host.account_name}/#{host.domain_name}/#{short}.host.yml) ---"
      print yaml
      STDERR.puts "--- fin ---"
      STDERR.puts
      STDERR.puts "Pour écrire ce YAML automatiquement à l'emplacement indiqué :"
      STDERR.puts "  #{rerun_with_write(all_args, short, raw, Beryl::CLI::AccountUtils.host_ref(host))}"
    end
    EXIT_OK
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::AmbiguousHost
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::Config::Root::UnknownDomain
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : SSH::CommandFailed
    STDERR.puts "beryl : SSH échoué sur le rescue — #{ex.message}"
    if ex.message.try(&.includes?("Permission denied"))
      STDERR.puts
      STDERR.puts "  Diagnostic : la clé privée n'est pas autorisée par le rescue."
      STDERR.puts "  Vérifiez que la clé publique correspondante est déposée côté provider :"
      STDERR.puts "    - Dedibox  : injection IAM automatique en rescue — vérifier que beryl a fait le promote 4/4"
      STDERR.puts "    - OVH      : https://www.ovh.com → Serveurs → Clés SSH (puis `ovh.ssh_key_name`)"
      STDERR.puts "    - Scaleway : https://console.scaleway.com → IAM → SSH keys (org-wide)"
    end
    EXIT_SSH_FAILED
  rescue Aborted
    STDERR.puts "beryl : abandon"
    EXIT_ABORTED
  rescue ex : Beryl::Adapter::Forbidden
    # La clé d'API n'a pas les droits que beryl demande : elle se
    # régénère, avec ces droits, par `add-provider --regen-credentials`.
    STDERR.puts I18n.t("common.error", message: ex.message)
    provider = Beryl::Adapter.find(ex.adapter).try(&.provider_name) || ex.adapter
    STDERR.puts I18n.t("scan.regen_hint", provider: provider, account: host.try(&.account_name) || account_hint || "<société>") # i18n: format
    EXIT_BAD_CREDS
  rescue ex : Beryl::Adapter::AuthError
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_BAD_CREDS
  rescue ex : Beryl::Adapter::ApiError
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_API_ERROR
  rescue ex : Beryl::Adapter::Error
    STDERR.puts I18n.t("common.error", message: ex.message)
    EXIT_USAGE
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  def self.read_disks(conn : SSH::Connection) : Array(Disk)
    result = conn.exec("lsblk -b -d -n -o NAME,SIZE,MODEL,ROTA,TRAN,VENDOR 2>/dev/null | cat")
    parse_lsblk(result.stdout)
  end

  # Disques du système EN COURS (le rescue) : ceux qui portent `/`, `/boot`
  # ou le support d'un système « live ». Le rescue d'un VPS occupe son
  # propre disque virtuel, à côté du vrai. Remonte des systèmes de fichiers
  # vers les disques entiers (`lsblk -s`), au travers des partitions, md et
  # LVM. Rescue en mémoire ou par le réseau : aucun.
  SYSTEM_DISKS_COMMAND = <<-'SH'
    for m in / /boot /lib/live/mount/medium /run/live/medium; do
      src=$(findmnt -nvo SOURCE "$m" 2>/dev/null | head -n 1)
      case "$src" in /dev/*) lsblk -nrso NAME,TYPE "$src" 2>/dev/null ;; esac
    done; true
    SH

  def self.read_system_disks(conn : SSH::Connection) : Set(String)
    parse_system_disks(conn.exec(SYSTEM_DISKS_COMMAND, raise_on_error: false).stdout)
  end

  def self.parse_system_disks(output : String) : Set(String)
    output.each_line.map(&.split).select { |t| t.size == 2 && t[1] == "disk" }.map(&.first).to_set
  end

  # Ceux de `paths` (disque entier, partition ou lien /dev/disk/by-id) qui
  # sont sur un disque du système en cours : jamais à effacer ni à installer.
  def self.on_system_disks(conn : SSH::Connection, paths : Array(String)) : Array(String)
    system = read_system_disks(conn)
    return [] of String if system.empty?
    paths.select do |path|
      parents = conn.exec("lsblk -nrso NAME,TYPE #{Process.quote(path)} 2>/dev/null", raise_on_error: false).stdout
      parse_system_disks(parents).intersects?(system)
    end
  end

  # VPS sans disque dans sa fiche : le seul disque du rescue qui ne porte pas
  # le système en cours devient celui du pool boot. Aucun, ou plusieurs : le
  # message du refus est rendu, rien n'est choisi.
  def self.find_rescue_disk(host : Beryl::Config::ResolvedHost, conn : SSH::Connection) : String?
    system = read_system_disks(conn)
    found = read_disks(conn).reject { |d| system.includes?(d.name) }
    return I18n.t("scan.disks.auto_none", host: host.fqdn) if found.empty?
    if found.size > 1
      names = found.map { |d| "#{d.dev_path} (#{d.human_size})" }.join(", ")
      return I18n.t("scan.disks.auto_many", names: names, host: host.fqdn)
    end
    disk = found.first
    host.rescue_disk = disk.dev_path
    STDERR.puts I18n.t("scan.disks.auto_found", name: disk.dev_path, size: disk.human_size, model: disk.model)
    nil
  end

  # Disques proposés à l'installation : sans ceux du système en cours, sauf
  # s'il n'en reste aucun autre (le choix revient alors à l'opérateur).
  def self.installable_disks(disks : Array(Disk), system : Set(String)) : Array(Disk)
    others = disks.reject { |d| system.includes?(d.name) }
    others.empty? ? disks : others
  end

  # Tableau des disques, puis ce qu'il faut en savoir avant de choisir.
  private def self.show_disks(host : Beryl::Config::ResolvedHost, disks : Array(Disk), system : Set(String),
                              inventory : Beryl::Adapter::Inventory?) : Nil
    return if disks.empty?
    STDERR.puts
    STDERR.puts I18n.t("scan.disks.title", host: host.fqdn)
    STDERR.puts disks_table(disks, system)
    if note = system_disks_note(disks, system)
      STDERR.puts
      STDERR.puts note
    end
    if (warning = inventory.try(&.disks).try { |inv| disk_inventory_warning(inv, disks) })
      STDERR.puts
      STDERR.puts warning
    end
    STDERR.puts
  end

  def self.system_disks_note(disks : Array(Disk), system : Set(String)) : String?
    found = disks.select { |d| system.includes?(d.name) }
    return if found.empty?
    names = found.map(&.name).join(", ")
    found.size == disks.size ? I18n.t("scan.disks.system_only", names: names) : I18n.t("scan.disks.system_excluded", names: names)
  end

  # Simulation : lit les disques si le rescue répond. Une lecture impossible
  # se signale, sans faire échouer la simulation.
  private def self.preview_disks(host : Beryl::Config::ResolvedHost, inventory : Beryl::Adapter::Inventory?) : Nil
    conn = host.rescue_connection
    log I18n.t("scan.disks.reading", target: Beryl.format_ssh_target(host))
    disks = read_disks(conn)
    if disks.empty?
      STDERR.puts I18n.t("scan.disks.none", host: host.fqdn)
    else
      show_disks(host, disks, read_system_disks(conn), inventory)
    end
  rescue ex : SSH::CommandFailed
    STDERR.puts I18n.t("scan.disks.unreadable", host: host.short_name, error: ex.result.stderr.strip.presence || ex.message)
  end

  def self.parse_lsblk(output : String) : Array(Disk)
    disks = [] of Disk
    output.each_line do |raw|
      line = raw.strip
      next if line.empty?
      tokens = line.split(/\s+/)
      next if tokens.size < 3
      name = tokens[0]
      next if name.starts_with?("zram") || name.starts_with?("loop") || name.starts_with?("sr")
      size = tokens[1].to_i64?
      next unless size
      next if size < 1_000_000_000

      rota = nil
      rota_idx = nil
      (tokens.size - 1).downto(2) do |i|
        if tokens[i] == "0" || tokens[i] == "1"
          rota_idx = i
          break
        end
      end
      model_parts = [] of String
      tran = ""
      vendor = ""
      if rota_idx
        rota = tokens[rota_idx] == "0"
        model_parts = tokens[2...rota_idx]
        after = tokens[(rota_idx + 1)..]
        tran = after[0]? || ""
        vendor = after[1..]?.try(&.join(" ")) || ""
      else
        model_parts = tokens[2..]
      end
      model = model_parts.join(" ").strip
      model = "#{vendor} #{model}".strip unless vendor.empty?
      is_ssd = rota.nil? ? false : rota
      disks << Disk.new(
        name: name,
        size_bytes: size,
        model: model.empty? ? "(inconnu)" : model,
        is_ssd: is_ssd,
        transport: tran,
      )
    end
    disks
  end

  # Croise l'inventaire disques DÉCLARÉ par le provider (API matériel) avec
  # les disques réellement vus par l'OS. Retourne un message d'alerte si
  # l'OS en voit MOINS (cas typique : disque défaillant non énuméré, qui
  # fait stagner le firmware au boot), sinon nil. Pur → testable.
  def self.disk_inventory_warning(inv : Beryl::DiskInventory, detected : Array(Disk)) : String?
    det_total = detected.size
    return unless det_total < inv.total
    det_flash = detected.count(&.is_ssd)
    det_spin = det_total - det_flash

    # RAID MATÉRIEL : un contrôleur (MegaRAID/PERC/Smart Array…) agrège les
    # disques physiques en volumes logiques → l'OS en voit moins, c'est
    # ATTENDU. On rassure au lieu d'alarmer, et beryl utilise le(s) volume(s)
    # présenté(s) (la redondance est gérée par la carte).
    if ctrl = detected.find(&.hardware_raid?)
      return String.build do |io|
        io << "ℹ RAID matériel détecté (#{ctrl.model}) : le provider déclare "
        io << "#{inv.total} disque(s) physique(s), agrégés par le contrôleur en "
        io << "#{det_total} volume(s) logique(s).\n"
        io << "   C'est NORMAL — beryl utilisera le(s) volume(s) présenté(s) "
        io << "(redondance assurée par la carte RAID). Choisissez `#{ctrl.name}` pour zroot."
      end
    end

    String.build do |io|
      io << "⚠ ATTENTION : le provider déclare #{inv.total} disque(s)"
      io << " (#{inv.flash} SSD/NVMe + #{inv.spinning} HDD)" if inv.flash + inv.spinning == inv.total
      io << ", mais l'OS n'en voit que #{det_total}"
      io << " (#{det_flash} SSD/NVMe + #{det_spin} HDD).\n"
      io << "   Un disque est peut-être DÉFAILLANT et non énuméré par l'OS — le firmware\n"
      io << "   peut alors bloquer ~60 s par tentative au boot (serveur instable / retombe\n"
      io << "   en rescue). Vérifiez `dmesg | grep -iE 'nvme|ata|pcie'` AVANT de bootstrapper."
    end
  end

  # Propose la reconstruction RAID quand un contrôleur matériel est détecté.
  # Retourne `true` si une reconfiguration a EU LIEU (→ le caller s'arrête :
  # disques modifiés, reboot rescue + re-scan requis), `false` si on continue
  # le scan normalement (option « volume tel quel », non-interactif, ou pas de
  # `storcli_url`).
  # Retourne les disques À UTILISER pour la suite du scan :
  #   - les disques d'origine si pas de RAID matériel, non-interactif, pas de
  #     `storcli_url`, ou option 1 (volume tel quel) ;
  #   - les disques RE-SCANNÉS après reconfig + reboot auto (option 2/3) ;
  #   - nil si l'opérateur reconstruit mais refuse le reboot auto → le caller
  #     s'arrête (reboot manuel + relance requis).
  private def self.maybe_reconfigure_raid(conn : SSH::Connection, host : Beryl::Config::ResolvedHost, disks : Array(Disk), non_interactive : Bool) : Array(Disk)?
    return disks if non_interactive
    # Proposer la (re)config dès qu'un contrôleur RAID est PRÉSENT — même si
    # l'OS voit déjà des disques bruts (carte en JBOD) : on peut vouloir
    # RECRÉER un volume matériel. Détection : volume HW visible (rapide) OU
    # contrôleur sur le bus PCI (`lspci`, couvre le cas JBOD).
    return disks unless disks.any?(&.hardware_raid?) || Beryl::CLI::RaidController.present?(conn)

    url = host.storcli_url
    unless url
      STDERR.puts "  (reconfiguration RAID indisponible : `storcli_url` non configuré — voir _default.yml)"
      return disks
    end

    STDERR.puts
    if disks.empty?
      STDERR.puts "Contrôleur RAID présent, mais l'OS ne voit AUCUN disque"
      STDERR.puts "(disques probablement en « Unconfigured Good » après une reconfig interrompue —"
      STDERR.puts " un JBOD ou un nouveau volume va les réexposer)."
    end
    STDERR.puts "Contrôleur RAID matériel présent. Que faire des disques ?"
    STDERR.puts "  1) Utiliser tels quels (ce que l'OS voit ci-dessus)" unless disks.empty?
    STDERR.puts "  2) (Re)configurer en JBOD → ZFS gère le RAID"
    STDERR.puts "  3) (Re)créer un volume RAID matériel à un niveau choisi"
    default = disks.empty? ? "2" : "1"
    case ask("Choix [1/2/3] (défaut #{default}) : ", default: default).strip
    when "2"
      cid = prepare_storcli(conn, url)
      Beryl::CLI::RaidController.to_jbod!(conn, cid)
      after_raid_reconfig(conn, host, "JBOD (disques bruts pour ZFS)")
    when "3"
      cid = prepare_storcli(conn, url)
      # Nombre de disques = ce que voit le CONTRÔLEUR (storcli), pas l'OS :
      # robuste qu'on parte d'un volume (1 disque OS), du JBOD (N) ou de rien.
      slots = Beryl::CLI::RaidController.drive_slots(conn, cid)
      raise "aucun disque physique listé par storcli (/c#{cid}/eall/sall show)" if slots.empty?
      level = ask_until_valid("Niveau RAID matériel (0|1|5|6|10) pour #{slots.size} disque(s) : ", default: "10") do |a|
        n = validate_raid!(a)
        raise ArgumentError.new("le contrôleur ne gère pas RAID #{n} (matériel : 0, 1, 5, 6, 10)") unless [0, 1, 5, 6, 10].includes?(n)
        Beryl::CLI::RaidController.validate_drive_count!(n, slots.size)
        n
      end
      Beryl::CLI::RaidController.recreate_on!(conn, cid, slots, level)
      after_raid_reconfig(conn, host, "nouveau volume RAID#{level}")
    else
      disks # option 1 : tels quels, le scan continue avec ces disques
    end
  end

  # Récupère storcli dans le rescue + résout le contrôleur. Lève si KO.
  private def self.prepare_storcli(conn : SSH::Connection, url : String) : Int32
    STDERR.puts "  → récupération de storcli dans le rescue…"
    raise "téléchargement/exécution de storcli a échoué (storcli_url correct ? rescue avec curl ?)" unless Beryl::CLI::RaidController.fetch(conn, url)
    cid = Beryl::CLI::RaidController.controller_id(conn)
    raise "aucun contrôleur RAID vu par storcli" unless cid
    STDERR.puts "  → contrôleur /c#{cid} (opération destructive)…"
    cid
  end

  # Après reconfig : propose le reboot AUTO du rescue (le netboot OVH reste
  # en rescue). Si accepté → reboot + attente + re-scan, retourne les
  # nouveaux disques. Si refusé → instructions manuelles + nil (stop).
  private def self.after_raid_reconfig(conn : SSH::Connection, host : Beryl::Config::ResolvedHost, what : String) : Array(Disk)?
    STDERR.puts
    STDERR.puts "✅ Contrôleur reconfiguré : #{what}."
    if ask("Rebooter le rescue et reprendre le scan automatiquement ? [O/n] : ", default: "O").downcase.starts_with?("n")
      STDERR.puts "   → rebootez le rescue (manager OVH → rescue → redémarrer), puis relancez `beryl scan #{host.fqdn} --apply`."
      return
    end
    reboot_rescue_and_rescan(conn)
  end

  # Reboote le rescue et attend son retour (le netboot OVH reste en rescue),
  # puis re-lit les disques (ré-énumérés). Lève si le rescue ne revient pas.
  private def self.reboot_rescue_and_rescan(conn : SSH::Connection) : Array(Disk)
    log "reboot du rescue (le netboot OVH reste en rescue)…"
    conn.exec("( sleep 2 ; reboot ) >/dev/null 2>&1 &", raise_on_error: false)
    # Laisser l'ancien rescue tomber avant de poller, sinon le 1er lsblk
    # réussit sur la session encore vivante → fausse détection.
    sleep 30.seconds
    log "attente du retour du rescue + ré-énumération des disques (~2-6 min)…"
    start = Time.instant
    last_log = start
    loop do
      elapsed = (Time.instant - start).total_seconds.to_i
      raise "le rescue n'est pas revenu en SSH après #{elapsed}s — rebootez-le et relancez `beryl scan`." if elapsed > 600

      if conn.exec("lsblk -dn 2>/dev/null", raise_on_error: false).success?
        disks = read_disks(conn)
        log "rescue revenu après #{elapsed}s — #{disks.size} disque(s) ré-énumérés :"
        STDERR.puts disks_table(disks)
        return disks
      end

      if (Time.instant - last_log).total_seconds >= 35
        log "toujours en attente du rescue… (#{elapsed}s écoulées)"
        last_log = Time.instant
      end
      sleep 10.seconds
    end
  end

  def self.disks_table(disks : Array(Disk), system : Set(String) = Set(String).new) : String
    disks.map_with_index do |d, i|
      "  ##{(i + 1).to_s.rjust(2)}  #{d.name.ljust(8)}  #{d.human_size.rjust(10)}  #{d.kind.ljust(9)}  #{d.transport.ljust(6)}  #{d.model}#{"  ← #{I18n.t("scan.disks.system_mark")}" if system.includes?(d.name)}"
    end.join('\n')
  end

  # Regex des noms de pool ZFS autorisés : commence par une lettre
  # minuscule, suivie de lettres/chiffres/underscore. Convention
  # standard ZFS — évite les caractères qui poseraient problème
  # en shell ou dans un YAML (espaces, tirets, majuscules…).
  POOL_NAME_RX = /\A[a-z][a-z0-9_]*\z/

  # Noms courts qui, s'ils étaient acceptés, produiraient un pool
  # `z<nom>` monté sur `/<nom>` — lequel écraserait un dossier
  # système FreeBSD de premier niveau et casserait l'OS
  # (bootloader, configuration, binaires, runtime).
  #
  # Liste dérivée d'un `ls -l /` sur FreeBSD 15 après install
  # fraîche. Ajouter ici tout nouveau top-level qui apparaîtrait
  # dans une version future.
  #
  # `root` figure à part (refusé avec un message dédié « réservé
  # au pool boot `zroot` ») par `ask_pool_short_name` et
  # `parse_pool_spec`.
  FREEBSD_RESERVED_MOUNTPOINTS = %w[
    bin boot dev etc home lib libexec media mnt net
    proc rescue sbin sys tmp usr var zroot
  ]

  # Boucle interactive « demande / valide » : appelle `ask`, exécute
  # le bloc sur la réponse, re-prompte sur `ArgumentError` avec le
  # message de l'erreur. Permet de garder l'opérateur dans le flow
  # sur une typo plutôt que de faire sortir `beryl scan` en
  # EXIT_UNEXPECTED. `Aborted` (réponse vide délibérée) remonte.
  private def self.ask_until_valid(prompt : String, default : String, & : String -> T) : T forall T
    loop do
      ans = ask(prompt, default: default)
      begin
        return yield(ans)
      rescue ex : ArgumentError
        STDERR.puts "  beryl : #{ex.message}"
        STDERR.puts
      end
    end
  end

  # Demande un nom court de pool data à l'opérateur (`data`, `cache`,
  # `backup`…) — beryl préfixe ensuite automatiquement en `z<court>`
  # et pose le mountpoint `/<court>`. Refuse :
  #
  #   - un format invalide (regex `POOL_NAME_RX`)
  #   - le nom `root` (réservé au pool boot `zroot`)
  #   - un nom déjà déclaré (comparaison sur le nom ZFS complet `z<court>`)
  #
  # Retourne `nil` si l'opérateur tape [Entrée] (signal « stop la
  # boucle multi-pool »).
  private def self.ask_pool_short_name(already_declared : Array(String)) : String?
    ask_until_valid(
      "Nom du point de montage (ex: data → pool zdata + mountpoint /data) ou [Entrée] pour terminer : ",
      default: "",
    ) do |ans|
      stripped = ans.strip
      # Chaîne vide = signal d'arrêt, pas une erreur.
      next if stripped.empty?
      validate_pool_name!(stripped)
      if stripped == "root"
        raise ArgumentError.new(
          "le nom `root` est réservé au pool boot `zroot` — choisissez autre chose " \
          "(ex: data, cache, backup)"
        )
      end
      full_name = "z#{stripped}"
      if already_declared.includes?(full_name)
        raise ArgumentError.new(
          "pool #{full_name.inspect} déjà déclaré (déjà posés : #{already_declared.join(", ")})"
        )
      end
      stripped
    end
  end

  # Valide le nom court d'un pool ZFS (sans préfixe `z`). Lève
  # `ArgumentError` avec un message explicite sur quoi l'opérateur
  # aurait dû taper. Utilisé à la fois côté interactif
  # (`ask_pool_short_name`) et côté CLI (`parse_pool_spec`).
  #
  # Deux checks :
  #   1. Format regex (lettre minuscule + [a-z0-9_]*).
  #   2. Noms réservés qui écraseraient un dossier système FreeBSD
  #      de premier niveau (/bin, /etc, /usr, /var, /tmp, /boot…)
  #      et casseraient l'OS. Sécurité : mieux vaut refuser que
  #      laisser l'opérateur saboter son FreeBSD au prochain boot.
  def self.validate_pool_name!(name : String) : Nil
    unless name.matches?(POOL_NAME_RX)
      raise ArgumentError.new(
        "nom invalide : #{name.inspect} (attendu : commence par une lettre, " \
        "uniquement minuscules/chiffres/underscore, ex: data, cache, backup01)"
      )
    end
    if FREEBSD_RESERVED_MOUNTPOINTS.includes?(name)
      raise ArgumentError.new(
        "nom réservé : #{name.inspect} — écraserait le dossier système FreeBSD `/#{name}` " \
        "et casserait l'OS. Choisissez un nom libre (ex: data, save, cache, backup). " \
        "Dossiers réservés : /#{FREEBSD_RESERVED_MOUNTPOINTS.join(", /")}."
      )
    end
  end

  # Sélection des disques pour un pool donné (`zroot`, `zdata`, …).
  # Le nom du pool apparaît dans le prompt pour que l'opérateur sache
  # toujours dans quelle « case » il travaille.
  #
  # Format des messages (norme beryl) :
  #   - options entre parenthèses `(…)`
  #   - défaut entre crochets `[défaut : X]` avec espaces français
  #     autour des `:`
  #
  # En mode flag (`--disks=…` ou `--pool=…`) : `resolve_disk_selection`
  # lève `ArgumentError` sur saisie invalide, qui remonte jusqu'à
  # `run()` (pas de re-prompt possible pour un flag).
  # En mode interactif : `ask_until_valid` re-prompte sur
  # `ArgumentError` avec message, seul `Aborted` (réponse vide)
  # termine.
  private def self.pick_disks_for(pool_name : String, candidates : Array(Disk), flag : String?, non_interactive : Bool) : Array(Disk)
    return resolve_disk_selection(candidates, flag) if flag
    # Un seul disque : rien à choisir, on ne pose pas la question.
    if candidates.size == 1
      STDERR.puts "  → #{pool_name} : un seul disque disponible, #{candidates.first.name} retenu."
      return candidates.dup
    end
    raise "--non-interactive requiert --disks=LIST (ou --pool=NAME:DISKS:RAID)" if non_interactive
    ask_until_valid(
      "Disques à utiliser pour #{pool_name} ? (#{disk_choice_hint(candidates)}) [défaut : all] : ",
      default: "all",
    ) { |ans| resolve_disk_selection(candidates, ans) }
  end

  # Exemples de réponse construits sur les VRAIS disques (pas `sda,sdb` en
  # dur) : `1,2 | nvme0n1,nvme1n1 | all`. Appelé avec au moins 2 disques.
  def self.disk_choice_hint(candidates : Array(Disk)) : String
    # Exemple de miroir : de préférence deux modèles différents (cf. `mix_models`).
    first = candidates.first
    second = candidates.find { |d| d.model != first.model && Scan.mirror_partner?(first, d) } || candidates[1]
    idx = [candidates.index!(first), candidates.index!(second)].map(&.+(1))
    "#{idx.join(",")} | #{first.name},#{second.name} | all"
  end

  # Deux disques du même modèle viennent souvent du même lot, avec le même
  # firmware : ils tendent à tomber en panne ensemble. Un miroir ZFS doit
  # donc réunir deux modèles différents quand le serveur en a (ADV-3 : 2 ×
  # Micron + 2 × Samsung). Pour un RAID 10, beryl forme les miroirs avec des
  # paires CONSÉCUTIVES : l'ordre de `lsblk` (nvme0n1, nvme1n1…) donnerait
  # Micron + Micron et Samsung + Samsung. La fiche est triée (`beryl fmt`) et
  # ne garde pas d'ordre : c'est `beryl bootstrap` qui forme les paires
  # (`raid10_order` sur les disques du rescue). `mix_models` annonce ces
  # paires pour chaque pool RAID 10 et avertit de tout miroir resté d'un seul modèle
  # alors qu'un disque d'un autre modèle, de même taille et même type, aurait
  # pu l'accompagner (`all` : tous les disques détectés).
  def self.mix_models(pools : Array(PoolSpec), all : Array(Disk)) : Array(PoolSpec)
    pools.map do |pool|
      ordered = pool.raid == 10 ? raid10_order(pool.disks) : pool.disks
      if ordered != pool.disks
        STDERR.puts "  → #{pool.name} : miroirs formés au bootstrap, deux modèles chacun : #{ordered.each_slice(2).map(&.map(&.name).join(" + ")).join(" ; ")}"
      end
      mirror_warnings(pool.name, ordered, pool.raid, all).each { |w| STDERR.puts w }
      pool.copy_with(disks: ordered)
    end
  end

  # Partenaire de miroir possible : même taille et même type (SSD ou disque
  # dur) — un NVMe n'est pas une alternative pour un miroir de disques durs. Pur.
  def self.mirror_partner?(a : Disk, b : Disk) : Bool
    a.size_bytes == b.size_bytes && a.is_ssd == b.is_ssd
  end

  # Le serveur a-t-il un disque d'un AUTRE modèle qui pourrait être le
  # partenaire de `disk` ? Pur.
  def self.other_model?(disk : Disk, all : Array(Disk)) : Bool
    all.any? { |d| d.model != disk.model && mirror_partner?(disk, d) }
  end

  # Ordre RAID 10 : paires consécutives de deux modèles différents tant que
  # possible (on puise d'abord dans le modèle le plus nombreux) ; à égalité,
  # l'ordre de détection est gardé. Pur.
  def self.raid10_order(disks : Array(Disk)) : Array(Disk)
    groups = disks.group_by(&.model).values.map(&.dup)
    result = [] of Disk
    until groups.empty?
      groups = groups.each_with_index.to_a.sort_by! { |(g, i)| {-g.size, i} }.map(&.[0])
      result << groups[0].shift
      partner = groups[1..].find(&.present?) || groups[0]
      if second = partner.shift?
        result << second
      end
      groups.reject!(&.empty?)
    end
    result
  end

  # Avertissements des miroirs d'un seul modèle (RAID 1 : le pool entier ;
  # RAID 10 : chaque paire), seulement si un autre modèle compatible existe. Pur.
  def self.mirror_warnings(pool_name : String, disks : Array(Disk), raid : Int32, all : Array(Disk)) : Array(String)
    return [] of String unless raid == 1 || raid == 10
    mirrors = raid == 1 ? [disks] : disks.each_slice(2).to_a
    mirrors.select { |m| m.size > 1 && m.map(&.model).uniq.size == 1 && other_model?(m.first, all) }.map do |m|
      "  ⚠ #{pool_name} : miroir #{m.map(&.name).join(" + ")} de deux disques du même modèle (#{m.first.model}) " \
      "alors que le serveur en a d'autres — même lot, même firmware : risque de panne simultanée."
    end
  end

  def self.resolve_disk_selection(all : Array(Disk), answer : String) : Array(Disk)
    answer = answer.strip
    raise Aborted.new if answer.empty?
    return all if answer.downcase == "all"
    result = [] of Disk
    available_names = all.map(&.name).join(", ")
    answer.split(",").map(&.strip).reject(&.empty?).each do |token|
      if token =~ /^\d+$/
        idx = token.to_i - 1
        unless (0...all.size).includes?(idx)
          raise ArgumentError.new(
            "index disque invalide : #{token} (attendu : 1 à #{all.size})"
          )
        end
        disk = all[idx]
        if result.includes?(disk)
          raise ArgumentError.new("disque en doublon dans la sélection : #{disk.name}")
        end
        result << disk
      else
        disk = all.find { |d| d.name == token }
        unless disk
          raise ArgumentError.new(
            "disque inconnu : #{token} (disques disponibles : #{available_names})"
          )
        end
        if result.includes?(disk)
          raise ArgumentError.new("disque en doublon dans la sélection : #{disk.name}")
        end
        result << disk
      end
    end
    raise Aborted.new if result.empty?
    result
  end

  # Prompt du niveau RAID sous forme numérique pour un pool donné.
  # Convention parlante beryl : 0, 1, 5, 6, 7, 10 plutôt que
  # stripe/mirror/raidz…
  #
  # Format cohérent avec `pick_disks_for` : options entre `(…)`,
  # défaut entre `[…]` avec espaces français autour des `:`.
  # Stripe (0) : seul niveau possible sur un disque.
  STRIPE = 0

  # Niveau RAID proposé par défaut, jamais un stripe quand une redondance
  # simple existe (un stripe de N disques multiplie par N le risque de tout
  # perdre) : miroir (1) sur deux disques, RAID 10 (miroirs agrégés, paires
  # formées au bootstrap) sur un nombre PAIR de disques à partir de 4 ;
  # stripe (0) sinon — un nombre impair de 3 et plus appelle un raidz, dont
  # le niveau dépend de l'usage et se donne explicitement. Pur.
  def self.default_raid(count : Int32) : Int32
    return 1 if count == 2
    return 10 if count >= 4 && count.even?
    STRIPE
  end

  private def self.pick_raid_for(pool_name : String, count : Int32, flag : String?, non_interactive : Bool) : Int32
    # Un seul disque → aucune redondance possible : le vdev est
    # forcément simple (stripe = 0). On force 0 sans poser la question
    # (la choisir n'aurait aucun sens). Un --raid explicite non-stripe
    # devient alors une erreur claire plutôt qu'un échec tardif au
    # `zpool create`.
    if count <= 1
      if flag && validate_raid!(flag) != STRIPE
        raise ArgumentError.new(
          "#{pool_name} : un seul disque sélectionné → RAID 0 (stripe) obligatoire, " \
          "--raid=#{flag} impossible (mirror/raidz exigent au moins 2 disques)"
        )
      end
      return STRIPE
    end
    if flag
      level = validate_raid_for!(flag, count)
      stripe_warning(pool_name, count, level).try { |w| STDERR.puts w }
      return level
    end
    if non_interactive
      stripe_warning(pool_name, count, default_raid(count)).try { |w| STDERR.puts w }
      return default_raid(count)
    end
    legend = Beryl::Config::Zpool.legend(Beryl::Config::Zpool.possible_levels(count))
    loop do
      level = ask_until_valid(
        "Niveau RAID de #{pool_name} sur #{count} disques (#{legend}) [défaut : #{default_raid(count)}] : ",
        default: default_raid(count).to_s,
      ) { |ans| validate_raid_for!(ans, count) }
      warning = stripe_warning(pool_name, count, level)
      return level unless warning
      STDERR.puts warning
      ans = ask("Confirmer le stripe SANS redondance sur #{count} disques ? [o/N] : ", default: "N")
      return level if ans.downcase.starts_with?("o")
      STDERR.puts
    end
  end

  # Garde-fou : un zroot en stripe (RAID 0) sur plusieurs disques n'a
  # AUCUNE redondance — un seul disque perdu = système perdu. Piège vu
  # in vivo après un passage JBOD → ZFS : le défaut 0 accepté d'un
  # [Entrée] a donné un zroot de 4 disques sans redondance, annulant
  # l'intérêt du JBOD. Le défaut reste 0 (convention beryl) ; on exige
  # seulement une confirmation explicite en interactif. Limité au
  # zroot : un pool de données en stripe (cache…) peut être voulu.
  # Renvoie le message d'avertissement, ou nil si rien à signaler.
  def self.stripe_warning(pool_name : String, count : Int32, level : Int32) : String?
    return unless pool_name == "zroot" && count > 1 && level == 0
    redundant = Beryl::Config::Zpool.possible_levels(count) - [0]
    "  ⚠ zroot en RAID 0 (stripe) sur #{count} disques : AUCUNE redondance, " \
    "un seul disque perdu = système perdu.\n" \
    "    Niveaux redondants possibles ici : #{Beryl::Config::Zpool.legend(redundant, ", ")}."
  end

  # `validate_raid!` + compatibilité avec le nombre de disques (règles de
  # `Zpool.validate!`, appliquées dès le scan au lieu du bootstrap). Lève
  # `ArgumentError` (re-prompt en interactif) en citant les niveaux possibles.
  def self.validate_raid_for!(answer : String, count : Int32) : Int32
    possible = Beryl::Config::Zpool.possible_levels(count)
    choices = Beryl::Config::Zpool.legend(possible, ", ")
    level = answer.strip.to_i?
    unless level && Beryl::Config::Zpool.known?(level)
      # Lettre, valeur vide ou niveau inconnu : on ne cite QUE les niveaux
      # possibles avec ces disques, pas les six.
      raise ArgumentError.new(
        "RAID invalide : #{answer.strip.inspect} — possibles avec #{count} disque(s) : #{choices}"
      )
    end
    return level if possible.includes?(level)
    raise ArgumentError.new("RAID #{level} impossible avec #{count} disque(s) — possibles : #{choices}")
  end

  # Valide une chaîne RAID. Lève `ArgumentError` sur entrée non-numérique
  # ou niveau inconnu.
  def self.validate_raid!(answer : String) : Int32
    n = answer.strip.to_i? || raise ArgumentError.new(
      "RAID invalide : #{answer.inspect} (attendu : un entier parmi 0, 1, 5, 6, 7, 10)"
    )
    unless Beryl::Config::Zpool.known?(n)
      raise ArgumentError.new(
        "niveau RAID #{n} non supporté (valeurs : 0, 1, 5, 6, 7, 10)"
      )
    end
    n
  end

  # Parse une spec `--pool=SHORTNAME:DISKS:RAID` et retourne un
  # `PoolSpec` data (pool `z<SHORTNAME>` + mountpoint `/<SHORTNAME>`,
  # `boot: false`).
  #
  # - SHORTNAME : nom court sans préfixe `z` (ex: `data`, `cache`).
  #   Refuse `root` (réservé au pool boot `zroot`).
  # - DISKS     : `sda,sdb` ou `all` (tous les disques restants).
  # - RAID      : 0|1|5|6|7|10.
  #
  # Toutes les validations lèvent `ArgumentError` pour remonter un
  # message clair à l'opérateur.
  def self.parse_pool_spec(spec : String, remaining : Array(Disk)) : PoolSpec
    parts = spec.split(':', 3)
    unless parts.size == 3
      raise ArgumentError.new(
        "--pool=#{spec.inspect} : format attendu SHORTNAME:DISKS:RAID " \
        "(ex : data:sda,sdb,sdc,sdd:10 → pool zdata, mountpoint /data)"
      )
    end
    short, disks_str, raid_str = parts
    short = short.strip
    raise ArgumentError.new("--pool=#{spec.inspect} : nom de pool vide") if short.empty?
    validate_pool_name!(short)
    if short == "root"
      raise ArgumentError.new(
        "--pool=#{spec.inspect} : `root` est réservé au pool boot `zroot` " \
        "(utilisez --disks et --raid pour le zroot)"
      )
    end
    disks = resolve_disk_selection(remaining, disks_str)
    raid = validate_raid_for!(raid_str, disks.size)
    PoolSpec.data(short, disks, raid)
  end

  # Mots que YAML 1.1 lit comme booléen ou null (`no` → false).
  # L'émetteur Crystal ne cite pas `y`/`n` (non réservés en YAML 1.2), mais
  # d'autres lecteurs (Ruby/Psych, yq…) les prennent pour des booléens.
  YAML11_RESERVED = /\A(?:y|n|yes|no|on|off|true|false|null|~)\z/i

  # Scalaire YAML sûr pour une chaîne écrite à la main dans `render_yaml` :
  # nue si elle se relit telle quelle, sinon entre guillemets (`"no"`,
  # `"123"`, `'#x'`…). Une chaîne JSON est un scalaire YAML double-quoté
  # valide, d'où `to_json` pour les cas que `to_yaml` laisserait nus.
  def self.yaml_scalar(value : String) : String
    body = value.to_yaml.lchop("--- ").chomp
    return value.to_json if body.includes?('\n') || YAML11_RESERVED.matches?(value)
    body
  end

  # Rend le YAML d'un host. Le fichier ne contient QUE ce qui est
  # spécifique (provider/service_name/disques/raid). Le reste vient du
  # merge (_default.yml, <domaine>.yml) ; le nom d'hôte, du fichier.
  #
  # Niveau RAID en notation numérique (0=stripe, 1=mirror, 5=raidz,
  # 6=raidz2, 7=raidz3, 10=mirror_stripe) — traduit en mode ZFS par
  # `Beryl::Config::Zpool.zfs_mode` au moment du bootstrap.
  #
  # `auto_disk` : VPS à un seul disque, que `wipe` et `bootstrap` retrouvent
  # eux-mêmes ; son nom, qui change d'un rescue à l'autre, n'est pas écrit.
  def self.render_yaml(
    host : Beryl::Config::ResolvedHost,
    short : String,
    pools : Array(PoolSpec),
    provider_override : String? = nil,
    ref : Beryl::Adapter::ServerRef? = nil,
    inventory : Beryl::Adapter::Inventory? = nil,
    auto_disk : Bool = false,
  ) : String
    String.build do |io|
      io << "# Généré par `beryl scan` le " << Beryl.format_timestamp(Time.local) << '\n'
      io << "# Mergé avec _default.yml + " << host.domain.source_path << '\n'
      io << "# Relisez avant `beryl bootstrap " << short << "." << host.domain_name << "`.\n\n"
      # Résolution du provider : --provider CLI gagne, sinon celui du merge.
      # Le provider effectif est toujours écrit dans le fichier host :
      # ça fige l'état au moment du scan (plus lisible qu'un fichier
      # host qui hérite silencieusement) et évite les surprises si le
      # défaut du domaine change plus tard.
      effective_provider = provider_override || host.provider
      # VPS (déclaré ou reconnu à son nom de service) : écrit dans la fiche,
      # qui ne dépend plus ensuite du nom de service pour le savoir.
      io << "kind: vps\n" if host.vps?
      if effective_provider
        io << "provider: " << yaml_scalar(effective_provider) << '\n'
        provider_block(io, host, effective_provider, ref, inventory)
      end
      # Pas de `hostname:` : le nom se déduit du fichier de la fiche.
      io << "\nfreebsd:\n"
      io << "  zfs:\n"
      pools.each do |pool|
        io << "    " << yaml_scalar(pool.name) << ":              # nom du pool côté ZFS (`zpool list`)\n"
        io << "      boot: true        # c'est le pool système (exactement un)\n" if pool.boot
        if mp = pool.mountpoint
          io << "      mountpoint: " << yaml_scalar(mp) << "   # point de montage FreeBSD\n"
        end
        io << "      raid: " << pool.raid << "             # " << Beryl::Config::Zpool.legend(Beryl::Config::Zpool.possible_levels(pool.disks.size)) << "\n"
        if auto_disk
          io << "      # " << I18n.t("scan.disks.auto_note") << '\n'
          next
        end
        io << "      disks:\n"
        pool.disks.each { |d| io << "        - " << yaml_scalar(d.dev_path) << "  # " << d.human_size << " " << d.kind << " " << d.model << '\n' }
      end
      # Bloc `hardware:` (specs déclarées par le provider) — alimente `beryl
      # info` hors-ligne. Fallback sur l'existant si l'API n'a rien renvoyé.
      if hw = (inventory.try(&.hardware) || host.hardware)
        io << "\nhardware:             # specs provider (beryl info) — ne pas éditer à la main\n"
        # Clés par ordre alphabétique, comme `beryl fmt` et `info --refresh`.
        io << "  cores: " << hw.cores << '\n'
        io << "  cpu: " << yaml_scalar(hw.cpu) << '\n'
        unless hw.disks.empty?
          io << "  disks:\n"
          hw.disks.each { |d| io << "    - " << yaml_scalar(d) << '\n' }
        end
        if r = hw.raid
          io << "  raid: " << yaml_scalar(r) << '\n'
        end
        io << "  ram_gb: " << hw.ram_gb << '\n'
        io << "  threads: " << hw.threads << '\n'
      end
    end
  end

  # Blocs provider connus : retirés de l'existant si le provider a changé
  # (sinon un ancien bloc `scaleway:` resterait après bascule vers ovh).
  KNOWN_PROVIDER_BLOCKS = %w[ovh scaleway dedibox hetzner latitude cherry phoenixnap vultr leaseweb]

  # Fusionne le YAML généré par scan dans un host.yml EXISTANT, en
  # PRÉSERVANT toutes les clés que scan ne gère pas (apply_recipes,
  # proxy_jump, ssh_host, user, port, freebsd.users…). scan possède :
  # `provider`, le bloc du provider, et dans `freebsd.zfs` la liste des pools,
  # leurs disques et leur RAID (chiffrement et profil gardés). Un ancien
  # `freebsd.hostname` est retiré (le nom vient du fichier).
  #
  # Les COMMENTAIRES de l'ancien fichier sont perdus (round-trip YAML) —
  # seules les DONNÉES sont préservées. Lève si l'existant n'est pas un
  # mapping YAML (le caller retombe alors sur l'écrasement explicite).
  def self.merge_scan_into(existing : String, scan_yaml : String) : String
    old = YAML.parse(existing).as_h
    scan = YAML.parse(scan_yaml).as_h
    fb_key = YAML::Any.new("freebsd")
    effective = scan[YAML::Any.new("provider")]?.try(&.as_s?)

    result = {} of YAML::Any => YAML::Any
    old.each do |k, v|
      ks = k.as_s?
      if ks == "freebsd"
        result[k] = merge_freebsd(v, scan[fb_key]?)
      elsif ks && scan.has_key?(k)
        # provider, bloc provider, hardware → rafraîchis par scan. Un BLOC
        # (mapping des deux côtés) est FUSIONNÉ, pas remplacé : les sous-clés
        # que ce scan n'apporte pas restent (ex. `inventory.price`, `rack`,
        # `ipv4`, `ipv6` posés par `--discover` ou `info --refresh`).
        result[k] = merge_block(v, scan[k])
      elsif ks && KNOWN_PROVIDER_BLOCKS.includes?(ks) && ks != effective
        next # bloc d'un ancien provider → retiré (provider changé)
      else
        result[k] = v # apply_recipes, proxy_jump, ssh_host, user… → préservés
      end
    end
    # Clés que scan apporte et qui manquaient (provider/bloc/freebsd neufs).
    scan.each { |k, v| result[k] = v unless result.has_key?(k) }

    String.build do |io|
      io << "# Mis à jour par `beryl scan` le " << Beryl.format_timestamp(Time.local) << '\n'
      io << "# Champs scan (provider/service_name/disques/raid) rafraîchis ;\n"
      io << "# vos autres clés (apply_recipes, proxy_jump…) sont préservées.\n"
      io << quote_bare_yes_no(result.to_yaml.sub(/\A---\n/, ""))
    end
  end

  # Valeur nue `y`/`n` en fin de ligne `clé: y` ou d'élément `- y`.
  BARE_YES_NO_LINE = /\A(\s*(?:- )*(?:- |[^\s#'"\-][^#'"]*?: ))([yYnN])\z/
  # Ouverture d'un bloc littéral ou plié (`clé: |`, `- >-`…) : son contenu est du texte.
  BLOCK_SCALAR_LINE = /(?:\A|: |- )[|>][+-]?\d*\z/

  # Cite les valeurs `y`/`n` que l'émetteur Crystal laisse nues (non
  # réservées en YAML 1.2, mais booléens pour un lecteur YAML 1.1 : une valeur
  # `y` fusionnée deviendrait un booléen). Le contenu des blocs littéraux
  # est laissé tel quel ; si le résultat ne se relit pas à l'identique, la
  # sortie d'origine est rendue.
  def self.quote_bare_yes_no(yaml : String) : String
    block_indent : Int32? = nil
    lines = yaml.split('\n').map do |line|
      indent = line.size - line.lstrip.size
      if (bi = block_indent) && (line.blank? || indent > bi)
        next line
      end
      block_indent = BLOCK_SCALAR_LINE.matches?(line) ? indent : nil
      line.sub(BARE_YES_NO_LINE) { %(#{$~[1]}"#{$~[2]}") }
    end
    quoted = lines.join('\n')
    YAML.parse(quoted) == YAML.parse(yaml) ? quoted : yaml
  end

  # Fusion superficielle de deux blocs : sous-clés de l'ancien gardées,
  # celles du scan prioritaires. Si l'un des deux n'est pas un mapping, la
  # valeur du scan l'emporte.
  private def self.merge_block(old_v : YAML::Any, scan_v : YAML::Any) : YAML::Any
    old_h = old_v.as_h?
    scan_h = scan_v.as_h?
    return scan_v unless old_h && scan_h
    merged = {} of YAML::Any => YAML::Any
    old_h.each { |k, v| merged[k] = v }
    scan_h.each { |k, v| merged[k] = v }
    YAML::Any.new(merged)
  end

  # Fusionne le bloc `freebsd:` : garde les sous-clés de l'opérateur
  # (users, packages…), fusionne les pools (cf. `merge_pools`) et retire
  # l'ancien `hostname` (le nom vient du fichier).
  private def self.merge_freebsd(old_fb : YAML::Any, scan_fb : YAML::Any?) : YAML::Any
    return old_fb unless scan_fb
    merged = {} of YAML::Any => YAML::Any
    (old_fb.as_h? || {} of YAML::Any => YAML::Any).each { |k, v| merged[k] = v unless k.as_s? == "hostname" }
    (scan_fb.as_h? || {} of YAML::Any => YAML::Any).each do |k, v|
      merged[k] = k.as_s? == "zfs" ? merge_pools(merged[k]?, v) : v
    end
    YAML::Any.new(merged)
  end

  # Ce que scan décide pour un pool : l'ancienne valeur est retirée, même
  # s'il n'écrit rien (VPS sans `disks:`).
  SCANNED_POOL_KEYS = %w[boot disks raid]

  # Pools du scan, avec les réglages que l'opérateur avait posés sur les
  # pools du même nom (`encryption`, `profile`…) : perdus, le serveur serait
  # réinstallé en clair. `mountpoint` : scan ne fait que le proposer, celui de
  # la fiche prime. Un pool absent du scan est retiré (cf. `dropped_pools`).
  private def self.merge_pools(old_zfs : YAML::Any?, scan_zfs : YAML::Any) : YAML::Any
    old_pools = old_zfs.try(&.as_h?)
    scan_pools = scan_zfs.as_h?
    return scan_zfs unless old_pools && scan_pools
    merged = {} of YAML::Any => YAML::Any
    scan_pools.each do |name, scan_pool|
      old_pool = old_pools[name]?.try(&.as_h?) || {} of YAML::Any => YAML::Any
      kept = old_pool.reject { |k, _| SCANNED_POOL_KEYS.includes?(k.as_s?) }
      pool = merge_block(YAML::Any.new(kept), scan_pool)
      if mountpoint = kept[YAML::Any.new("mountpoint")]?
        pool.as_h[YAML::Any.new("mountpoint")] = mountpoint
      end
      merged[name] = pool
    end
    YAML::Any.new(merged)
  end

  # Pools de la fiche existante que le scan ne reprend pas.
  def self.dropped_pools(existing : String, pools : Array(PoolSpec)) : Array(String)
    zfs = YAML.parse(existing)["freebsd"]?.try(&.as_h?).try(&.[YAML::Any.new("zfs")]?).try(&.as_h?)
    return [] of String unless zfs
    zfs.keys.compact_map(&.as_s?) - pools.map(&.name)
  end

  # Bloc de l'hébergeur dans la fiche : `<hébergeur>:` avec la référence du
  # serveur (son champ, et sa zone s'il en a une), puis la gamme dans
  # `inventory:`. Sans référence, ou hébergeur sans adaptateur : rien.
  private def self.provider_block(io : IO, host : Beryl::Config::ResolvedHost, provider : String,
                                  ref : Beryl::Adapter::ServerRef?, inventory : Beryl::Adapter::Inventory?) : Nil
    compute = Beryl::Adapter.for_host(provider, host.kind).as?(Beryl::Adapter::Compute)
    return unless compute
    ref ||= compute.server_ref(host)
    return unless ref
    io << compute.provider_name << ":\n  " << compute.ref_field << ": " << ref_scalar(ref.value) << '\n'
    ref.zone.try { |zone| io << "  zone: " << yaml_scalar(zone) << '\n' }
    # Gamme commerciale : repli sur la valeur existante si l'API n'a rien
    # renvoyé (pas d'écrasement).
    if cn = (inventory.try(&.commercial_range) || host.inventory.commercial_range)
      io << "inventory:\n  commercial_range: " << yaml_scalar(cn) << '\n'
    end
  end

  # Identifiant entier (Dedibox) écrit nu, comme les fiches existantes ;
  # le reste par `yaml_scalar`. Pur.
  def self.ref_scalar(value : String) : String
    value.matches?(/\A[1-9][0-9]*\z/) ? value : yaml_scalar(value)
  end

  # Référence du serveur chez son hébergeur et son inventaire, pour la
  # fiche. Référence : `id` (--server-id, raccourci), sinon la fiche, sinon
  # la recherche par l'IP PUBLIQUE (`rescue_ssh_host`, jamais le vRack).
  # Inventaire : best-effort, nil si identifiants absents ou API muette ;
  # `render_yaml` retombe alors sur les valeurs de la fiche. JAMAIS
  # bloquant. `fresh` : specs.
  def self.provider_facts(
    host : Beryl::Config::ResolvedHost, provider : String?, id : String?, zone : String?,
    fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
    resolve_ip : Proc(String, String?) = ->(name : String) { resolve_host_ipv4(name) },
  ) : {Beryl::Adapter::ServerRef?, Beryl::Adapter::Inventory?}
    server = begin
      registered = Beryl::Server.for(host, provider)
      Beryl::Server.new(host, fresh.call(registered.adapter))
    rescue Beryl::Adapter::Error
      return {nil, nil}
    end
    return {nil, nil} unless server.adapter.is_a?(Beryl::Adapter::Compute)
    server = server.with_ref(id, zone) if id
    adapter = server.adapter
    name = adapter.display_name
    unless adapter.available?
      STDERR.puts I18n.t("scan.provider.no_credentials", provider: name)
      return {server.ref?, nil}
    end
    unless server.ref?
      found = find_by_public_ip(server, resolve_ip) || return {nil, nil}
      server = server.with_ref(found.value, found.zone)
    end
    STDERR.puts I18n.t("scan.provider.inventory", provider: name)
    {server.ref, server.inventory}
  rescue ex : Beryl::Adapter::Error
    STDERR.puts I18n.t("scan.provider.inventory_failed", provider: server.try(&.adapter.display_name).to_s, message: ex.message)
    {server.try(&.ref?), nil}
  end

  # Référence demandée à l'opérateur, quand ni la fiche, ni --server-id,
  # ni l'IP ne l'ont donnée et que l'hébergeur a des identifiants qui se
  # saisissent (`ref_example`). nil : pas de question (hébergeur sans
  # adaptateur ou sans tels identifiants) ; false : refus (identifiant
  # invalide, ou --non-interactive).
  def self.ask_ref(host : Beryl::Config::ResolvedHost, provider : String?, non_interactive : Bool,
                   input : Proc(String, String) = ->(prompt : String) { ask(prompt, default: "") }) : Beryl::Adapter::ServerRef | Bool?
    adapter = begin
      Beryl::Server.for(host, provider).adapter.as?(Beryl::Adapter::Compute)
    rescue Beryl::Adapter::Error
      nil
    end
    return unless adapter
    example = adapter.ref_example || return
    field = "#{adapter.provider_name}.#{adapter.ref_field}"
    if non_interactive
      STDERR.puts I18n.t("scan.ref.non_interactive", field: field)
      return false
    end
    answer = input.call(I18n.t("scan.ref.prompt", provider: adapter.display_name, example: example)).strip
    adapter.ref_from_id(answer) || begin
      STDERR.puts I18n.t("scan.ref.invalid", field: field, example: example, answer: answer.inspect)
      false
    end
  end

  # Serveur de l'hébergeur qui porte l'IP publique de la fiche ; nil (avec
  # un message) s'il n'y en a pas.
  private def self.find_by_public_ip(server : Beryl::Server, resolve_ip : Proc(String, String?)) : Beryl::Adapter::ServerRef?
    return unless server.supports?("find_by_ip")
    adapter = server.adapter
    ip = resolve_ip.call(server.host.rescue_ssh_host) || return
    STDERR.puts I18n.t("scan.provider.lookup", provider: adapter.display_name, ip: ip)
    ref = adapter.guard { adapter.as(Beryl::Adapter::Compute).find_by_ip(ip) }
    if ref
      STDERR.puts I18n.t("scan.provider.found", field: adapter.as(Beryl::Adapter::Compute).ref_field, value: ref.value)
    else
      STDERR.puts I18n.t("scan.provider.not_found", provider: adapter.display_name, ip: ip)
    end
    ref
  end

  # Résout une IPv4 depuis un host : déjà une IP → tel quel ; sinon DNS (A).
  def self.resolve_host_ipv4(host : String) : String?
    return host if host =~ /\A\d{1,3}(\.\d{1,3}){3}\z/
    Socket::Addrinfo.resolve(host, 22, family: Socket::Family::INET, type: Socket::Type::STREAM).first?.try(&.ip_address.address)
  rescue
    nil
  end

  # Résout une IPv6 depuis un host : déjà une IPv6 (contient `:`) → tel quel ;
  # sinon DNS (AAAA). nil si aucune (host sans IPv6 publique).
  def self.resolve_host_ipv6(host : String) : String?
    return host if host.includes?(':')
    Socket::Addrinfo.resolve(host, 22, family: Socket::Family::INET6, type: Socket::Type::STREAM).first?.try(&.ip_address.address)
  rescue
    nil
  end

  def self.default_hostname(fqdn : String) : String
    fqdn.split('.').first
  end

  # `beryl scan --discover <société>` : liste les serveurs dédiés et les
  # VPS OVH du compte (API, SANS SSH ni rescue), repère ceux absents de la config, et
  # écrit un host.yml MINIMAL (provider + bloc ovh) pour chacun. Les
  # disques/ZFS/hardware restent à compléter via `beryl scan <host> --apply`
  # en mode rescue. N'écrase jamais un host.yml existant.
  #
  # Domaine cible : si la société n'en a qu'UN, il est choisi d'office ;
  # si plusieurs, on prend `--domain` s'il est fourni, sinon on DEMANDE
  # (interactif) ou on REFUSE en `--non-interactive`.
  def self.discover_servers(root : Beryl::Config::Root, config_root : String,
                            account : String, domain_hint : String?,
                            non_interactive : Bool, dry_run : Bool,
                            fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
                            resolve_ip : Proc(String, String?) = ->(name : String) { resolve_host_ipv4(name) }) : Int32
    acct = root.account?(account)
    unless acct
      STDERR.puts "beryl : société inconnue : #{account}. Connues : #{root.accounts.keys.sort.join(", ")}"
      return EXIT_USAGE
    end
    domains = acct.domains.keys.sort
    if domains.empty?
      STDERR.puts "beryl : la société #{account} n'a aucun domaine — impossible de placer les host.yml."
      return EXIT_USAGE
    end
    domain =
      if domains.size == 1
        domains.first
      elsif dh = domain_hint
        unless domains.includes?(dh)
          STDERR.puts "beryl : domaine « #{dh} » inconnu pour #{account}. Domaines : #{domains.join(", ")}."
          return EXIT_USAGE
        end
        dh
      elsif non_interactive
        STDERR.puts "beryl : #{account} a #{domains.size} domaines (#{domains.join(", ")}). Précisez --domain=<domaine>."
        return EXIT_USAGE
      else
        prompt_discover_domain(account, domains)
      end

    root.env_file.apply_all_to_env(account, overwrite: true)
    # Adaptateurs qui listent leurs serveurs et dont la société a les
    # identifiants (OVH : dédiés et VPS, deux adaptateurs).
    adapters = Beryl::Adapter.all.compact_map do |registered|
      next unless registered.is_a?(Beryl::Adapter::Compute) && registered.supports?("servers")
      adapter = fresh.call(registered)
      adapter if adapter.available?
    end
    if adapters.empty?
      STDERR.puts I18n.t("scan.discover.no_credentials", account: account)
      return EXIT_BAD_CREDS
    end

    # Déjà connus : par la référence de leur fiche, sinon par l'IP de leur
    # nom (fiche sans référence).
    known = Set({String, String}).new
    known_ips = Set(String).new
    Beryl::CLI::Info.scoped_hosts(root, account).each do |h|
      ref = begin
        Beryl::Server.for(h).ref?
      rescue Beryl::Adapter::Error
        nil
      end
      if ref
        known << {ref.adapter, ref.value}
      elsif ip = resolve_ip.call(h.ssh_host)
        known_ips << ip
      end
    end

    code = EXIT_OK
    written = 0
    planned = [] of String
    existing = root.all_hosts_by_fqdn.values.map do |e|
      {account: e[:account].name, domain: e[:domain].name, short: e[:node].name}
    end
    adapters.each do |adapter|
      name = adapter.display_name
      puts I18n.t("scan.discover.listing", account: account, provider: name)
      all = adapter.guard { adapter.as(Beryl::Adapter::Compute).servers }
      candidates = all.reject { |r| known.includes?({r.adapter, r.value}) }.sort_by(&.value)
      if candidates.empty?
        puts I18n.t("scan.discover.none", account: account, provider: name, total: all.size)
        next
      end
      puts I18n.t("scan.discover.candidates", account: account, provider: name, count: candidates.size, total: all.size)
      candidates.each do |ref|
        inv = adapter.guard { adapter.as(Beryl::Adapter::Compute).inventory(ref) }
        if (ip = inv.ipv4) && known_ips.includes?(ip)
          puts I18n.t("scan.discover.known_by_ip", ref: ref.value, ip: ip)
          next
        end
        short = discover_short_name(inv.display_name, ref.value, domain)
        path = File.join(config_root, account, domain, "#{short}.host.yml")
        summary = "#{inv.commercial_range || I18n.t("scan.discover.range_unknown")}#{inv.price.try { |pr| ", #{pr}" }}" # i18n: format
        if File.exists?(path)
          puts I18n.t("scan.discover.exists", ref: ref.value, short: short, path: path)
          next
        end
        planned << Beryl::CLI::AccountUtils.host_ref(short, account, domain, existing)
        if dry_run
          puts I18n.t("scan.discover.would_write", path: path, summary: summary)
          next
        end
        Dir.mkdir_p(File.dirname(path))
        Beryl::CLI::Fmt.write(path, discover_skeleton(short, domain, adapter, ref, inv))
        written += 1
        puts I18n.t("scan.discover.written", ref: ref.value, short: short, summary: summary)
      end
    rescue ex : Beryl::Adapter::Error
      STDERR.puts I18n.t("common.error", message: ex.message)
      code = EXIT_API_ERROR
    end

    puts
    puts I18n.t("scan.discover.summary", count: written, path: "#{config_root}/#{account}/#{domain}/")
    puts discover_next_steps(account, planned, dry_run)
    code
  end

  # Demande interactivement dans quel domaine placer les host.yml
  # découverts, quand la société en a plusieurs. Accepte un numéro ou le
  # nom du domaine.
  private def self.prompt_discover_domain(account : String, domains : Array(String)) : String
    STDERR.puts "#{account} a plusieurs domaines — où placer les nouveaux host.yml ?"
    domains.each_with_index { |d, i| STDERR.puts "  #{i + 1}. #{d}" }
    loop do
      ans = ask("Domaine (numéro ou nom) : ", default: domains.first).strip
      if (idx = ans.to_i?) && idx >= 1 && idx <= domains.size
        return domains[idx - 1]
      end
      return ans if domains.includes?(ans)
      STDERR.puts "  réponse invalide, recommencez."
    end
  end

  # Nom court d'un serveur découvert : le displayName OVH nettoyé s'il
  # existe, sinon un placeholder `new-<id>` (partie ns du serviceName) à
  # renommer par l'opérateur.
  # Un displayName qui est déjà le FQDN du domaine cible (`web1.example.net`
  # pour le domaine `example.net`) donne son nom court (`web1`) : sinon le
  # host deviendrait `web1-example-net.example.net`.
  def self.discover_short_name(display : String?, service_name : String, domain : String? = nil) : String
    if (d = display) && !d.strip.empty?
      d = d.strip.downcase.rchop('.')
      if (dom = domain) && d.ends_with?(".#{dom.downcase}")
        d = d.rchop(".#{dom.downcase}")
      end
      slug = d.gsub(/[^a-z0-9]+/, "-").strip('-')
      return slug unless slug.empty?
    end
    "new-#{service_name.split('.').first}"
  end

  # Suite à donner après `--discover`, avec les VRAIS noms de hosts (pas de
  # `<host>` générique). En dry-run : d'abord relancer avec `--apply`. Le
  # scan des disques exige le rescue : `beryl rescue` vient AVANT `scan`.
  def self.discover_next_steps(account : String, hosts : Array(String), dry_run : Bool) : String
    return "" if hosts.empty?
    String.build do |io|
      if dry_run
        io << "Pour écrire ces squelettes : beryl scan --discover " << account << " --apply\n"
      end
      io << "Renommez si besoin (fichier .host.yml), puis, pour chaque serveur, passez-le\n"
      io << "en rescue avant de lire ses disques (⚠ rescue = REDÉMARRAGE du serveur, coupure) :\n"
      hosts.each { |h| io << "  beryl rescue " << h << " --apply && beryl scan " << h << " --apply\n" }
    end.chomp
  end

  # Squelette host.yml minimal : en-tête, sorte de machine, hébergeur, bloc
  # de l'hébergeur (référence et zone) et inventaire neutre, d'après
  # l'adaptateur (API, sans rescue). Disques/ZFS/hardware : ajoutés plus
  # tard par `beryl scan <host> --apply`.
  def self.discover_skeleton(short : String, domain : String, adapter : Beryl::Adapter::Abstract,
                             ref : Beryl::Adapter::ServerRef, inv : Beryl::Adapter::Inventory) : String
    compute = adapter.as(Beryl::Adapter::Compute)
    stamp = Time.local.to_s("%d/%m/%Y %Hh%Mm%S")
    lines = [
      "# #{short}.#{domain}",
      "# Généré par `beryl scan --discover` le #{stamp} — SQUELETTE minimal.",
      "# Métadonnées de l'hébergeur via son API (sans rescue). Complétez",
      "# disques/ZFS/hardware via `beryl scan #{short}.#{domain} --apply` en mode rescue.",
      "",
      "installed: false # sauté par update/upgrade/os-upgrade ; retiré par `beryl bootstrap`",
    ]
    adapter.machine_kind.try { |kind| lines << "kind: #{kind}" }
    lines << "provider: #{adapter.provider_name}"
    lines << "#{adapter.provider_name}:" << "  #{compute.ref_field}: #{ref_scalar(ref.value)}"
    ref.zone.try { |zone| lines << "  zone: #{yaml_scalar(zone)}" }
    lines.concat(Beryl::CLI::Info.inventory_block(inv))
    lines.join('\n') + "\n"
  end

  # `existing` : fiche ACTUELLE du serveur (même nom court), là où elle est —
  # y compris dans un groupe (`<domaine>/<groupe>/`) : réécrite sur place,
  # jamais doublée à la racine du domaine.
  def self.resolve_write_target(explicit : String?, auto : Bool, config_root : String, account_name : String, domain_name : String, short : String, existing : String? = nil) : String?
    return explicit if explicit
    return unless auto
    return existing if existing && File.basename(existing) == "#{short}.host.yml"
    File.join(config_root, account_name, domain_name, "#{short}.host.yml")
  end

  # Construit la commande à proposer quand beryl scan affiche un YAML
  # en mode suggestion (dry-run) : même args, mais en ajoutant
  # `--apply` et, si l'opérateur n'a pas passé `--hostname`, le short
  # résolu interactivement pour éviter le re-prompt.
  def self.rerun_with_write(
    args : Array(String),
    short : String,
    raw_host : String? = nil,
    normalized_host : String? = nil,
  ) : String
    extras = [] of String
    unless args.any? { |a| a.starts_with?("--hostname") || a == "-H" }
      extras << "--hostname=#{short}"
    end
    # `--apply` est ajouté par `Beryl.rerun_hint` (convention : dry-run par
    # défaut, `--apply` pour écrire le host.yml + actions --dns).
    replace = if raw_host && normalized_host
                {raw_host, normalized_host}
              end
    Beryl.rerun_hint("scan", args, extras, replace_host: replace)
  end

  # DNS du host, APRÈS le scan et l'écriture de la fiche : forward via le
  # dns_provider RÉEL de la zone (Gandi, OVH… ; ADR-014), reverse + rename chez
  # l'hébergeur — même cœur que `beryl dns` (Beryl::CLI::DnsApply). BEST-EFFORT :
  # un échec (zone introuvable, API qui 404…) est signalé sans rien annuler du
  # scan. Constaté qsbg, 9 juin 2026 : quand le DNS passait en premier, un 404
  # OVH sur une zone Gandi avortait TOUT le scan. `short` = le nom de la fiche.
  # En dry-run, chaque flux respecte le flag et n'appelle aucune API.
  private def self.run_dns(host : Beryl::Config::ResolvedHost, short : String, zone_flag : String?,
                           dry_run : Bool, non_interactive : Bool, ref : Beryl::Adapter::ServerRef?) : Nil
    Beryl::CLI::DnsApply.for_host(host, short, zone_flag, dry_run, non_interactive, cmd: "beryl scan", ref: ref) # i18n: nom de commande
  rescue ex
    STDERR.puts I18n.t("scan.dns_failed", error: "#{ex.class}: #{ex.message}", host: Beryl::CLI::AccountUtils.host_ref(host)) # i18n: format
  end

  # Question posée après l'écriture de la fiche (oui par défaut ; oui sans
  # question en --non-interactive).
  private def self.dns_wanted?(fqdn : String, non_interactive : Bool) : Bool
    return true if non_interactive
    STDERR.puts # ligne vide : la question se détache du journal qui précède
    ans = ask("Voulez-vous lancer le DNS de #{fqdn} (forward A/AAAA, reverse, rename chez l'hébergeur) ? [O/n] : ", default: "O")
    !ans.downcase.starts_with?("n")
  end

  private def self.ask(prompt : String, default : String) : String
    STDERR.print prompt
    STDERR.flush
    line = STDIN.gets
    raise Aborted.new if line.nil?
    ans = line.chomp.strip
    ans.empty? ? default : ans
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl scan")} #{Beryl.format_step(message)}"
  end
end
