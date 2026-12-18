require "option_parser"
require "./scope"
require "./option_errors"
require "../config"
require "../apply"
require "../vrack_zone"
require "../vrack_wireguard"
require "../unlock_gate"
require "ssh"
require "./account_utils"
require "./dns_record"
require "./fleet_job"
require "./tang_enroll"
require "../i18n"

# Sous-commande `beryl sync <host>` : applique sur le serveur FreeBSD
# (déjà bootstrappé) les *recettes* déclarées dans le dossier
# d'orchestration du host.
#
# Architecture à 2 niveaux (cf. `apply-recipes-architecture.adoc`) :
#   * recettes YAML reliées par `requires:` (résolution récursive,
#     tri topologique, détection de cycle) ;
#   * primitives Crystal natives idempotentes (`pkg-install`, …).
#
# Dossiers lus :
#   * recettes PRIVÉES de la société : `<config>/<société>/recipes/` ;
#   * dépôt central : `<recipes.local_path>/recipes/`
#     (défaut `<config>/recipes/recipes/`).
#
# Priorité de résolution : recettes de la société > dépôt central. Idempotence :
# chaque primitive lit l'état réel via SSH avant d'agir. Dry-run par
# défaut (calcule le plan sans rien modifier) ; `--apply` pour appliquer.
module Beryl::CLI::Apply
  EXIT_OK         =  0
  EXIT_USAGE      =  1
  EXIT_UNEXPECTED =  3
  EXIT_SSH_FAILED =  4
  EXIT_NO_FREEBSD = 10
  EXIT_RECIPE     = 11
  # Serveur nommé explicitement mais `installed: false` : à bootstrapper d'abord.
  EXIT_NOT_INSTALLED = 12

  # Interface physique du vRack d'OVH, remplacée par le tunnel sur un vRack
  # WireGuard (`vrack.transport: wireguard`).
  VRACK_INTERFACE_RECIPE = "vrack-interface"
  VRACK_WIREGUARD_RECIPE = "vrack-wireguard"

  # Host en vRack WireGuard : `vrack-interface` remplacée par
  # `vrack-wireguard` à son rang (déclarée ailleurs dans la liste : déplacée
  # à ce rang). Sans `vrack-interface` dans la liste, rien ne change.
  def self.wireguard_in_place_of_interface(recipes : Array(Beryl::Apply::Recipe), resolver : Beryl::Apply::Resolver,
                                           host : Beryl::Config::ResolvedHost) : Array(Beryl::Apply::Recipe)
    return recipes unless host.vrack_wireguard? && recipes.any? { |r| r.name == VRACK_INTERFACE_RECIPE }
    wg = recipes.find { |r| r.name == VRACK_WIREGUARD_RECIPE } ||
         resolver.resolve([VRACK_WIREGUARD_RECIPE]).find { |r| r.name == VRACK_WIREGUARD_RECIPE } ||
         raise "recette #{VRACK_WIREGUARD_RECIPE} introuvable"
    log "vRack WireGuard sur #{host.fqdn} : #{VRACK_INTERFACE_RECIPE} remplacée par #{VRACK_WIREGUARD_RECIPE}, à son rang"
    recipes.reject { |r| r.name == VRACK_WIREGUARD_RECIPE }.map { |r| r.name == VRACK_INTERFACE_RECIPE ? wg : r }
  end

  def self.run(config_root : String, args : Array(String)) : Int32
    dry_run = true
    parallel : Int32? = nil
    sequential = false
    canary : String? = nil
    detach = false
    status = false
    job_dir : String? = nil
    declared_only = false
    account_hint : String? = nil
    domain_hint : String? = nil
    positional = [] of String

    parser = OptionParser.new do |p|
      p.banner = "USAGE : beryl sync <host|groupe|domaine|société|a,b,…> [recette,…] [options]"
      p.separator I18n.t("sync.help.hostname")
      p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
      p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
      p.on("--apply", I18n.t("common.option.apply")) { dry_run = false }
      p.on("--parallel=N", I18n.t("sync.option.parallel")) do |v|
        n = Beryl::CLI::FleetJob.parse_parallel(v)
        n == 0 ? (sequential = true) : (parallel = n)
      end
      p.on("--no-parallel", I18n.t("sync.option.no-parallel")) { sequential = true }
      p.on("--canary=HOST", I18n.t("common.option.canary")) { |v| canary = v }
      p.on("--detach", I18n.t("sync.option.detach")) { detach = true }
      p.on("--status", I18n.t("sync.option.status")) { status = true }
      p.on("--job=DIR", I18n.t("common.option.job")) { |v| job_dir = v }
      p.on("--declared-only", I18n.t("sync.option.declared-only")) { declared_only = true }
      p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
      p.unknown_args { |rest, _| positional = rest }
    end
    Beryl::CLI.handle_option_errors(parser).parse(args)
    return Beryl::CLI::FleetJob.status("sync", positional.first?) if status
    # Portée puis recettes, chacune une liste à virgules (Scope.args).
    raw, adhoc_recipes = Beryl::CLI::Scope.args("sync", positional, "recettes") || return EXIT_USAGE
    if jd = job_dir
      return Beryl::CLI::FleetJob.run(jd, Beryl::CLI::FleetJob.self_cmd(config_root))
    end
    if (n = parallel) && n < 1
      STDERR.puts "beryl : --parallel attend un entier ≥ 1."
      return EXIT_USAGE
    end

    unless raw
      STDERR.puts "beryl : portée non précisée. USAGE : beryl sync <host|domaine|société> [recette,…]"
      return EXIT_USAGE
    end
    # Liste après la portée, optionnelle : recettes nommées à appliquer en
    # ONE-OFF (non persistées dans la config), ex. une rotation de clé.
    adhoc_recipes = adhoc_recipes.uniq
    parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
    host_name = parsed[:host]
    account_hint ||= parsed[:account]
    domain_hint ||= parsed[:domain]

    root = Beryl::Config::Root.load(config_root)
    @@fleet_root = root
    # Portée : host, domaine OU société (comme rotate-key). `apply example.net`
    # → tous les hosts du domaine ; `apply acme` → toute la société.
    list = raw.includes?(',')
    if list && !(unknown = unknown_parts(root, raw, account_hint, domain_hint)).empty?
      STDERR.puts "beryl : élément(s) inconnu(s) dans la liste #{raw} : #{unknown.join(", ")} (ni host, ni groupe, ni domaine, ni société)."
      return EXIT_USAGE
    end
    hosts = list ? resolve_list(root, raw, account_hint, domain_hint) : resolve_hosts(root, host_name, account_hint, domain_hint)
    if hosts.empty?
      STDERR.puts "beryl : portée inconnue : #{raw} (ni host, ni groupe, ni domaine, ni société). " \
                  "Sociétés configurées : #{root.accounts.keys.sort.join(", ")}"
      return EXIT_USAGE
    end
    log "portée #{raw} → #{hosts.size} hosts : #{hosts.map(&.short_name).join(", ")}" if hosts.size > 1

    # `installed: false` (pas encore bootstrappé) : sauté sur une portée
    # (société, domaine), comme update/upgrade/os-upgrade ; refusé s'il est
    # nommé explicitement — au lieu d'un échec de connexion SSH.
    single_host = !list && host_scope?(root, host_name, account_hint, domain_hint)
    # Serveurs NOMMÉS d'une liste (`zgra,zrbx`) : traités comme un serveur nommé.
    named = list ? named_hosts(root, raw, account_hint, domain_hint) : Set(String).new
    pending, hosts = split_installed(hosts)
    if !pending.empty? && single_host
      STDERR.puts not_installed_message(pending.first)
      return EXIT_NOT_INSTALLED
    end
    pending.each { |h| log "#{h.fqdn} : pas encore installé (installed: false) → sauté." }
    if hosts.empty?
      STDERR.puts "beryl : aucun serveur installé dans la portée #{raw}."
      return EXIT_USAGE
    end
    # Recette nommée jouée sur AUCUN serveur de la portée (faute de frappe,
    # recette déclarée nulle part) : refus avant de rien lancer, au lieu d'un
    # « sautée » sur chaque serveur.
    adhoc_others, _ = split_hostname_phase(adhoc_recipes)
    unless adhoc_others.empty?
      restricted = hosts.reject { |h| single_host || named.includes?(h.fqdn) }
      unused = unused_adhoc(config_root, hosts, adhoc_others) { |h| declared_only || restricted.includes?(h) }
      unless unused.empty?
        STDERR.puts "beryl sync : recette(s) jouée(s) sur aucun serveur de la portée #{raw} : #{unused.join(", ")} " \
                    "(inconnue, ou déclarée par aucun d'eux dans apply_recipes:) — rien n'est lancé."
        return EXIT_USAGE
      end
    end

    # `--apply` sur plusieurs serveurs : tâche de flotte PAR DÉFAUT (canari puis
    # N à la fois, cf. FleetJob ; N = --parallel, sinon le réglage `parallel:`,
    # sinon 4), chaque serveur traité par un `beryl sync <fqdn> [recette]
    # --apply` enfant. `--no-parallel` : un après l'autre, sortie à l'écran.
    # En dry-run, le plan reste séquentiel (lecture seule, d'un seul tenant).
    if !sequential && !dry_run && hosts.size > 1
      n = Beryl::CLI::FleetJob.parallel_for(hosts, parallel)
      fqdns = hosts.map(&.fqdn)
      if c = canary
        first = hosts.find { |h| h.fqdn == c || h.short_name == c }
        unless first
          STDERR.puts "beryl : canari « #{c} » absent de la portée #{raw}."
          return EXIT_USAGE
        end
        fqdns = [first.fqdn] + (fqdns - [first.fqdn])
      end
      child_args = (adhoc_recipes.empty? ? [] of String : [adhoc_recipes.join(",")]) + ["--apply"]
      # Recette ponctuelle : chaque enfant ne voit qu'UN serveur (nommé) ; la
      # règle « seulement là où elle est déclarée » lui est passée, sauf si
      # TOUS les serveurs de la portée ont été nommés.
      child_args << "--declared-only" if !adhoc_recipes.empty? && !hosts.all? { |h| named.includes?(h.fqdn) }
      groups = hosts.compact_map { |h| h.reboot_group.try { |g| {h.fqdn, g} } }.to_h
      log "portée #{raw} : #{fqdns.size} serveurs → canari #{fqdns.first}, puis #{n} en parallèle"
      dir = Beryl::CLI::FleetJob.create("sync", raw, fqdns, child_args, n, groups,
        account: hosts.first.account_name, config_root: config_root)
      if detach
        pid = Beryl::CLI::FleetJob.detach(dir, Beryl::CLI::FleetJob.self_cmd(config_root))
        log "tâche #{File.basename(dir)} lancée en arrière-plan (pid #{pid}) — suivi : `beryl sync --status`"
        return EXIT_OK
      end
      return Beryl::CLI::FleetJob.run(dir, Beryl::CLI::FleetJob.self_cmd(config_root))
    end

    # Une erreur sur un host ne doit pas avorter le reste de la flotte :
    # apply_one capture ses propres erreurs et renvoie un code EXIT.
    worst = EXIT_OK
    # Recette ponctuelle sur un domaine ou une société : seuls les serveurs
    # qui la déclarent l'appliquent (cf. adhoc_requests).
    hosts.each do |host|
      # Serveur nommé (seul ou dans une liste) : la recette ponctuelle vaut
      # pour lui ; domaine, société, groupe : seulement là où elle est déclarée.
      rc = Beryl.with_log_host(host.short_name) do
        apply_one(config_root, host, adhoc_recipes, dry_run, restrict_adhoc: declared_only || (!single_host && !named.includes?(host.fqdn)))
      end
      worst = rc unless rc == EXIT_OK
    end
    worst
  rescue ex : Beryl::Config::Root::AmbiguousHost
    STDERR.puts "beryl : #{ex.message}"
    EXIT_USAGE
  rescue ex
    STDERR.puts "beryl : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  end

  # {non installés, installés} (`installed: false`, host.yml ou réglage commun).
  def self.split_installed(hosts : Array(Beryl::Config::ResolvedHost)) : Tuple(Array(Beryl::Config::ResolvedHost), Array(Beryl::Config::ResolvedHost))
    hosts.partition { |h| !h.installed? }
  end

  # D'où vient le `installed: false` d'un serveur : {fichier relatif à la
  # racine de configuration, portée du réglage}, portée nil quand c'est le
  # host.yml du serveur lui-même.
  def self.installed_origin(host : Beryl::Config::ResolvedHost) : Tuple(String, String?)
    src = host.installed_source
    return {"_default.yml", "tous les serveurs"} unless src
    root = File.dirname(host.account.path)
    rel = src.starts_with?("#{root}/") ? src[(root.size + 1)..] : src
    scope = if src == host.node.source_path
              nil
            elsif (g = host.group) && src == g.source_path
              "tout le groupe #{g.name}"
            elsif src == host.domain.source_path
              "tout le domaine #{host.domain.name}"
            else
              "toute la société #{host.account.name}"
            end
    {rel, scope}
  end

  # Refus d'un serveur `installed: false` : dit quel fichier le déclare et,
  # pour un réglage commun (groupe, domaine, société), que beryl n'y touche pas.
  def self.not_installed_message(host : Beryl::Config::ResolvedHost) : String
    ref = Beryl::CLI::AccountUtils.host_ref(host)
    rel, scope = installed_origin(host)
    if scope
      "beryl : #{host.fqdn} refusé : `installed: false` dans #{rel} vaut pour #{scope}. " \
      "Serveur déjà installé : retirez cette ligne. Sinon : `beryl bootstrap #{ref} --apply`."
    else
      "beryl : #{host.fqdn} refusé : `installed: false` dans #{rel}. " \
      "Lancez d'abord `beryl bootstrap #{ref} --apply`, qui retire cette ligne."
    end
  end

  # La portée désigne-t-elle UN serveur (et non un domaine ou une société) ?
  private def self.host_scope?(root : Beryl::Config::Root, scope : String, account_hint : String?, domain_hint : String?) : Bool
    root.resolve(scope, account_hint: account_hint, domain_hint: domain_hint)
    true
  rescue Beryl::Config::Root::HostNotFound | Beryl::Config::Root::UnknownDomain
    false
  end

  # Portée d'apply → liste de hosts. Host d'abord (le plus précis), sinon
  # domaine (dans toute société, ou celle forcée par -a), sinon société
  # entière (tous les hosts de tous ses domaines).
  private def self.resolve_hosts(root : Beryl::Config::Root, scope : String, account_hint : String?, domain_hint : String?) : Array(Beryl::Config::ResolvedHost)
    begin
      return [root.resolve(scope, account_hint: account_hint, domain_hint: domain_hint)]
    rescue Beryl::Config::Root::HostNotFound | Beryl::Config::Root::UnknownDomain
      # pas un host → on tente domaine puis société.
    end

    root.accounts.each_value do |account|
      next if account_hint && account.name != account_hint
      if domain = account.domain?(scope)
        return resolve_domain_hosts(root, account, domain)
      end
    end

    if account = root.account?(scope)
      return account.domains.values.flat_map { |domain| resolve_domain_hosts(root, account, domain) }
    end

    # Groupe (`<domaine>/<groupe>.group.yml` + `<groupe>/*.host.yml`) : ses
    # serveurs, dans tous les domaines qui en ont un de ce nom (sauf -a/-d).
    group_hosts = [] of Beryl::Config::ResolvedHost
    root.accounts.each_value do |acct|
      next if account_hint && acct.name != account_hint
      acct.domains.each_value do |domain|
        next if domain_hint && domain.name != domain_hint
        next unless group = domain.groups[scope]?
        group.hosts.each_key do |hn|
          group_hosts << root.resolve(hn, account_hint: acct.name, domain_hint: domain.name)
        rescue
          next
        end
      end
    end
    group_hosts
  end

  # Éléments d'une liste qui ne désignent aucun serveur (faute de frappe…) :
  # refusés plutôt qu'ignorés en silence.
  def self.unknown_parts(root : Beryl::Config::Root, scope : String, account_hint : String?, domain_hint : String?) : Array(String)
    scope.split(',').map(&.strip).reject(&.empty?).select { |part| resolve_hosts(root, part, account_hint, domain_hint).empty? }
  end

  # FQDN des éléments d'une liste qui sont des SERVEURS (et non un groupe, un
  # domaine ou une société).
  private def self.named_hosts(root : Beryl::Config::Root, scope : String, account_hint : String?, domain_hint : String?) : Set(String)
    scope.split(',').map(&.strip).reject(&.empty?).compact_map do |part|
      root.resolve(part, account_hint: account_hint, domain_hint: domain_hint).fqdn
    rescue Beryl::Config::Root::HostNotFound | Beryl::Config::Root::UnknownDomain
      nil
    end.to_set
  end

  # Portée LISTE `a,b,c` : union des portées citées (serveur, groupe, domaine,
  # société), dans l'ordre de la liste, sans doublon. Pur côté config.
  def self.resolve_list(root : Beryl::Config::Root, scope : String, account_hint : String?, domain_hint : String?) : Array(Beryl::Config::ResolvedHost)
    scope.split(',').map(&.strip).reject(&.empty?)
      .flat_map { |part| resolve_hosts(root, part, account_hint, domain_hint) }.uniq(&.fqdn)
  end

  private def self.resolve_domain_hosts(root : Beryl::Config::Root, account : Beryl::Config::Account, domain : Beryl::Config::Domain) : Array(Beryl::Config::ResolvedHost)
    domain.all_hosts.keys.compact_map do |hn|
      root.resolve(hn, account_hint: account.name, domain_hint: domain.name)
    rescue
      nil
    end
  end

  # Applique les recettes à UN host. Retourne un code EXIT. Capture ses
  # erreurs (recette, SSH…) pour ne pas avorter une boucle de flotte.
  private def self.apply_one(config_root : String, host : Beryl::Config::ResolvedHost, adhoc_recipes : Array(String), dry_run : Bool, restrict_adhoc : Bool = false) : Int32
    host.apply_all_credentials_to_env!

    # Apply gère FreeBSD, et Linux sous systemd pour les recettes qui le
    # déclarent (`systems:`). Le système déclaré (`os:` du host.yml) est
    # comparé plus bas à celui que le serveur annonce (`uname -s`).
    unless {Beryl::Apply::FREEBSD, Beryl::Apply::LINUX}.includes?(host.os)
      STDERR.puts "beryl : #{host.fqdn} ignoré (apply = os: freebsd ou linux, os : #{host.os})."
      return EXIT_USAGE
    end
    # Un host virtuel (pas de `.host.yml`) n'a pas de connexion.
    if host.virtual
      log "#{host.fqdn} : host virtuel, rien à appliquer."
      Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::UPTODATE, "host virtuel")
      return EXIT_OK
    end
    # Garde-fou : un host `protected: true` refuse un apply RÉEL (écriture). Le
    # dry-run (plan, lecture seule) reste permis. Pour les serveurs sensibles
    # (cible de pentest, gelés). Générique — aucun nom d'hôte en dur (libre).
    if !dry_run && host.protected?
      log "#{host.fqdn} : protégé (protected: true) → apply RÉEL refusé (le plan est le défaut, sans --apply)."
      Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::CANCELLED, "protégé (protected: true)")
      return EXIT_OK
    end

    search_path = recipes_search_path(config_root, host)

    unless (skip = host.skip_recipes).empty?
      removed = (apply_recipes_list(host) + user_shell_recipe_requests(host)).select { |req| skip.includes?(req.name) }
      log "écartées (skip_recipes de #{host.fqdn}) : #{removed.map(&.name).uniq.join(", ")}" unless removed.empty?
    end
    declared = declared_requests(host)
    resolver = Beryl::Apply::Resolver.new(search_path)
    requests = declared
    adhoc_others, adhoc_hostname = split_hostname_phase(adhoc_recipes)
    # `hostname` seul : la phase intégrée, aucune recette.
    requests = [] of RecipeRequest if adhoc_hostname && adhoc_others.empty?
    unless adhoc_others.empty?
      requests, undeclared = adhoc_selection(adhoc_others, declared, adhoc_closure(resolver, declared, adhoc_others, restrict_adhoc), restrict_adhoc)
      undeclared.each { |r| log "#{host.fqdn} : recette `#{r}` non déclarée (apply_recipes:) → sautée." }
      if requests.empty?
        Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::UPTODATE,
          "sauté — #{undeclared.map { |r| "`#{r}`" }.join(", ")} non déclarée#{undeclared.size > 1 ? "s" : ""}")
        return EXIT_OK
      end
    end
    recipes = resolver.resolve(requests.map(&.name).uniq)

    # Garde vRack : une recette `requires_vrack: true` (ex. pkg-repo-acme, qui
    # joint le builder de paquets sur le vRack) est ÉCARTÉE si le host n'a pas
    # d'IP vRack (ex. han, GAME1). Évite un apply qui échouerait pour rien.
    if host.vrack_ip.nil? && (skipped = recipes.select(&.requires_vrack)).size > 0
      log "écartées (pas de vRack sur #{host.fqdn}) : #{skipped.map(&.name).join(", ")}"
      recipes = recipes.reject(&.requires_vrack)
    end
    # vRack imité par WireGuard : pas d'interface physique à configurer, le
    # tunnel en tient lieu, À SA PLACE dans l'ordre (les recettes qui
    # requièrent vrack-interface trouvent le réseau privé déjà monté).
    recipes = wireguard_in_place_of_interface(recipes, resolver, host)

    # Réconciliation des comptes : phase intégrée (sauf mode ad-hoc),
    # pilotée par `freebsd.users` — TOUJOURS, même sans apply_recipes. La
    # liste users devient source unique : bootstrap crée, apply réconcilie.
    if adhoc_recipes.empty? && (users_recipe = build_users_recipe(host))
      recipes = [users_recipe] + recipes
    end
    # Nom d'hôte : phase intégrée, en tête — les clés d'identité des comptes
    # portent ensuite le nom complet. En mode ad-hoc, seulement si demandée
    # (`beryl sync <host> hostname`, ex. renommer avant un long build).
    if (adhoc_recipes.empty? || adhoc_hostname) && host.os == Beryl::Apply::FREEBSD
      recipes = [build_hostname_recipe(host)] + recipes
    end

    if recipes.empty?
      log "aucune recette ni user à réconcilier pour #{host.fqdn}."
      return EXIT_OK
    end

    # Connexion par l'utilisateur sudo (`connect_user` : `user:` explicite,
    # sinon le user sudo-capable, par ordre alphabétique) — le SSH root est
    # coupé sur les hôtes durcis.
    ssh_user = host.connect_user
    log "cible : #{Beryl.format_ssh_target(host)} (user SSH : #{ssh_user})"
    log "recettes (ordre résolu) : #{recipes.map(&.name).join(" → ")}"

    # Machine virtuelle : nom et dimensions de la fiche, sur son porteur.
    # Avant toute connexion à la VM, qui peut redémarrer ici.
    if host.vm? && adhoc_recipes.empty?
      begin
        carrier, spec = Beryl::CLI::Bootstrap.vm_request(@@fleet_root || Beryl::Config::Root.load(config_root), host)
        unless Beryl::CLI::VmSync.run(config_root, host, carrier, spec, fleet_hosts(config_root), dry_run)
          log I18n.t("vm.sync.stopped", host: host.fqdn)
          return EXIT_OK
        end
      rescue ex : Beryl::CLI::Bootstrap::VmFailed
        STDERR.puts I18n.t("vm.sync.refused", message: ex.message)
        return ex.code
      end
    end

    conn = host.connection(ssh_user)
    uname = conn.exec("uname -s", raise_on_error: false).stdout.strip
    # FreeBSD, ou Linux sous systemd (VM confiée par un client) : seules les
    # recettes et primitives qui déclarent `linux` y sont jouées.
    os =
      case uname
      when "FreeBSD" then Beryl::Apply::FREEBSD
      when "Linux"
        if conn.exec("test -d /run/systemd/system", raise_on_error: false).success?
          Beryl::Apply::LINUX
        end
      end
    unless os
      STDERR.puts "beryl : #{host.fqdn} : connexion #{ssh_user}@ impossible, ou système non pris en charge " \
                  "(uname -s = #{uname.inspect} ; FreeBSD ou Linux sous systemd attendu)"
      if pj = host.proxy_jump(ssh_user)
        STDERR.puts "  (accès via le bastion #{pj} → IP vRack #{host.ssh_host} : est-elle montée et joignable ? " \
                    "appliquez d'abord `vrack-interface` seul, validez, PUIS `sshd-vrack-only`.)"
      end
      return EXIT_NO_FREEBSD
    end
    unless os == host.os
      STDERR.puts "beryl : #{host.fqdn} : le host.yml déclare os: #{host.os}, le serveur répond #{uname} — " \
                  "corrigez `os:` avant d'appliquer quoi que ce soit."
      return EXIT_NO_FREEBSD
    end
    if (other = recipes.reject(&.systems.includes?(os))).size > 0
      log "écartées (pas prévues pour #{os}) : #{other.map(&.name).join(", ")}"
      recipes = recipes - other
      if recipes.empty?
        log "aucune recette pour #{os} sur #{host.fqdn}."
        return EXIT_OK
      end
    end

    # Escalade : si on n'est pas root, on vérifie que sudo NOPASSWD marche
    # (les opérations root passent alors par sudo, cf. `Apply.root_shell`).
    if ssh_user != "root" && !conn.exec("sudo -n true", raise_on_error: false).success?
      STDERR.puts "beryl : #{host.fqdn} : #{ssh_user} ne peut pas sudo sans mot de passe " \
                  "(sudo -n échoue). Vérifiez `%wheel NOPASSWD` + l'appartenance à wheel (ou `sudo: true`)."
      return EXIT_SSH_FAILED
    end
    # Une seule session distante pour tout le sync, repli ssh par commande.
    shell = opened = Beryl::Apply.root_shell(conn, ssh_user)
    vars = {
      "company"  => host.account_name,
      "fqdn"     => host.fqdn,
      "hostname" => host.short_name,
      "domain"   => host.domain_name,
    }
    # IP vRack (déclarée une seule fois via `vrack-interface: { ip }`) → `{{ vrack_ip }}`.
    # Absente si l'hôte n'est pas dans un vRack : une recette qui y fait référence
    # échouera alors explicitement (UnknownVariable), ce qui est le bon comportement.
    if vip = host.vrack_ip
      vars["vrack_ip"] = vip
    end
    # IP publique (IPv4) de l'hôte (champ `inventory.ipv4`, renseigné par
    # `beryl info --refresh`) → `{{ public_ip }}`. Permet aux recettes de
    # binder un service public sans coder l'IP en dur (ex. `listen
    # {{ public_ip }}:443`). Chaque hôte fournit LA sienne. Absente (donc
    # UnknownVariable explicite) si l'IP publique n'est pas connue.
    if pip = host.inventory.ipv4
      vars["public_ip"] = pip
    end
    # IP publique IPv6 (champ `inventory.ipv6`) → `{{ public_ip6 }}`, pour binder un
    # service en dual-stack (ex. `listen [{{ public_ip6 }}]:443`). Absente
    # (UnknownVariable explicite) si l'hôte n'a pas d'IPv6 connue.
    if pip6 = host.inventory.ipv6
      vars["public_ip6"] = pip6
    end
    # Passerelle IPv6 de l'hébergeur (`inventory.ipv6_gateway`) → `{{ public_ip6_gateway }}`
    # (défaut de netif-ipv6). Absente : UnknownVariable explicite.
    if gw6 = host.inventory.ipv6_gateway
      vars["public_ip6_gateway"] = gw6
    end
    # DNS interne du vRack (`Beryl::VrackZone`), lu dans TOUTES les fiches du
    # même vRack : zone, données (`unbound-vrack`), serveurs de la zone et
    # zone inverse (`vrack-resolver`). Absents hors vRack ou sans bastion
    # (UnknownVariable explicite dans une recette qui s'en sert).
    # Réseau du vRack (`vrack.subnet`) → `{{ vrack_subnet }}` : défaut des
    # `allow_from` des recettes (tang-server, mirror-http…), sans recopier le
    # réseau dans chaque recette. Absent : UnknownVariable explicite.
    if subnet = host.vrack_subnet
      vars["vrack_subnet"] = subnet
      # Longueur de préfixe (`24`) → `{{ vrack_prefix_len }}` : adresse
      # d'interface `{{ vrack_ip }}/{{ vrack_prefix_len }}`.
      if bits = Beryl::VrackWireguard.prefix_length(subnet)
        vars["vrack_prefix_len"] = bits
      end
    end
    if host.vrack_ip && (vname = host.vrack_name)
      fleet = fleet_hosts(config_root)
      peers = Beryl::VrackZone.peers(fleet, vname)
      # Alias en conflit : refus avant toute écriture, sur tout host du vRack
      # (une zone fausse servie par les bastions casserait tous les clients).
      Beryl::VrackZone.check_aliases!(peers)
      vars["vrack_zone"] = host.vrack_zone
      vars["vrack_local_data"] = Beryl::VrackZone.local_data(peers, host.vrack_zone)
      stubs = Beryl::VrackZone.stub_addrs(peers)
      vars["vrack_stub_addrs"] = stubs unless stubs.empty?
      if rz = Beryl::VrackZone.reverse_zone(host.vrack_subnet)
        vars["vrack_reverse_zone"] = rz
      end
      # vRack imité par WireGuard : pairs du maillage (recette vrack-wireguard).
      # Toujours définies (éventuellement vides) : un pair sans clé publique
      # déclarée est simplement absent, signalé dans le journal.
      if host.vrack_wireguard?
        members = Beryl::VrackWireguard.members(fleet, vname)
        vars["vrack_wireguard_peers"] = Beryl::VrackWireguard.peers_conf(members, host.short_name)
        vars["vrack_wireguard_peer_ips"] = Beryl::VrackWireguard.peer_ips(members, host.short_name)
        vars["vrack_wireguard_port"] = host.vrack_wireguard_port
        missing = Beryl::VrackWireguard.missing_keys(members, host.short_name)
        log "vRack WireGuard : pas encore de clé publique pour #{missing.join(", ")} (`vrack.wireguard_public_key`), tunnel vers eux absent" unless missing.empty?
      end
    end
    vars["root_ssh_login"] = root_ssh_login(host)
    vars["os"] = os
    # Dossier de configuration des paquets → `{{ pkg_etc }}` : /usr/local/etc
    # sous FreeBSD (ports), /etc sous Linux (paquets de la distribution). Une
    # recette portable y écrit sans dupliquer ses étapes (monitrc, monit.d…).
    vars["pkg_etc"] = os == Beryl::Apply::LINUX ? "/etc" : "/usr/local/etc"
    # Action monit au RETOUR à la normale, sans courriel → `else if succeeded
    # then {{ monit_quiet_recovery }}`. Toute action sauf `ignore` passe par
    # l'envoi d'alerte de monit (event.c, _handleAction) : `exec "/usr/bin/true"`
    # n'évitait PAS le mail « … succeeded ». `ignore` n'existe qu'à partir de
    # monit 5.34 (FreeBSD) ; SUSE a la 5.26 : rien de mieux qu'un exec neutre.
    vars["monit_quiet_recovery"] = os == Beryl::Apply::LINUX ? %(exec "/usr/bin/true") : "ignore"
    # Compte par lequel beryl se connecte : une recette qui restreint l'accès
    # SSH (`sshd-allow-users`) s'en sert pour ne jamais fermer sa propre porte.
    vars["connect_user"] = ssh_user
    # Image mfsBSD des installations → `{{ mfsbsd_repo }}`,
    # `{{ mfsbsd_version }}` : `kvm-freebsd-guest` et `bhyve-freebsd-guest`
    # installent leur invité avec la même image que les serveurs. L'image
    # n'est cherchée sur GitHub que si le disque de l'invité est à créer.
    host.mfsbsd_repo.try { |v| vars["mfsbsd_repo"] = v }
    host.mfsbsd_version.try { |v| vars["mfsbsd_version"] = v }
    context = Beryl::Apply::Context.new(
      protected_keys: connecting_pubkeys(host),
      vars: vars,
      dns: dns_hook(config_root, host),
      os: os,
    )
    recipe_args = recipe_arguments(requests, declared, recipes.map(&.name))
    unless adhoc_recipes.empty?
      full = resolver.resolve(declared.map(&.name).uniq)
      recipe_args = imposed_by_declared(full, recipe_args, recipes.map(&.name))
    end
    report = Beryl::Apply::Executor.new(shell, dry_run, context).run(recipes, recipe_args)

    log "apply terminé pour #{host.fqdn}#{dry_run ? " (dry-run)" : ""} — #{report.summary_line} — #{report.timing_line}"
    # Clé d'hôte hybride du serveur (FreeBSD 15.2) : phase intégrée, après les
    # recettes qui la font présenter par sshd.
    Beryl::CLI::HostKeySync.run(config_root, host, shell, dry_run, "beryl sync")
    # Fiche en mode Tang, serveur pas encore enrôlé : `tang-enroll` enchaîné
    # (recettes jouées sans échec seulement : tang-client, vRack, résolveur).
    if report.failed == 0 && os == Beryl::Apply::FREEBSD
      unless Beryl::CLI::TangEnroll.after_sync(config_root, host, shell, dry_run) == Beryl::CLI::TangEnroll::EXIT_OK
        Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::FAILED, "#{report.summary_line} ; tang-enroll en échec", touched: report.applied > 0)
        return EXIT_RECIPE
      end
    end
    # Tâche de flotte (`--parallel`, no-op sinon) : « mis à jour » si une étape a
    # agi (le canari est validé), « à jour » sinon.
    if report.failed > 0
      Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::FAILED, report.summary_line, touched: report.applied > 0)
    elsif report.applied > 0
      Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::UPGRADED, report.summary_line, touched: true)
    else
      Beryl::CLI::FleetJob.report(Beryl::CLI::FleetJob::UPTODATE, report.summary_line)
    end
    report.failed > 0 ? EXIT_RECIPE : EXIT_OK
  rescue ex : Beryl::Apply::Resolver::RecipeNotFound | Beryl::Apply::Resolver::Cycle | Beryl::Apply::Recipe::InvalidRecipe | Beryl::Apply::UnknownPrimitive | Beryl::Apply::DuplicatePath | Beryl::Apply::ConflictingRequiredArgs | Beryl::VrackZone::InvalidAlias
    STDERR.puts "beryl : #{host.fqdn} : #{ex.message}"
    EXIT_RECIPE
  rescue ex : Beryl::Apply::MissingVariable
    STDERR.puts "beryl : #{host.fqdn} : #{missing_variable_message(ex, host)}"
    EXIT_RECIPE
  rescue ex : SSH::CommandFailed
    STDERR.puts "beryl : #{host.fqdn} : #{ex.message}"
    EXIT_SSH_FAILED
  rescue ex
    STDERR.puts "beryl : #{host.fqdn} : erreur inattendue — #{ex.class}: #{ex.message}"
    EXIT_UNEXPECTED
  ensure
    opened.try(&.close)
  end

  @@fleet_root : Beryl::Config::Root? = nil
  @@fleet_hosts = {} of String => Array(Beryl::Config::ResolvedHost)

  # Toutes les fiches résolues de la config (une résolution par processus,
  # même en apply de flotte), comme `beryl info` : le DNS interne du vRack se
  # calcule sur le parc. Réutilise la config déjà chargée par `run`. Une fiche
  # qui ne se résout pas est ignorée (elle échouera dans son propre apply).
  def self.fleet_hosts(config_root : String) : Array(Beryl::Config::ResolvedHost)
    @@fleet_hosts[config_root] ||= begin
      root = @@fleet_root || Beryl::Config::Root.load(config_root)
      root.all_hosts_by_fqdn.keys.compact_map do |fqdn|
        root.resolve(fqdn)
      rescue
        nil
      end
    end
  end

  # `{{ root_ssh_login }}` (PermitRootLogin, recette sshd-auth-keys-only) : la
  # MÊME règle que le bootstrap — root COUPÉ (`no`), sauf `/home` chiffré
  # (profil standard) : `forced-commands-only`, root limité à la commande
  # imposée de déverrouillage ZFS (`Beryl::UnlockGate`), jamais de session.
  def self.root_ssh_login(host : Beryl::Config::ResolvedHost) : String
    root_ssh_login(host.boot_zpool)
  rescue
    "no" # pas de pool boot déclaré : rien de chiffré
  end

  # Clés de root d'un serveur à /home chiffré : l'union des clés (résolues,
  # rotation : l'active) de ses comptes — la même règle qu'au bootstrap.
  def self.root_unlock_keys(host : Beryl::Config::ResolvedHost) : Array(String)
    users = host.merged[YAML::Any.new("freebsd")]?.try(&.as_h?).try(&.[YAML::Any.new("users")]?).try(&.as_a?)
    return [] of String unless users
    Beryl::Config::Users.list(users).flat_map do |e|
      e.fields[YAML::Any.new("ssh_keys")]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
    end.map(&.strip).uniq
  end

  def self.root_ssh_login(boot_pool : Beryl::Config::Pool) : String
    boot_pool.system_datasets.any?(&.encrypted) ? Beryl::UnlockGate::PERMIT_ROOT_LOGIN : "no"
  end

  # Variables fournies par l'hôte → ce qu'il faut renseigner pour les avoir.
  VARIABLE_SOURCES = {
    "public_ip"          => "`inventory.ipv4` (ou `beryl info --refresh --apply`)",
    "public_ip6"         => "`inventory.ipv6`",
    "public_ip6_gateway" => "`inventory.ipv6_gateway` (`beryl info --refresh --apply` la lit dans l'API de l'hébergeur)",
    "vrack_ip"           => "`vrack-interface: { ip: … }` dans `apply_recipes`",
  }

  # « recette `netif-ipv6` : variable `public_ip6` non définie — renseignez
  # `inventory.ipv6` dans <host.yml> » ; variable de recette inconnue : le message
  # nomme la recette et les variables connues.
  def self.missing_variable_message(ex : Beryl::Apply::MissingVariable, host : Beryl::Config::ResolvedHost) : String
    if ex.parameter?
      msg = "recette `#{ex.recipe}` : paramètre `#{ex.variable}` sans valeur — " \
            "écrivez-le dans la fiche (`- #{ex.recipe}: { #{ex.variable}: … }`, " \
            "en général au niveau société ou domaine)"
      if s = ex.suggested
        msg += ", valeur proposée : `#{s.empty? ? %("") : s}`"
      end
      return msg
    end
    head = "recette `#{ex.recipe}` : variable `#{ex.variable}` non définie"
    if source = VARIABLE_SOURCES[ex.variable]?
      "#{head} — renseignez #{source} dans #{host.node.source_path}"
    else
      "#{head} — ni paramètre de la recette, ni variable de l'hôte " \
      "(connues : #{ex.known.join(", ")})"
    end
  end

  # Dossier `recipes/` du dépôt central. Lit le bloc `recipes:` du
  # merge (`local_path`, défaut `<config>/recipes`). Le dépôt central
  # est cloné/maintenu hors de beryl (Phase 1) ; les recettes vivent
  # dans son sous-dossier `recipes/`.
  # Recette synthétique du nom d'hôte : le nom complet, déduit du fichier de
  # la fiche (`<domaine>/[groupe/]<nom>.host.yml` → `<nom>.<domaine>`), dans
  # `hostname=` de /etc/rc.conf (rc.conf(5)) et dans le noyau, à chaud. Le
  # même nom que pose `beryl bootstrap` : sur un serveur installé depuis
  # beryl 0.6.200, rien ne change. Les services déjà lancés gardent l'ancien
  # nom jusqu'à leur prochain redémarrage.
  def self.build_hostname_recipe(host : Beryl::Config::ResolvedHost) : Beryl::Apply::Recipe
    fqdn = host.fqdn
    quoted = Process.quote(fqdn)
    steps = [
      Beryl::Apply::Step.new(name: "sysrc-set",
        params: {"key" => YAML::Any.new("hostname"), "value" => YAML::Any.new(fqdn)}),
      Beryl::Apply::Step.new(name: "command",
        params: {"run" => YAML::Any.new("hostname #{quoted}"), "unless" => YAML::Any.new("test \"$(hostname)\" = #{quoted}")}),
    ]
    Beryl::Apply::Recipe.new(
      name: "hostname",
      description: "Nom d'hôte complet (déduit du fichier de la fiche)",
      requires: [] of String,
      parameters: {} of String => YAML::Any,
      arguments: {} of String => YAML::Any,
      steps: steps,
      source_path: "<built-in>",
    )
  end

  # Recette synthétique de réconciliation des comptes, construite depuis
  # `freebsd.users` : un step `user-sync` par user déclaré. nil si aucun.
  private def self.build_users_recipe(host : Beryl::Config::ResolvedHost) : Beryl::Apply::Recipe?
    freebsd = host.merged[YAML::Any.new("freebsd")]?.try(&.as_h?)
    return unless freebsd
    users = freebsd[YAML::Any.new("users")]?.try(&.as_a?)
    return unless users

    steps = [] of Beryl::Apply::Step
    Beryl::Config::Users.list(users).each do |e|
      name_any = YAML::Any.new(e.name)
      # user-sync : tous les champs SAUF `shell` (géré à part : un /chemin par
      # user-shell ci-dessous, une recette par user_shell_recipe_requests).
      params = {} of String => YAML::Any
      e.fields.each { |k, v| params[k.as_s? || k.to_s] = v unless k.as_s? == "shell" }
      params["name"] = name_any
      steps << Beryl::Apply::Step.new(name: "user-sync", params: params)
      # authorized_keys = exactement les clés déclarées (clé du domaine +
      # celles du compte, l'active d'une paire de rotation) ; la clé de
      # connexion de beryl n'est jamais retirée (garde-fou). Aucune clé
      # déclarée → étape omise : jamais de compte vidé de ses clés.
      keys = e.fields[YAML::Any.new("ssh_keys")]?.try(&.as_a?) || [] of YAML::Any
      unless keys.empty?
        steps << Beryl::Apply::Step.new(name: "user-update-keys",
          params: {"user" => name_any, "keys" => YAML::Any.new(keys)})
      end
      # Clé d'identité du user (générée sur le serveur, idempotent).
      steps << Beryl::Apply::Step.new(name: "user-ssh-key", params: {"name" => name_any})
      # `shell: /chemin` → user-shell (idempotent, gère le CHANGEMENT de shell).
      if path = e.shell_path
        steps << Beryl::Apply::Step.new(name: "user-shell",
          params: {"user" => name_any, "shell" => YAML::Any.new(path)})
      end
    end
    # /home chiffré : clés de root (limitées au déverrouillage) = celles des
    # comptes, comme au bootstrap ; script de la commande imposée à jour.
    if root_ssh_login(host) == Beryl::UnlockGate::PERMIT_ROOT_LOGIN
      keys = root_unlock_keys(host).map { |k| YAML::Any.new(k) }
      steps << Beryl::Apply::Step.new(name: "root-unlock-keys", params: {"keys" => YAML::Any.new(keys)})
    end
    # Hôte Linux : pas de bootstrap beryl, donc règles `freebsd.sudoers`
    # (`%wheel …`) posées ici, sinon `admin` n'aurait pas sudo.
    if host.os == Beryl::Apply::LINUX && (step = linux_sudoers_step(freebsd))
      steps << step
    end
    return if steps.empty?

    Beryl::Apply::Recipe.new(
      name: "users",
      description: "Réconciliation des comptes (freebsd.users)",
      requires: [] of String,
      parameters: {} of String => YAML::Any,
      arguments: {} of String => YAML::Any,
      steps: steps,
      source_path: "<built-in>",
    )
  end

  LINUX_SUDOERS = "/etc/sudoers.d/beryl"

  # Étape `command` qui écrit `freebsd.sudoers` dans /etc/sudoers.d/beryl
  # (Linux), validé par `visudo -cf` AVANT d'être mis en place (un fichier
  # invalide couperait sudo à tous). nil si aucune règle. Public pour test.
  def self.linux_sudoers_step(freebsd : Hash(YAML::Any, YAML::Any)) : Beryl::Apply::Step?
    rules = freebsd[YAML::Any.new("sudoers")]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
    return if rules.empty?
    lines = ["# Géré par beryl (freebsd.sudoers de la fiche)."] + rules # i18n: format
    emit = "printf '%s\\n' #{lines.map { |l| Process.quote(l) }.join(" ")}"
    run = <<-SH
      set -e
      tmp=$(mktemp)
      #{emit} > "$tmp"
      visudo -cf "$tmp" >/dev/null
      install -m 0440 -o root -g root "$tmp" #{LINUX_SUDOERS}
      rm -f "$tmp"
      SH
    Beryl::Apply::Step.new(name: "command", params: {
      "run"    => YAML::Any.new(run),
      "unless" => YAML::Any.new("#{emit} | cmp -s - #{LINUX_SUDOERS}"),
    })
  end

  # Recettes dérivées du champ `shell` des users quand c'est un NOM DE RECETTE
  # (ex. `shell: oh-my-zsh`) : une requête `<recette>` avec `user: <nom>`. Un
  # `/chemin` n'en produit pas (géré par user-shell dans build_users_recipe).
  private def self.user_shell_recipe_requests(host : Beryl::Config::ResolvedHost) : Array(RecipeRequest)
    freebsd = host.merged[YAML::Any.new("freebsd")]?.try(&.as_h?)
    return [] of RecipeRequest unless freebsd
    users = freebsd[YAML::Any.new("users")]?.try(&.as_a?)
    return [] of RecipeRequest unless users
    Beryl::Config::Users.list(users).compact_map do |e|
      if recipe = e.shell_recipe
        RecipeRequest.new(recipe, {"user" => e.name})
      end
    end
  end

  # Chemin de recherche des recettes, par ORDRE DE PRIORITÉ :
  #   1. PRIVÉ société : `<config_root>/<société>/recipes/` (si présent) —
  #      recettes spécifiques à la société, peut SURCHARGER une générique du
  #      même nom. Vit dans le dépôt de config (déjà privé par société).
  #   2. GÉNÉRIQUE public : `<recipes.local_path>/recipes/` (défaut
  #      `<config_root>/recipes/recipes/`) — le set diffusable, sans société.
  # Public : réutilisé par `beryl info --versions/--updates` pour savoir quelles
  # recettes (donc quels paquets) s'appliquent à un host.
  def self.recipes_search_path(config_root : String, host : Beryl::Config::ResolvedHost) : Array(String)
    dirs = [] of String

    if acct = host.account_name
      private_dir = File.join(config_root, acct, "recipes")
      dirs << private_dir if Dir.exists?(private_dir)
    end

    block = host.merged[YAML::Any.new("recipes")]?.try(&.as_h?)
    local_path =
      if block && (lp = block[YAML::Any.new("local_path")]?.try(&.as_s?))
        File.expand_path(lp, home: true)
      else
        File.join(config_root, "recipes")
      end
    dirs << File.join(local_path, "recipes")

    dirs
  end

  # Une recette demandée + ses arguments éventuels (qui surchargent les
  # `parameters` de la recette pour CET hôte).
  record RecipeRequest, name : String, arguments : Hash(String, String)

  # Recettes tirées par le `shell:` des comptes (`shell: oh-my-zsh`), jointes
  # aux déclarées. Une entrée de la même recette SANS `user` dans
  # `apply_recipes` (`- oh-my-zsh: { theme: gentoo }`) donne ses arguments à
  # l'instance de chaque compte, et n'est pas jouée seule. Une entrée AVEC
  # `user` complète l'instance de ce compte (elle l'emporte sur l'entrée sans
  # `user`). Pur.
  def self.with_shell_requests(declared : Array(RecipeRequest), shell : Array(RecipeRequest)) : Array(RecipeRequest)
    return declared if shell.empty?
    consumed = Set(RecipeRequest).new
    merged = shell.map do |s|
      user = s.arguments["user"]?
      common = {} of String => String
      own = {} of String => String
      declared.each do |d|
        next unless d.name == s.name
        target = d.arguments["user"]?
        next unless target.nil? || target == user
        consumed << d
        (target.nil? ? common : own).merge!(d.arguments)
      end
      RecipeRequest.new(s.name, common.merge(own).merge(s.arguments))
    end
    declared.reject { |d| consumed.includes?(d) } + merged
  end

  # Recettes d'entrée du mode ponctuel (`beryl sync <portée> <recette>`) :
  #   * recette DÉCLARÉE dans `apply_recipes:` → ses jeux d'arguments du
  #     host.yml sont repris (sinon une recette paramétrée par le host,
  #     ex. `zfs-scrub: { scrub_schedule: … }`, repartirait de ses défauts) ;
  #   * tirée par une recette déclarée (`requires:`) → sans argument ;
  #   * non déclarée : appliquée telle quelle sur UN serveur nommé (action
  #     ponctuelle, ex. rotation de clé), mais `nil` (serveur sauté) quand
  #     `restrict` — portée domaine ou société : `beryl sync <société>
  #     nginx-lite` ne doit pas installer nginx là où rien ne le demande.
  def self.adhoc_requests(name : String, declared : Array(RecipeRequest), closure : Array(String), restrict : Bool) : Array(RecipeRequest)?
    own = declared.select { |req| req.name == name }
    return own unless own.empty?
    return [RecipeRequest.new(name, {} of String => String)] if closure.includes?(name) || !restrict
    nil
  end

  # Recettes d'ENTRÉE d'un host : la liste `apply_recipes:` cascadée du
  # merge (état désiré, versionné) + recettes-shell dérivées des users (ex.
  # `shell: oh-my-zsh` → recette oh-my-zsh avec user: <nom>), moins
  # `skip_recipes:` (recettes héritées à NE PAS jouer sur cet hôte, retirées
  # AVANT la résolution pour que leurs dépendances ne passent pas non plus).
  def self.declared_requests(host : Beryl::Config::ResolvedHost) : Array(RecipeRequest)
    declared = with_shell_requests(apply_recipes_list(host), user_shell_recipe_requests(host))
    skip = host.skip_recipes
    skip.empty? ? declared : declared.reject { |req| skip.includes?(req.name) }
  end

  # Recettes tirées par les déclarées (`requires:`) : utile seulement sur
  # une portée multiple, pour une recette ponctuelle non déclarée en direct.
  def self.adhoc_closure(resolver : Beryl::Apply::Resolver, declared : Array(RecipeRequest), adhoc : Array(String), restrict : Bool) : Array(String)
    return [] of String unless restrict && adhoc.any? { |r| declared.none? { |req| req.name == r } }
    resolver.resolve(declared.map(&.name).uniq).map(&.name)
  end

  # Recettes ponctuelles jouées sur AUCUN des `hosts` (`restrict` : serveur
  # pris dans un domaine ou une société, où seules les recettes déclarées
  # passent) ; une recette introuvable n'est jouée nulle part.
  def self.unused_adhoc(config_root : String, hosts : Array(Beryl::Config::ResolvedHost), adhoc : Array(String),
                        & : Beryl::Config::ResolvedHost -> Bool) : Array(String)
    used = Set(String).new
    hosts.each do |h|
      resolver = Beryl::Apply::Resolver.new(recipes_search_path(config_root, h))
      restrict = yield h
      declared = declared_requests(h)
      closure = begin
        adhoc_closure(resolver, declared, adhoc, restrict)
      rescue
        [] of String
      end
      requests, _ = adhoc_selection(adhoc, declared, closure, restrict)
      requests.each do |req|
        resolver.resolve([req.name])
        used << req.name
      rescue Beryl::Apply::Resolver::RecipeNotFound
      end
      break if used.size == adhoc.size
    end
    adhoc.reject { |r| used.includes?(r) }
  end

  # Nom réservé de la phase intégrée du nom d'hôte, jouable seule en ad-hoc.
  HOSTNAME_PHASE = "hostname"

  # Recettes ponctuelles demandées : {recettes, phase `hostname` demandée ?}.
  # `hostname` n'est pas une recette (aucun fichier) : la phase intégrée. Pur.
  def self.split_hostname_phase(adhoc : Array(String)) : Tuple(Array(String), Bool)
    {adhoc.reject(HOSTNAME_PHASE), adhoc.includes?(HOSTNAME_PHASE)}
  end

  # Plusieurs recettes ponctuelles : {requêtes à jouer, recettes sautées}
  # (cf. adhoc_requests pour chacune).
  def self.adhoc_selection(names : Array(String), declared : Array(RecipeRequest), closure : Array(String), restrict : Bool) : Tuple(Array(RecipeRequest), Array(String))
    requests = [] of RecipeRequest
    skipped = [] of String
    names.uniq.each do |name|
      if own = adhoc_requests(name, declared, closure, restrict)
        requests.concat(own)
      else
        skipped << name
      end
    end
    {requests, skipped}
  end

  # Jeux d'arguments par recette à jouer. Une dépendance tirée par la recette
  # ponctuelle (`requires:`) mais DÉCLARÉE dans `apply_recipes:` reprend ses
  # arguments du host.yml : `beryl sync <portée> periodic-quiet` tire monit,
  # qui sans eux repartait de ses défauts (relais de mail d'un client écrasé
  # par celui de la société, quimeo-twin, 29 oct. 2026).
  def self.recipe_arguments(requests : Array(RecipeRequest), declared : Array(RecipeRequest), resolved : Array(String)) : Hash(String, Array(Hash(String, String)))
    args = {} of String => Array(Hash(String, String))
    requests.each { |req| (args[req.name] ||= [] of Hash(String, String)) << req.arguments }
    resolved.each do |name|
      next if args.has_key?(name)
      own = declared.select { |req| req.name == name }
      args[name] = own.map(&.arguments) unless own.empty?
    end
    args
  end

  # Recettes nommées : les arguments qu'imposent aux dépendances (`requires:`
  # en forme map) les recettes DÉCLARÉES du serveur, même non nommées.
  # `beryl sync aloli static-site-https` tirait `nginx-lite` sans le
  # `package: nginx-lite-aloli` de `nginx-lite-aloli` : paquet maison
  # remplacé par l'officiel, sans HTTP/2 (loulou, 9 nov. 2026). Limité aux
  # recettes jouées.
  def self.imposed_by_declared(full : Array(Beryl::Apply::Recipe), recipe_args : Hash(String, Array(Hash(String, String))),
                               resolved : Array(String)) : Hash(String, Array(Hash(String, String)))
    Beryl::Apply::Executor.merge_required_args(full, recipe_args).select { |name, _| resolved.includes?(name) }
  end

  # Recettes d'entrée déclarées en config (`apply_recipes:`), cascadées
  # par le merge (société → domaine → host, append + dédup). Chaque entrée
  # est soit un NOM (string), soit une map à CLÉ UNIQUE `{<nom>: {clé:
  # valeur}}` pour passer des arguments — même forme que les steps d'une
  # recette. Ex. cibler un user particulier :
  #
  #   apply_recipes:
  #     - ssh-hardening
  #     - oh-my-zsh: { user: pne }
  private def self.apply_recipes_list(host : Beryl::Config::ResolvedHost) : Array(RecipeRequest)
    any = host.merged[YAML::Any.new("apply_recipes")]?
    return [] of RecipeRequest unless any
    (any.as_a? || [] of YAML::Any).flat_map do |e|
      if name = e.as_s?
        [RecipeRequest.new(name, {} of String => String)]
      elsif (h = e.as_h?) && !h.empty? && (rname = h.first[0].as_s?)
        # Args bruts : chaque clé → liste de valeurs (string → [v], liste
        # → [v1, v2…]). Le produit cartésien donne un jeu d'args par
        # combinaison → fan-out (ex. `user: [deploy, pne]` → 2 jeux).
        raw = {} of String => Array(String)
        argval = h.first[1]
        if argh = argval.as_h?
          argh.each do |k, v|
            kn = k.as_s? || k.to_s
            if vs = v.as_s?
              raw[kn] = [vs]
            elsif va = v.as_a?
              raw[kn] = va.compact_map(&.as_s?)
            end
          end
        elsif va = argval.as_a?
          # Forme positionnelle liste : `- pkg-add: [a, b, c]` → fan-out.
          raw[Beryl::Apply::Recipe::POSITIONAL_ARG] = va.compact_map(&.as_s?)
        elsif vs = argval.as_s?
          # Forme positionnelle scalaire : `- pkg-add: htop`.
          raw[Beryl::Apply::Recipe::POSITIONAL_ARG] = [vs]
        end
        expand_args(raw).map { |combo| RecipeRequest.new(rname, combo) }
      else
        [] of RecipeRequest
      end
    end
  end

  # Produit cartésien des arguments listes → un jeu d'arguments par
  # combinaison. `{}` → `[{}]` (une exécution, jeu vide) ; `{user: [a, b]}`
  # → `[{user: a}, {user: b}]` ; `{u: [a, b], t: [x, y]}` → 4 combinaisons.
  private def self.expand_args(raw : Hash(String, Array(String))) : Array(Hash(String, String))
    combos = [{} of String => String]
    raw.each do |key, values|
      combos = combos.flat_map { |c| values.map { |v| c.merge({key => v}) } }
    end
    combos
  end

  # Clé(s) publique(s) que beryl utilise pour se connecter, dérivée(s)
  # de `host.identity_file` via `ssh-keygen -y`. Alimente le garde-fou
  # de `user-update-keys` (refus de retirer la clé en cours d'usage).
  # Best-effort : si la clé est absente, chiffrée ou illisible, on
  # retourne une liste vide (pas de garde-fou plutôt qu'un plantage).
  private def self.connecting_pubkeys(host : Beryl::Config::ResolvedHost) : Array(String)
    idf = host.identity_file
    return [] of String unless idf && File.exists?(idf)
    buf = IO::Memory.new
    status = Process.run(
      "ssh-keygen",
      ["-y", "-f", idf],
      output: buf,
      error: Process::Redirect::Close,
      input: Process::Redirect::Close,
    )
    return [] of String unless status.success?
    buf.to_s.lines.map(&.strip).reject(&.empty?)
  rescue
    [] of String
  end

  private def self.log(message : String) : Nil
    STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl sync")} #{message}"
  end
end

module Beryl::CLI::Apply
  # Pose DNS de la primitive `dns-record` : zone de la société de l'hôte
  # (la plus longue qui contient le nom), son `dns_provider`, les
  # identifiants du coffre déjà appliqués pour l'hôte. Mêmes validations que
  # `beryl dns record` ; lit le rrset chez le fournisseur et n'écrit que la
  # différence (rien si le rrset est déjà juste).
  def self.dns_hook(config_root : String, host : Beryl::Config::ResolvedHost) : Beryl::Apply::DnsHook
    ->(fqdn : String, type : String, targets : Array(String), mode : Beryl::DnsZone::Mode, dry_run : Bool) do
      dns_sync(config_root, host, fqdn, type, targets, mode, dry_run)
    end
  end

  # Corps du crochet `dns_hook` : {changé ?, message}.
  def self.dns_sync(config_root : String, host : Beryl::Config::ResolvedHost, fqdn : String, type : String,
                    targets : Array(String), mode : Beryl::DnsZone::Mode, dry_run : Bool) : {Bool, String}
    root = Beryl::Config::Root.load(config_root)
    account = root.account?(host.account_name) ||
              raise Beryl::Apply::Primitive::PrimitiveError.new(I18n.t("apply.dns_record.unknown_account", account: host.account_name))
    zone = account.domains.values.select { |d| fqdn == d.name || fqdn.ends_with?(".#{d.name}") }.max_by?(&.name.size)
    raise Beryl::Apply::Primitive::PrimitiveError.new(I18n.t("apply.dns_record.no_zone", fqdn: fqdn, account: account.name)) if zone.nil?
    provider_name = zone.raw[YAML::Any.new("dns_provider")]?.try(&.as_s?)
    if provider_name.nil? || provider_name.empty?
      raise Beryl::Apply::Primitive::PrimitiveError.new(I18n.t("apply.dns_record.no_dns_provider", zone: zone.name))
    end
    sub = fqdn == zone.name ? "" : fqdn.rchop(".#{zone.name}")
    values = begin
      targets.map { |t| Beryl::DnsZone.normalize(type, t) }
    rescue ex : ArgumentError
      raise Beryl::Apply::Primitive::PrimitiveError.new(ex.message.to_s)
    end
    line = "#{type} #{fqdn} #{mode.delete? ? "∌" : "→"} #{values.join(", ")} (#{provider_name})" # i18n: format
    # Ensemble exact d'adresses déjà servi par le résolveur : rien à lire
    # chez le fournisseur (un sync sans changement ne coûte pas d'appel d'API).
    if mode.set? && dns_current?(fqdn, type, values)
      return {false, I18n.t("apply.dns_record.in_place", line: line)}
    end
    # Adaptateur neuf : son client lit les identifiants du compte de l'hôte.
    adapter = Beryl::Adapter.find(provider_name).try(&.class.new)
    unless adapter.is_a?(Beryl::Adapter::Dns)
      raise Beryl::Apply::Primitive::PrimitiveError.new(I18n.t("apply.dns_record.not_dns_provider", provider: provider_name))
    end
    dns = Beryl::Zone.new(zone.name, adapter)
    before = dns.records(sub, type).map(&.value)
    after = Beryl::DnsZone.apply_mode(mode, type, before, values)
    change = Beryl::DnsZone::Change.new(sub, type, before, after)
    if change.added.empty? && change.removed.empty?
      {false, I18n.t("apply.dns_record.in_place", line: line)}
    elsif dry_run
      {true, I18n.t("apply.dns_record.would_change", line: line, added: change.added.size, removed: change.removed.size)}
    else
      dns.replace_rrset!(sub, type, after)
      dns.refresh!
      {true, I18n.t("apply.dns_record.changed", line: line, added: change.added.size, removed: change.removed.size)}
    end
  end
end

module Beryl::CLI::Apply
  # Le nom répond-il déjà par EXACTEMENT ces adresses (A, AAAA) ? Lecture
  # par le résolveur du poste : un rrset juste n'est ni relu chez le
  # fournisseur ni compté comme un changement (sinon les `if_changed` de la
  # recette se déclencheraient à chaque apply). Autres types : faux (lecture
  # chez le fournisseur).
  def self.dns_current?(fqdn : String, type : String, values : Array(String)) : Bool
    family = case type
             when "A"    then Socket::Family::INET
             when "AAAA" then Socket::Family::INET6
             else             return false
             end
    expected = values.map { |v| Socket::IPAddress.new(v, 0).address }.to_set
    found = Socket::Addrinfo.resolve(fqdn, 0, family: family, type: Socket::Type::STREAM).map(&.ip_address.address).to_set
    found == expected
  rescue Socket::Error | ArgumentError
    false
  end
end
