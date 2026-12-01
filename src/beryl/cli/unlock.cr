require "option_parser"
require "./scope"
require "./option_errors"
require "ssh"
require "./root_conn"
require "../config"
require "../encryption"
require "./account_utils"
require "./key_store"
require "../unlock_gate"
require "../apply"
require "../i18n"

# Sous-commande `beryl unlock <host>` (étape H4 du chiffrement) :
# importe et déchiffre les pools data chiffrés d'un host après un
# reboot.
#
# Routage par mode (depuis T3 — 28 avril 2026) :
#
# * *mode ssh_unlock* (Option C, défaut historique) — la clé du serveur
#   (coffre `[tang]` de la société, sinon
#   `~/.config/beryl/<société>/<domaine>/keys/<host>.key`, sinon `--key-file`)
#   voyage via stdin SSH jusqu'à `zfs load-key`. Aucune dépendance Tang.
#
# * *mode tang* (Option D) — délègue à `clevis-zfs unlock`
#   sur le serveur. Le binaire interroge Tang en interne, dérive la
#   clé, la pousse à `zfs load-key`. Si Tang échoue (pool pas encore
#   enrôlé juste après bootstrap, trop de Tang injoignables) et que la clé
#   du poste existe, elle prend le relais : `tang-enroll` garde la même
#   clé ZFS (`bind --use-existing-key`), elle reste donc valable.
#
# Flow général :
#
#   1. Pour chaque pool data déclaré chiffré :
#      a. `zpool import -N <pool>` si pas déjà importé.
#      b. Selon le mode :
#         - *ssh_unlock* : `zfs load-key <pool>` avec clé locale via stdin.
#         - *tang* : `clevis-zfs unlock --no-mount --dataset <pool>`.
#      c. `zfs mount -a -l` (côté beryl, garde le contrôle du mount).
#   2. Idempotent : si le pool est déjà importé et la clé chargée,
#      log « déjà déverrouillé » et passe au suivant.
#   3. Actions `freebsd.after_unlock` (host.yml : `service: action`) jouées
#      dans l'ordre (`service <s> <action>`) si au moins une unité était
#      verrouillée et que toutes sont désormais ouvertes. Rien si tout était
#      déjà déverrouillé. Si c'était `zroot/encrypted` (/usr/local/etc), ces
#      actions finissent par `devd restart`, `syslogd reload` et
#      `cron restart` (voir `with_base_reloads`).
#
# Voir `zpool-encryption-architecture.adoc` § « Le modèle SSH unlock »
# pour le contexte complet.
module Beryl::CLI::Unlock
  EXIT_OK                  = 0
  EXIT_USAGE               = 1
  EXIT_SSH_FAILED          = 2
  EXIT_UNEXPECTED          = 3
  EXIT_KEY_MISSING         = 4
  EXIT_NO_DATA_POOLS       = 5
  EXIT_UNLOCK_FAILED       = 6
  EXIT_MISSING_CONFIG      = 7
  EXIT_TANG_BINARY_MISSING = 8
  EXIT_SERVICES_FAILED     = 9

  # Chemin attendu du binaire `clevis-zfs` côté serveur. Le
  # paquet `security/clevis-zfs` (recette `tang-client`) l'installe
  # là.
  TANG_BINARY = "/usr/local/sbin/clevis-zfs"

  def self.run(config_root : String, args : Array(String)) : Int32
    account_hint : String? = nil
    domain_hint : String? = nil
    dry_run = true
    key_file : String? = nil
    skip_after = false
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl unlock <host> [options]"
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("-k PATH", "--key-file=PATH", I18n.t("unlock.option.key-file")) { |v| key_file = v }
      p.on("--skip-after-unlock", I18n.t("unlock.option.skip-after-unlock")) { skip_after = true }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    # Copie AVANT l'analyse : `parse` retire les options reconnues de `args`
    # (`--apply`…), que le rejeu par serveur doit garder.
    all_args = args.dup
    Beryl::CLI.handle_option_errors(parser).parse(args)
    # Une clé fournie à part est celle d'UN serveur : jamais rejouée sur une
    # portée (chaque serveur a sa clé).
    if key_file && Beryl::CLI::Scope.fanning?
      STDERR.puts "beryl : --key-file vaut pour UN serveur, pas pour une portée."
      return EXIT_USAGE
    end
    # Plusieurs serveurs (liste, groupe, domaine, société) : rejouée pour chacun.
    if code = Beryl::CLI::Scope.fan_out("unlock", config_root, all_args, positional) { |a| run(config_root, a) }
      return code
    end

    raw = positional.first?
    unless raw
      STDERR.puts "beryl : hôte non précisé. USAGE : beryl unlock <host>"
      return EXIT_USAGE
    end
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    host = root.resolve(host_name, account_hint: account_hint, domain_hint: domain_hint)
    Beryl.log_host = host.short_name

    encrypted_pools = host.data_zpools.select(&.encrypted?)
    # Lue AVANT toute action : une erreur de configuration arrête tout de suite.
    after = host.after_unlock
    # Datasets sensibles du zroot (profil Option I) : l'encryptionroot partagé
    # `zroot/encrypted` + ses enfants /home,/opt,/usr/local/etc. `find(&.boot)`
    # plutôt que `boot_zpool` (qui LÈVE) : un host sans pool boot (config de test
    # data-only) → enc_root nil, on ne traite alors que les pools data.
    boot_pool = host.zpools.find(&.boot)
    enc_root = boot_pool.try(&.encryption_root)
    enc_root_cfg = boot_pool.try(&.encryption)
    enc_root_tang = !enc_root.nil? && enc_root_cfg.try(&.tang?) == true
    enc_root_ssh = !enc_root.nil? && !enc_root_tang # défaut ssh_unlock si pas tang

    if encrypted_pools.empty? && enc_root.nil?
      STDERR.puts "beryl : aucun pool data ni dataset zroot chiffré (profil) déclaré pour #{host.fqdn}"
      STDERR.puts "        (pools data trouvés : #{host.data_zpools.map(&.name).join(", ")})"
      return EXIT_NO_DATA_POOLS
    end

    # Clé OBLIGATOIRE si au moins une unité est en mode ssh_unlock. En mode
    # tang seul, elle n'est que le repli de Tang : lue si présente. Source :
    # `--key-file` si donné (séquestre papier recopié, autre poste), sinon le
    # coffre `[tang]` de la société puis le fichier du poste — deux
    # exemplaires différents = erreur, beryl ne choisit pas.
    needs_local_key = encrypted_pools.any? { |p| p.encryption.not_nil!.ssh_unlock? } || enc_root_ssh
    key_hex : String? = nil
    key_origin = ""
    begin
      if kf = key_file
        key_hex = read_key_option(kf)
        key_origin = kf == "-" ? "entrée standard" : "--key-file #{kf}"
      elsif found = Beryl::CLI::KeyStore.resolve(config_root, host)
        key_hex = found.hex
        key_origin = found.origin
      end
    rescue ex : Beryl::Encryption::Error
      STDERR.puts "beryl : #{ex.message}"
      return EXIT_KEY_MISSING
    end
    if needs_local_key && key_hex.nil?
      STDERR.puts "beryl : clé absente : ni dans le coffre #{host.account_name} [#{Beryl::ZfsKeys::SECTION}] " \
                  "#{Beryl::CLI::KeyStore.var(host)}, ni dans #{Beryl::CLI::KeyStore.file_path(config_root, host)}"
      STDERR.puts "        Cette clé doit avoir été générée par `beryl bootstrap` ou `beryl zpool-create`."
      STDERR.puts "        Séquestre papier : `beryl unlock #{raw} --key-file <fichier> --apply` (ou `--key-file -`, clé sur un tube)."
      STDERR.puts "        Sans aucun exemplaire, les datasets chiffrés sont définitivement illisibles."
      return EXIT_KEY_MISSING
    end
    if kh = key_hex
      log "clé : #{key_origin} (empreinte #{Beryl::ZfsKeys.fingerprint(kh)})"
    end

    target = Beryl.format_ssh_target(host)
    units = encrypted_pools.map { |p| "#{p.name}(#{mode_label(p)})" }
    units << "#{enc_root}(#{enc_root_tang ? "tang" : "ssh_unlock"})" if enc_root
    log "unlock #{target} : #{units.size} unité(s) chiffrée(s) à déverrouiller (#{units.join(", ")})"

    if dry_run
      log "DRY-RUN : SSH #{enc_root ? "root (commande imposée #{Beryl::UnlockGate::PATH})" : host.connect_user + " + sudo"}@#{host.ssh_host}:#{host.port}"
      encrypted_pools.each do |pool|
        log "DRY-RUN :   zpool import -N #{pool.name}"
        case pool.encryption.not_nil!.mode
        when Beryl::Config::EncryptionConfig::Mode::SshUnlock
          log "DRY-RUN :   echo '<64-char-hex-key>' | zfs load-key #{pool.name}"
        when Beryl::Config::EncryptionConfig::Mode::Tang
          log "DRY-RUN :   #{TANG_BINARY} unlock --no-mount --dataset #{pool.name}#{key_hex ? "   (repli : clé du poste)" : ""}"
        end
        log "DRY-RUN :   zfs mount -a -l"
      end
      if er = enc_root
        # encryptionroot zroot : pas d'import (zroot déjà importé au boot).
        if enc_root_tang
          log "DRY-RUN :   #{TANG_BINARY} unlock --no-mount --dataset #{er}"
        else
          log "DRY-RUN :   echo '<64-char-hex-key>' | zfs load-key #{er}"
        end
        log "DRY-RUN :   zfs mount -a -l   (datasets zroot : /home, /opt, /usr/local/etc)"
      end
      after.each do |sa|
        log "DRY-RUN :   service #{sa.service} #{sa.action}   (after_unlock, si une unité était verrouillée)"
      end
      if er = enc_root
        (with_base_reloads(after, true) - after).each do |sa|
          log "DRY-RUN :   service #{sa.service} #{sa.action}   (si #{er} était verrouillé : /usr/local/etc)"
        end
      end
      return EXIT_OK
    end

    # Commandes ZFS en root. /home chiffré (profil du pool boot) : avant le
    # déverrouillage, sudo est inutilisable (sa configuration est dans
    # /usr/local/etc, chiffré) → connexion `root`, dont les clés sont
    # restreintes à la commande imposée `Beryl::UnlockGate` (opérations ZFS de
    # cette commande seules). Sinon : le compte d'administration + `sudo -n`.
    # Les actions `after_unlock` passent toujours par ce dernier (déverrouillé,
    # sudo refonctionne ; journaux nominatifs).
    admin_conn = Beryl::CLI::RootConn.new(host.connection)
    conn = enc_root ? Beryl::CLI::RootConn.new(host.connection("root")) : admin_conn

    # Pre-flight : si au moins un pool est en mode tang, vérifier que
    # le binaire `clevis-zfs` est présent côté serveur. Sinon
    # erreur claire AVANT de tenter quoi que ce soit (évite le
    # déchiffrement partiel).
    needs_tang = encrypted_pools.any? { |p| p.encryption.not_nil!.tang? } || enc_root_tang
    tang_binary = false
    if needs_tang
      tang_binary = conn.exec("test -x #{Process.quote(TANG_BINARY)}", raise_on_error: false).success?
      if !tang_binary && key_hex
        log "#{TANG_BINARY} absent sur #{target} → clé du poste pour les unités en mode tang"
      elsif !tang_binary
        STDERR.puts "beryl : binaire #{TANG_BINARY} absent ou non exécutable sur #{target}"
        STDERR.puts "        Il est requis pour le `mode: tang`. Installez-le via :"
        STDERR.puts "          beryl sync #{host.account_name}/#{host.fqdn} --apply   (recette tang-client)"
        return EXIT_TANG_BINARY_MISSING
      end
    end

    total = encrypted_pools.size + (enc_root ? 1 : 0)
    failures = 0
    # Une unité au moins ÉTAIT verrouillée → actions `after_unlock`.
    was_locked = false
    # L'encryptionroot zroot (/usr/local/etc) l'était → devd, syslogd et cron relus.
    root_was_locked = false
    # Clés de TOUTES les unités d'abord (/home… puis pools data), montage
    # ensuite, une seule fois (`mount_all`).
    if er = enc_root
      begin
        if unlock_encryption_root(conn, er, enc_root_cfg, key_hex, tang_binary)
          was_locked = true
          root_was_locked = true
        end
      rescue ex
        STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl unlock")} " \
                    "ÉCHEC encryptionroot #{er} : #{ex.class}: #{ex.message}"
        failures += 1
      end
    end
    encrypted_pools.each do |pool|
      was_locked = true if unlock_one(conn, pool, key_hex, tang_binary)
    rescue ex
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl unlock")} " \
                  "ÉCHEC pool #{pool.name} : #{ex.class}: #{ex.message}"
      failures += 1
    end
    # Même après un échec : ce qui est déverrouillé se monte.
    mount_all(conn, (enc_root ? [enc_root] : [] of String) + encrypted_pools.map(&.name))

    if failures > 0
      STDERR.puts "beryl : #{failures}/#{total} unité(s) non déverrouillée(s)"
      STDERR.puts "        after_unlock NON joué (un service peut dépendre de l'unité en échec)" unless after.empty?
      return EXIT_UNLOCK_FAILED
    end
    if skip_after && !after.empty?
      log "after_unlock non joué (--skip-after-unlock) : #{after.map { |sa| "#{sa.service} #{sa.action}" }.join(", ")}"
      after = [] of Beryl::Config::ServiceAction
    end
    # Même avec --skip-after-unlock : devd, syslogd et cron sont dans la base.
    after = with_base_reloads(after, root_was_locked)
    services_failed = was_locked ? run_actions(admin_conn, after) : [] of String
    unless services_failed.empty?
      STDERR.puts "beryl : after_unlock en échec : #{services_failed.join(", ")} (voir `service <nom> status` et ses journaux)"
      return EXIT_SERVICES_FAILED
    end

    log "unlock #{target} : terminé (#{total} unité(s) en ligne)"
    EXIT_OK
  rescue ex : Beryl::Config::Root::HostNotFound
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex : Beryl::Config::InvalidServiceAction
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

  # Clé de `--key-file` : un fichier, ou `-` pour un tube (jamais au
  # clavier : la clé s'afficherait à l'écran). Blancs et majuscules tolérés
  # (clé recopiée du papier par groupes de 4). Un fichier lisible par
  # d'autres est accepté (clé de secours recopiée à la hâte) mais signalé.
  def self.read_key_option(source : String, stdin : IO = STDIN) : String
    if source == "-"
      if stdin.responds_to?(:tty?) && stdin.tty?
        raise Beryl::Encryption::InvalidKey.new(
          "--key-file - : la clé se passe par un TUBE (`… | beryl unlock <host> --key-file - --apply`), pas au clavier"
        )
      end
      return Beryl::Encryption.parse_hex(stdin.gets_to_end, "clé lue sur l'entrée standard")
    end
    raise Beryl::Encryption::InvalidKey.new("--key-file : #{source} introuvable") unless File.file?(source)
    mode = File.info(source).permissions.value & 0o777
    log "⚠ #{source} lisible par d'autres comptes (0#{mode.to_s(8)}) : chmod 0400, puis détruisez-le après usage" if mode & 0o077 != 0
    Beryl::Encryption.parse_hex(File.read(source), "clé #{source}")
  end

  # Étiquette compacte du mode pour les logs.
  private def self.mode_label(pool : Beryl::Config::Pool) : String
    enc = pool.encryption
    return "?" unless enc
    case enc.mode
    when Beryl::Config::EncryptionConfig::Mode::SshUnlock then "ssh"
    when Beryl::Config::EncryptionConfig::Mode::Tang      then "tang×#{enc.tang_urls.size}/#{enc.threshold}"
    else                                                       "?"
    end
  end

  # Déverrouille un pool : import, load-key (par voie selon mode), mount.
  # Idempotent : si le pool est déjà importé et la clé chargée, no-op.
  #
  # `key_hex` peut être nil si le pool est en mode tang (la clé arrive
  # via Tang côté serveur, pas via stdin SSH depuis le poste opérateur).
  # Rend true si le pool ÉTAIT verrouillé (importé ou clé chargée ici).
  private def self.unlock_one(conn : Beryl::CLI::RootConn, pool : Beryl::Config::Pool, key_hex : String?, tang_binary : Bool) : Bool
    pool_name = pool.name
    target = "#{conn.user}@#{conn.host}"
    enc = pool.encryption.not_nil!

    # 1. Import si pas déjà importé. Étape commune aux deux modes.
    listed = conn.exec("zpool list -H -o name #{Process.quote(pool_name)}", raise_on_error: false)
    already_imported = listed.success? && listed.stdout.strip == pool_name
    if already_imported
      log "1 pool #{pool_name} déjà importé sur #{target}"
    else
      log "1 zpool import -N #{pool_name} (sur #{target})"
      result = conn.exec("zpool import -N #{Process.quote(pool_name)}", raise_on_error: false)
      unless result.success?
        raise "zpool import #{pool_name} a échoué : exit=#{result.exit_code} stderr=#{result.stderr.strip.inspect}"
      end
    end

    # 2. Charge la clé selon le mode.
    keystatus = conn.exec("zfs get -H -o value keystatus #{Process.quote(pool_name)}", raise_on_error: false)
    status = keystatus.success? ? keystatus.stdout.strip : "unknown"
    if status == "available"
      log "2 clé déjà chargée pour #{pool_name}"
    else
      case enc.mode
      when Beryl::Config::EncryptionConfig::Mode::SshUnlock
        load_key_via_ssh_stdin(conn, pool_name, key_hex.not_nil!)
      when Beryl::Config::EncryptionConfig::Mode::Tang
        load_key_tang_or_local(conn, pool_name, enc, key_hex, tang_binary)
      end
    end

    # 3. Montage : UNE fois pour toutes les unités, quand toutes les clés
    # sont chargées (`mount_all`). `clevis-zfs unlock` est appelé avec
    # `--no-mount` pour qu'on garde le contrôle ici.
    !already_imported || status != "available"
  end

  # Monte tout ce qui est déchiffrable (`zfs mount -a -l`), UNE fois, APRÈS le
  # chargement de toutes les clés : monté plus tôt, `-l` tentait les clés des
  # unités pas encore traitées (« Key load error: encryption failure »).
  # Puis liste les datasets de chaque unité. Non-zéro (un point de montage
  # déjà occupé…) : journalisé, sans échec — la liste dit ce qui est monté.
  private def self.mount_all(conn : Beryl::CLI::RootConn, units : Array(String)) : Nil
    log "3 zfs mount -a -l (#{units.join(", ")})"
    mount = conn.exec("zfs mount -a -l", raise_on_error: false)
    unless mount.success?
      log "3 zfs mount -a -l a retourné exit=#{mount.exit_code} stderr=#{mount.stderr.strip.inspect[0, 200]}"
    end
    units.each do |unit|
      mounted = conn.exec("zfs list -H -o name,mounted,mountpoint -r #{Process.quote(unit)}", raise_on_error: false)
      next unless mounted.success?
      mounted.stdout.each_line { |line| log "3   #{line.strip}" }
    end
  end

  # Déverrouille l'encryptionroot zroot du profil Option I (`zroot/encrypted`)
  # + ses enfants /home, /opt, /usr/local/etc. Différence avec `unlock_one` :
  # PAS de `zpool import` — le pool boot zroot est déjà importé au boot (sshd
  # tourne dessus). On charge juste la clé (par voie selon le mode) puis on monte.
  # Idempotent : si la clé est déjà chargée, on saute le load-key. csh-safe.
  #
  # `enc_cfg` est la config `encryption:` du pool boot (le mode des datasets).
  # nil ou non-tang ⇒ ssh_unlock (clé locale via stdin). `key_hex` requis alors.
  # Rend true si la clé n'était pas chargée.
  private def self.unlock_encryption_root(conn : Beryl::CLI::RootConn, enc_root : String, enc_cfg : Beryl::Config::EncryptionConfig?, key_hex : String?, tang_binary : Bool) : Bool
    target = "#{conn.user}@#{conn.host}"
    tang = enc_cfg.try(&.tang?) == true

    keystatus = conn.exec("zfs get -H -o value keystatus #{Process.quote(enc_root)}", raise_on_error: false)
    status = keystatus.success? ? keystatus.stdout.strip : "unknown"
    if status == "available"
      log "2 clé déjà chargée pour #{enc_root} (sur #{target})"
    elsif tang
      load_key_tang_or_local(conn, enc_root, enc_cfg.not_nil!, key_hex, tang_binary)
    else
      load_key_via_ssh_stdin(conn, enc_root, key_hex.not_nil!)
    end
    # Montage des enfants (/home, /opt, /usr/local/etc) : `mount_all`.
    status != "available"
  end

  # Services de la BASE démarrés au boot, avant le montage de /usr/local/etc
  # (chiffré), qui n'en relisent la partie locale qu'au démarrage :
  # * devd : /usr/local/etc/devd, lu au démarrage seulement → `restart` ;
  # * syslogd : `include /usr/local/etc/syslog.d` (syslog.conf par défaut),
  #   relu sur SIGHUP → `reload` ;
  # * cron : /usr/local/etc/cron.d, relu seulement si la plus récente des
  #   dates de ses tables change, ce que ce montage ne fait pas → ses tâches
  #   ne tournaient jamais (acme, miroirs des bastions, 22 nov. 2026) ;
  #   `restart`.
  # Ajoutés EN DERNIER (les tâches cron peuvent dépendre des services
  # d'`after_unlock`), dans cet ordre ; un service qu'`after_unlock`
  # nomme déjà n'est pas doublé.
  BASE_RELOADS = [
    Beryl::Config::ServiceAction.new("devd", "restart"),
    Beryl::Config::ServiceAction.new("syslogd", "reload"),
    Beryl::Config::ServiceAction.new("cron", "restart"),
  ]

  def self.with_base_reloads(after : Array(Beryl::Config::ServiceAction), root_was_locked : Bool) : Array(Beryl::Config::ServiceAction)
    return after unless root_was_locked
    named = after.map(&.service)
    after + BASE_RELOADS.reject { |sa| named.includes?(sa.service) }
  end

  # `service <s> <action>` pour chacune, dans l'ordre ; continue après un
  # échec (les suivantes peuvent ne pas en dépendre). Rend les échecs.
  #
  # Même commande que `sync` (`Primitive.service_command`) : entrée fermée,
  # sorties dans un fichier. Lancé nu, un démon gardait la session SSH
  # ouverte (descripteurs hérités) et `unlock` attendait sans fin (`tangd
  # restart` sur zsbg, 20 nov. 2026). Délai : un service bloqué ne fige pas
  # le déverrouillage.
  SERVICE_TIMEOUT = 120

  private def self.run_actions(conn : Beryl::CLI::RootConn, actions : Array(Beryl::Config::ServiceAction)) : Array(String)
    failed = [] of String
    actions.each do |sa|
      label = "service #{sa.service} #{sa.action}"
      result = conn.exec(Beryl::Apply::Primitive.service_command(sa.service, sa.action, SERVICE_TIMEOUT), raise_on_error: false)
      if result.success?
        log "4 #{label} : OK"
      elsif service_missing?("#{result.stderr}\n#{result.stdout}")
        log "4 #{label} : service pas encore installé (aucun script rc.d), ignoré"
      else
        log "4 ÉCHEC #{label} : exit=#{result.exit_code} #{(result.stderr.strip.presence || result.stdout.strip).inspect[0, 200]}"
        failed << "#{sa.service} #{sa.action}"
      end
    end
    failed
  end

  # Script rc.d absent (`service(8)` : « … does not exist in /etc/rc.d or the
  # local startup directories ») : le paquet du service n'est pas encore
  # installé, cas normal entre l'installation et le premier `sync` → ignoré,
  # pas un échec. Pur.
  def self.service_missing?(output : String) : Bool
    output.includes?("does not exist in /etc/rc.d")
  end

  # Mode ssh_unlock — clé locale via stdin SSH (Option C historique).
  private def self.load_key_via_ssh_stdin(conn : Beryl::CLI::RootConn, pool_name : String, key_hex : String) : Nil
    log "2 zfs load-key #{pool_name} (mode ssh_unlock, clé via stdin SSH)"
    load = conn.exec("zfs load-key #{Process.quote(pool_name)}", stdin: key_hex, raise_on_error: false)
    unless load.success?
      raise "zfs load-key #{pool_name} a échoué : exit=#{load.exit_code} stderr=#{load.stderr.strip.inspect}"
    end
  end

  # Mode tang avec repli : Tang d'abord ; en échec (ou binaire absent), la clé
  # du poste si elle existe, sinon l'erreur de Tang remonte.
  private def self.load_key_tang_or_local(conn : Beryl::CLI::RootConn, name : String, enc : Beryl::Config::EncryptionConfig, key_hex : String?, tang_binary : Bool) : Nil
    if tang_binary
      begin
        return load_key_via_tang(conn, name, enc)
      rescue ex
        raise ex unless key_hex
        log "2 Tang en échec pour #{name} (#{ex.message}) → repli sur la clé du poste"
      end
    end
    load_key_via_ssh_stdin(conn, name, key_hex.not_nil!)
  end

  # Mode tang — délègue à `clevis-zfs unlock` sur le serveur.
  # Le binaire :
  #   1. lit le JWE local /var/db/clevis-zfs/<dataset_aplati>.jwe ;
  #   2. dialogue avec les Tangs configurés (single ou SSS multi-Tang) ;
  #   3. dérive la clé, la pousse à `zfs load-key` via stdin (côté shard) ;
  #   4. avec `--no-mount`, ne fait PAS le mount (beryl s'en occupe).
  #
  # La clé hex ne transite jamais par beryl en mode tang — c'est tout
  # l'intérêt du modèle (Tang reste la seule autorité de la clé).
  private def self.load_key_via_tang(conn : Beryl::CLI::RootConn, pool_name : String, enc : Beryl::Config::EncryptionConfig) : Nil
    urls_summary = if enc.tang_urls.size == 1
                     enc.tang_urls.first
                   else
                     "#{enc.tang_urls.size} Tangs, threshold #{enc.threshold}"
                   end
    log "2 #{TANG_BINARY} unlock --no-mount --dataset #{pool_name} (mode tang : #{urls_summary})"
    cmd = "#{Process.quote(TANG_BINARY)} unlock --no-mount --dataset #{Process.quote(pool_name)}"
    result = conn.exec(cmd, raise_on_error: false)
    unless result.success?
      raise "clevis-zfs unlock #{pool_name} a échoué : " \
            "exit=#{result.exit_code} stderr=#{result.stderr.strip.inspect}"
    end
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl unlock")} #{Beryl.format_step(message)}"
  end
end
