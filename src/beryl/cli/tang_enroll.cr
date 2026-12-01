require "option_parser"
require "./scope"
require "./option_errors"
require "ssh"
require "./root_conn"
require "../config"
require "../encryption"
require "./account_utils"
require "./key_store"

# Sous-commande `beryl tang-enroll <host>` : bascule un host configuré
# en `mode: tang` (dans le YAML) du chiffrement local (Option C, clé
# sur poste opérateur) vers Tang (Option D, auto-unlock au boot).
#
# Pré-requis :
#
# * Le host a été bootstrapé : ses pools data sont chiffrés en
#   ZFS native avec `keyformat=hex`. La clé est connue : coffre `[tang]`
#   de la société, ou `~/.config/beryl/<société>/<domaine>/keys/<host>.key`
#   (alors copiée dans le coffre au passage, `--apply`).
# * Le binaire `clevis-zfs` est installé sur le serveur
#   (à `/usr/local/sbin/clevis-zfs`).
# * Le YAML host déclare `encryption.mode: tang` avec au moins une
#   URL Tang (cf. `boot-and-mount-plan.adoc`).
# * Le serveur peut joindre les Tangs (réseau).
# * La clé est *actuellement chargée* sur le serveur (lancez
#   `beryl unlock` d'abord si nécessaire) — `zfs change-key`
#   demande la clé courante en mémoire.
#
# Unités enrôlées : les pools data en `mode: tang`, et `zroot/encrypted`
# (/home, /opt, /usr/local/etc) quand le pool boot porte `profile: standard`
# avec `encryption.mode: tang` — même clé, mêmes Tang.
#
# Flow par unité :
#
#   1. Pré-check : pool chiffré, clé chargée (keystatus=available).
#   2. Pousse la clé locale via stdin SSH dans un tmpfs
#      (`/var/run/beryl-tang-key.<rand>`, mode 0600).
#   3. `zfs set keylocation=file:///var/run/beryl-tang-key.<rand>` —
#      change UNIQUEMENT la propriété, pas la clé.
#   4. `clevis-zfs bind --use-existing-key --dataset <pool>
#      -t URL1 [-t URL2 ...] [--threshold K]` — le shard lit la clé
#      via la `keylocation`, l'enrôle via Tang, écrit le JWE.
#   5. `rm /var/run/beryl-tang-key.<rand>` — la clé sur disque ne
#      doit pas survivre au tang-enroll (même en cas d'erreur).
#   6. `zfs set keylocation=prompt` — restaure la prop d'origine.
#
# Après tang-enroll, la commande met à jour `/etc/rc.conf` du
# serveur pour activer le déverrouillage automatique au boot
# (`clevis_zfs_enable=YES` + ajout du dataset à la liste
# `clevis_zfs_datasets`).
#
# Idempotent : relancer sur un host déjà enrôlé est un no-op (le
# shard détecte que la clé est déjà enrôlée via le JWE existant ;
# `sysrc` est idempotent).
#
# Voir `boot-and-mount-plan.adoc` § « Variantes de provisionnement »
# pour le contexte général, et `clevis-zfs/README.adoc`
# pour la commande sous-jacente.
module Beryl::CLI::TangEnroll
  EXIT_OK                  =  0
  EXIT_USAGE               =  1
  EXIT_SSH_FAILED          =  2
  EXIT_UNEXPECTED          =  3
  EXIT_KEY_MISSING         =  4
  EXIT_NO_TANG_POOLS       =  5
  EXIT_TANG_BINARY_MISSING =  6
  EXIT_KEY_NOT_LOADED      =  7
  EXIT_BIND_FAILED         =  8
  EXIT_RC_CONF_FAILED      =  9
  EXIT_PRECHECK_FAILED     = 10

  # Chemin attendu du binaire `clevis-zfs` côté serveur.
  TANG_BINARY = "/usr/local/sbin/clevis-zfs"

  # Préfixe du tmpfs où la clé est posée temporairement pendant
  # l'enrôlement. Le suffixe aléatoire évite les collisions et le
  # squat. /var/run est un tmpfs sur FreeBSD — la clé ne touche
  # jamais le disque persistant.
  TMPFS_KEY_PREFIX = "/var/run/beryl-tang-key"

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    dry_run = true
    skip_rc_conf = false
    no_commit = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl tang-enroll <host> [options]"
      p.on("-a NAME", "--account=NAME", "Forcer la société (si ambiguë)") { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", "Forcer le domaine") { |v| domain_hint = v }
      p.on("--apply", "Applique réellement les changements (sinon : dry-run, prévisualise sans rien modifier)") { dry_run = false }
      p.on("-R", "--skip-rc-conf", "Ne touche pas à /etc/rc.conf (utile pour debug)") { skip_rc_conf = true }
      p.on("--no-commit", "Ne commite pas le coffre de la société après y avoir copié la clé") { no_commit = true }
      p.on("-h", "--help", "Aide") { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("tang-enroll", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl tang-enroll <host>"
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name

    units = units(host)

    if units.empty?
      STDERR.puts "beryl : aucun pool data ni zroot (`profile: standard`) avec `encryption.mode: tang` déclaré pour #{host.fqdn}"
      STDERR.puts "        Les pools data trouvés et leur mode :"
      host.data_zpools.each do |p|
        m = p.encryption.try(&.mode.to_s) || "(pas chiffré)"
        STDERR.puts "          - #{p.name} : #{m}"
      end
      return EXIT_NO_TANG_POOLS
    end

    # Validation YAML de chaque pool (URLs présentes, threshold cohérent…).
    units.map(&.[1]).uniq.each do |p|
      p.validate!
    rescue ex : Beryl::Config::InvalidEncryptionConfig | Beryl::Config::Zpool::UnknownRaidLevel | Beryl::Config::Zpool::InvalidDiskCount
      STDERR.puts "beryl : config invalide pour #{p.name} — #{ex.message}"
      return EXIT_USAGE
    end

    # Lecture de la clé locale. tang-enroll consomme TOUJOURS la clé
    # locale : c'est le matériel cryptographique qui sera enrôlé via
    # Tang. Sans elle, on ne peut pas faire le bind.
    # Coffre `[tang]` de la société d'abord, fichier du poste en repli ;
    # deux exemplaires différents = erreur.
    found = begin
      Beryl::CLI::KeyStore.resolve(config_root, host)
    rescue ex : Beryl::Encryption::Error
      STDERR.puts "beryl : #{ex.message}"
      return EXIT_KEY_MISSING
    end
    unless found
      STDERR.puts "beryl : clé absente : ni dans le coffre #{host.account_name} [#{Beryl::ZfsKeys::SECTION}] " \
                  "#{Beryl::CLI::KeyStore.var(host)}, ni dans #{Beryl::CLI::KeyStore.file_path(config_root, host)}"
      STDERR.puts "        Cette clé doit avoir été générée par `beryl bootstrap` ou `beryl zpool-create` et est"
      STDERR.puts "        nécessaire pour enrôler les pools en mode tang."
      return EXIT_KEY_MISSING
    end
    key_hex = found.hex
    log "clé : #{found.origin} (empreinte #{Beryl::ZfsKeys.fingerprint(key_hex)})"

    target = Beryl.format_ssh_target(host)
    summary = units.map do |ds, p|
      enc = p.encryption.not_nil!
      "#{ds}(tang×#{enc.tang_urls.size}/#{enc.threshold})"
    end.join(", ")
    log "tang-enroll #{target} : #{units.size} unité(s) à enrôler (#{summary})"

    # Migration douce : une clé connue du seul fichier du poste (serveur
    # installé avant le coffre `[tang]`) y est copiée au passage.
    if found.origin == "fichier"
      if dry_run
        log "DRY-RUN : clé copiée dans le coffre #{host.account_name} [#{Beryl::ZfsKeys::SECTION}] #{Beryl::CLI::KeyStore.var(host)}"
      else
        begin
          Beryl::CLI::KeyStore.ensure_in_vault(host, key_hex, no_commit) { |m| log m }
        rescue ex : Beryl::ZfsKeys::Conflict
          STDERR.puts "beryl : #{ex.message}"
          return EXIT_KEY_MISSING
        end
      end
    end

    if dry_run
      log "DRY-RUN : SSH root@#{host.ssh_host}:#{host.port}"
      units.each do |ds, pool|
        enc = pool.encryption.not_nil!
        tang_args = enc.tang_urls.map { |u| "-t #{u}" }.join(" ")
        log "DRY-RUN :   pré-check : #{ds} chiffré + clé chargée"
        log "DRY-RUN :   pousser clé via stdin SSH → #{TMPFS_KEY_PREFIX}.<rand>"
        log "DRY-RUN :   zfs set keylocation=file://#{TMPFS_KEY_PREFIX}.<rand> #{ds}"
        log "DRY-RUN :   #{TANG_BINARY} bind --use-existing-key --dataset #{ds} #{tang_args}" \
            "#{enc.threshold > 1 ? " --threshold #{enc.threshold}" : ""}"
        log "DRY-RUN :   rm #{TMPFS_KEY_PREFIX}.<rand>"
        log "DRY-RUN :   zfs set keylocation=prompt #{ds}"
      end
      unless skip_rc_conf
        log "DRY-RUN :   sysrc clevis_zfs_enable=YES"
        log "DRY-RUN :   sysrc clevis_zfs_datasets=\"#{units.map(&.[0]).join(" ")}\""
      end
      return EXIT_OK
    end

    # Commandes ZFS en root (sudo -n si beryl n'est pas connecté en root).
    conn = Beryl::CLI::RootConn.new(host.connection)

    # Pre-flight côté serveur.
    log "1 pré-check serveur"
    probe = conn.exec("test -x #{Process.quote(TANG_BINARY)}", raise_on_error: false)
    unless probe.success?
      STDERR.puts "beryl : binaire #{TANG_BINARY} absent ou non exécutable sur #{target}"
      STDERR.puts "        Installez-le par la recette `tang-client` (paquet clevis-zfs) :"
      STDERR.puts "          beryl sync #{host.account_name}/#{host.fqdn} --apply"
      return EXIT_TANG_BINARY_MISSING
    end

    failures = 0
    enrolled_names = [] of String
    units.each do |ds, pool|
      enroll_one(conn, ds, pool.encryption.not_nil!, key_hex)
      enrolled_names << ds
    rescue ex : KeyNotLoaded
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl tang-enroll")} " \
                  "ÉCHEC #{ds} : #{ex.message}"
      STDERR.puts "        Lancez `beryl unlock #{host.account_name}/#{host.fqdn}` puis ré-essayez."
      failures += 1
    rescue ex
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl tang-enroll")} " \
                  "ÉCHEC #{ds} : #{ex.class}: #{ex.message}"
      failures += 1
    end

    if failures > 0
      STDERR.puts "beryl : #{failures}/#{units.size} unité(s) non enrôlée(s)"
      return EXIT_BIND_FAILED
    end

    # Mise à jour /etc/rc.conf pour le déverrouillage automatique au
    # boot. On ajoute les pools enrôlés à la liste existante (idempotent)
    # plutôt que de l'écraser, au cas où l'opérateur aurait déjà des
    # entrées manuelles.
    unless skip_rc_conf
      begin
        update_rc_conf(conn, enrolled_names)
      rescue ex
        STDERR.puts "beryl : enrôlement OK mais update /etc/rc.conf a échoué — #{ex.message}"
        STDERR.puts "        Ajoutez à la main :"
        STDERR.puts "          clevis_zfs_enable=\"YES\""
        STDERR.puts "          clevis_zfs_datasets=\"#{enrolled_names.join(" ")}\""
        return EXIT_RC_CONF_FAILED
      end
    end

    log "tang-enroll #{target} : terminé (#{enrolled_names.size} unité(s) enrôlée(s) : #{enrolled_names.join(", ")} ; auto-unlock au boot activé)"
    log "testez en : `beryl reboot #{host.account_name}/#{host.fqdn}` (puis `beryl status` pour vérifier)"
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
    STDERR.puts "beryl : SSH a échoué — #{ex.message}"
    EXIT_SSH_FAILED
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  # Unités à enrôler, {dataset, pool qui porte sa configuration Tang} : les
  # pools data en mode tang, et `zroot/encrypted` (/home, /opt,
  # /usr/local/etc) quand le pool boot porte `profile: standard` en mode tang.
  def self.units(host : Beryl::Config::ResolvedHost) : Array({String, Beryl::Config::Pool})
    units = host.data_zpools.select { |p| p.encryption.try(&.tang?) || false }.map { |p| {p.name, p} }
    boot_pool = host.zpools.find(&.boot)
    if (bp = boot_pool) && (er = bp.encryption_root) && bp.encryption.try(&.tang?)
      units.unshift({er, bp})
    end
    units
  end

  # Unités pas encore enrôlées : absentes de `clevis_zfs_datasets` (rc.conf
  # du serveur, écrit par l'enrôlement). Pur.
  def self.missing(units : Array(String), rc_value : String) : Array(String)
    units - rc_value.split(/\s+/).reject(&.empty?)
  end

  # Fin de `beryl sync` : enrôlement Tang automatique d'un serveur dont la
  # fiche demande Tang et que rien n'a encore enrôlé (`clevis_zfs_datasets`
  # incomplet) — étape 5 de la mise en route, plus à lancer à la main.
  # Rien si le client Tang manque (recette `tang-client` pas jouée). Déjà
  # enrôlé : rien, la clé n'est pas renvoyée au serveur. Renvoie le code de
  # `tang-enroll` (EXIT_OK si rien à faire).
  def self.after_sync(config_root : String, host : Beryl::Config::ResolvedHost,
                      shell : Beryl::Apply::Shell, dry_run : Bool) : Int32
    names = units(host).map(&.[0])
    return EXIT_OK if names.empty?
    unless shell.exec("test -x #{Process.quote(TANG_BINARY)}", raise_on_error: false).success?
      log "Tang demandé (#{names.join(", ")}) mais #{TANG_BINARY} absent : recette `tang-client` d'abord"
      return EXIT_OK
    end
    rc = shell.exec("sysrc -n clevis_zfs_datasets", raise_on_error: false)
    todo = missing(names, rc.success? ? rc.stdout : "")
    return EXIT_OK if todo.empty?
    if dry_run
      log "DRY-RUN : enrôlement Tang à faire (#{todo.join(", ")}) → `tang-enroll` lancé par `sync --apply`"
      return EXIT_OK
    end
    log "enrôlement Tang automatique (#{todo.join(", ")} pas encore enrôlé)"
    run(config_root, [Beryl::CLI::AccountUtils.host_ref(host), "--apply"])
  end

  # Levée si la clé du dataset n'est pas chargée côté serveur (=
  # `zfs change-key` ne pourrait pas vérifier la clé courante).
  class KeyNotLoaded < Exception
  end

  # Enrôle un dataset chiffré (pool data, ou `zroot/encrypted` du profil
  # standard) en mode tang. Le `ensure` garantit que le tmpfs est nettoyé
  # même en cas d'erreur — la clé sur disque (en RAM) ne doit pas survivre.
  private def self.enroll_one(conn : Beryl::CLI::RootConn, pool_name : String, enc : Beryl::Config::EncryptionConfig, key_hex : String) : Nil
    # 1. Pré-check : pool existe, est chiffré, clé chargée.
    encrypted = conn.exec(
      "zfs get -H -o value encryption #{Process.quote(pool_name)}",
      raise_on_error: false,
    )
    unless encrypted.success? && !encrypted.stdout.strip.in?("off", "-")
      raise "le pool #{pool_name} n'est pas chiffré sur le serveur " \
            "(`zfs get encryption` retourne #{encrypted.stdout.strip.inspect})"
    end

    keystatus = conn.exec(
      "zfs get -H -o value keystatus #{Process.quote(pool_name)}",
      raise_on_error: false,
    )
    status = keystatus.success? ? keystatus.stdout.strip : "unknown"
    unless status == "available"
      raise KeyNotLoaded.new("clé non chargée pour #{pool_name} (keystatus=#{status})")
    end

    # 2. Crée le tmpfs avec la clé. /var/run est un tmpfs sur FreeBSD
    # (jamais sur disque persistant). Suffixe aléatoire pour éviter
    # collisions et squat.
    suffix = Random::Secure.hex(8)
    tmpkey = "#{TMPFS_KEY_PREFIX}.#{suffix}"
    log "2 pousse clé locale dans tmpfs #{tmpkey}"
    push_key_to_tmpfs(conn, tmpkey, key_hex)

    begin
      # 3. Change la propriété keylocation (sans changer la clé !).
      # `zfs set keylocation=...` est différent de `zfs change-key` :
      # change-key génère une NOUVELLE clé (catastrophique ici).
      log "2 zfs set keylocation=file://#{tmpkey} #{pool_name}"
      result = conn.exec(
        "zfs set keylocation=file://#{tmpkey} #{Process.quote(pool_name)}",
        raise_on_error: false,
      )
      unless result.success?
        raise "zfs set keylocation a échoué : exit=#{result.exit_code} stderr=#{result.stderr.strip.inspect}"
      end

      # 4. Bind via Tang. Le shard lit la keylocation, ouvre le
      # fichier, l'enrôle, écrit le JWE dans /var/db/clevis-zfs/.
      tang_args = enc.tang_urls.map { |u| "-t #{Process.quote(u)}" }.join(" ")
      threshold_arg = enc.threshold > 1 ? "--threshold #{enc.threshold}" : ""
      bind_cmd = "#{Process.quote(TANG_BINARY)} bind --use-existing-key " \
                 "--dataset #{Process.quote(pool_name)} #{tang_args} #{threshold_arg}"
      log "3 #{TANG_BINARY} bind --use-existing-key --dataset #{pool_name} (#{enc.tang_urls.size} Tang, threshold #{enc.threshold})"
      bind_result = conn.exec(bind_cmd, raise_on_error: false)
      unless bind_result.success?
        raise "clevis-zfs bind a échoué : " \
              "exit=#{bind_result.exit_code} stderr=#{bind_result.stderr.strip.inspect}"
      end
      stdout_strip = bind_result.stdout.strip
      log "3 #{stdout_strip}" unless stdout_strip.empty?
    ensure
      # 5. Cleanup tmpfs INCONDITIONNEL (même si bind a planté).
      # La clé ne doit pas survivre à tang-enroll.
      conn.exec("rm -f #{Process.quote(tmpkey)}", raise_on_error: false)

      # 6. Restaurer keylocation=prompt. Sans ça, le serveur tenterait
      # de relire la clé depuis le tmpfs supprimé au prochain unlock.
      conn.exec(
        "zfs set keylocation=prompt #{Process.quote(pool_name)}",
        raise_on_error: false,
      )
    end
  end

  # Pousse `key_hex` (64 chars hex) dans `path` côté serveur, mode
  # 0600. Utilise stdin SSH — la clé n'apparaît jamais dans la ligne
  # de commande (visible dans `ps`).
  #
  # Ajoute un newline final au contenu : le shard `clevis-zfs`
  # fait un `.strip` à la lecture, donc l'un comme l'autre marche,
  # mais le newline est plus standard côté Unix.
  private def self.push_key_to_tmpfs(conn : Beryl::CLI::RootConn, path : String, key_hex : String) : Nil
    # `umask 0177` garantit mode 0600 par défaut sur le fichier créé.
    cmd = "umask 0177 && cat > #{Process.quote(path)}"
    result = conn.exec(cmd, stdin: key_hex + "\n", raise_on_error: false)
    unless result.success?
      raise "push de la clé dans #{path} a échoué : " \
            "exit=#{result.exit_code} stderr=#{result.stderr.strip.inspect}"
    end
  end

  # Met à jour `/etc/rc.conf` du serveur pour activer le
  # déverrouillage automatique au boot. Utilise `sysrc` (idempotent
  # par construction) plutôt que d'éditer le fichier à la main.
  #
  # Stratégie pour `clevis_zfs_datasets` : si la variable
  # existe déjà, on prend l'union des datasets existants + les
  # nouveaux. Permet une montée en charge progressive sans écraser
  # un travail manuel précédent.
  private def self.update_rc_conf(conn : Beryl::CLI::RootConn, enrolled_names : Array(String)) : Nil
    log "4 sysrc clevis_zfs_enable=YES"
    enable = conn.exec("sysrc clevis_zfs_enable=YES", raise_on_error: false)
    unless enable.success?
      raise "sysrc clevis_zfs_enable=YES a échoué : exit=#{enable.exit_code} stderr=#{enable.stderr.strip.inspect}"
    end

    # Lecture de la valeur actuelle (vide si la variable n'existe pas).
    current = conn.exec("sysrc -n clevis_zfs_datasets", raise_on_error: false)
    existing = if current.success?
                 current.stdout.strip.split(/\s+/).reject(&.empty?)
               else
                 [] of String
               end
    union = (existing + enrolled_names).uniq
    new_value = union.join(" ")
    log "4 sysrc clevis_zfs_datasets=#{new_value.inspect}"
    set = conn.exec(
      "sysrc clevis_zfs_datasets=#{Process.quote(new_value)}",
      raise_on_error: false,
    )
    unless set.success?
      raise "sysrc clevis_zfs_datasets a échoué : exit=#{set.exit_code} stderr=#{set.stderr.strip.inspect}"
    end
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl tang-enroll")} #{Beryl.format_step(message)}"
  end
end
