require "option_parser"
require "./scope"
require "./option_errors"
require "../apply"
require "./info" # scoped_hosts + recipe_packages
require "./account_utils"
require "./ssh_probe"
require "../vuln_accept"
require "./fleet_job" # canari + parallèle + --status (portée multi-serveurs)
require "../i18n"

# Mises à jour de paquets façon Homebrew, sur une PORTÉE (société/domaine/host/
# tous) :
#   beryl update  [portée]              → `pkg update` : rafraîchit le catalogue
#   beryl upgrade [portée] [--apply]    → `pkg upgrade` des PAQUETS LOGICIELS :
#                                          DRY-RUN par défaut (`-n`) ; --apply exécute.
#                                          Le SYSTÈME de base (dépôt FreeBSD-base :
#                                          noyau, userland) n'est JAMAIS touché ici,
#                                          seulement signalé → `beryl os-upgrade`
#                                          (redémarrage, local_unbound, jails).
#
# Sécurité :
#   * `upgrade` est dry-run par DÉFAUT (ne change rien sans --apply).
#   * Un host `protected: true` (host.yml) REFUSE toute écriture (`update`,
#     `upgrade --apply`) — pour les serveurs sensibles (cible de pentest, gelés).
#     Le dry-run d'`upgrade` y reste autorisé (lecture seule). Aucun nom d'hôte
#     en dur (règle libre) : c'est le flag config qui protège.
#   * Un host `installed: false` (pas encore bootstrappé) est sauté.
#
# Connexion : premier user de `connect_users` qui répond (admin… puis root),
# exécution en root via SudoShell (comme `beryl sync`). FreeBSD uniquement.
module Beryl::CLI
  module PkgOps
    # Shell root sur le host via le premier user de connexion qui répond ; nil
    # (motif SSH court journalisé) si aucun ne passe.
    def self.connect(cmd : String, host : Beryl::Config::ResolvedHost) : Beryl::Apply::Shell?
      user, probe = Beryl::CLI::SshProbe.reachable(host, Beryl::CLI::SshProbe::FREEBSD_PROBE)
      unless user
        log(cmd, "#{host.short_name} : #{Beryl::CLI::SshProbe.describe(probe.stderr, probe.exit_code)} " \
                 "(users tentés : #{host.connect_users.join(", ")})")
        return
      end
      Beryl::Apply.root_shell(host.connection(user), user)
    rescue ex
      log(cmd, "#{host.short_name} : SSH KO — #{ex.message || "erreur de connexion"}")
      nil
    end

    # Exécute une commande pkg en root. Renvoie {ok, sortie}.
    def self.run_pkg(shell : Beryl::Apply::Shell, cmd : String) : {Bool, String}
      res = shell.exec(cmd, raise_on_error: false)
      {res.success?, (res.stdout + res.stderr)}
    rescue ex
      {false, ex.message || "erreur de connexion"}
    end

    # Hosts FreeBSD INSTALLÉS de la portée (les autres OS n'ont pas `pkg`) ;
    # ceux marqués `installed: false` sont signalés puis écartés.
    def self.freebsd_hosts(cmd : String, root : Beryl::Config::Root, scope : String?) : Array(Beryl::Config::ResolvedHost)?
      hosts, skipped = split_installed(cmd, root, scope) || return
      skipped.each do |h|
        log(cmd, "#{h.short_name} : pas encore installé (installed: false) → SKIP")
      end
      hosts
    end

    # Hosts FreeBSD de la portée : {installés, pas encore installés} ; nil
    # (après message) si un élément de la portée est inconnu ou ne désigne
    # aucun serveur FreeBSD (Scope.hosts).
    def self.split_installed(cmd : String, root : Beryl::Config::Root, scope : String?) : {Array(Beryl::Config::ResolvedHost), Array(Beryl::Config::ResolvedHost)}?
      hosts = Beryl::CLI::Scope.hosts(cmd, root, scope, "aucun serveur FreeBSD (pkg)") { |h| h.os == "freebsd" && !h.virtual }
      hosts.try(&.partition(&.installed?))
    end

    # Serveur déjà dans le préfixe (`[beryl upgrade loulou]`) : le « loulou : »
    # en tête du message, utile hors boucle (fibres parallèles), serait un doublon.
    def self.log(cmd : String, msg : String) : Nil
      Beryl.log_host.try { |h| msg = msg.lchop("#{h} : ") }
      STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] #{Beryl.log_tag("beryl #{cmd}")} #{msg}"
    end

    # Host chiffré ET VERROUILLÉ ? (au moins une unité avec keystatus=unavailable).
    # Une opération qui écrit dans un point de montage chiffré non monté
    # corromprait l'état → on refuse tant que ce n'est pas `beryl unlock`. csh-safe.
    def self.locked?(host : Beryl::Config::ResolvedHost, shell : Beryl::Apply::Shell) : Bool
      return false unless host.encrypted?
      host.encryption_units.any? do |u|
        ks = shell.exec("zfs get -H -o value keystatus #{Process.quote(u)}", raise_on_error: false).stdout.strip
        ks == "unavailable"
      end
    rescue
      false
    end
  end

  # `beryl update [portée]` — `pkg update` (rafraîchit le catalogue des dépôts).
  module Update
    EXIT_OK     = 0
    EXIT_USAGE  = 1
    EXIT_FAILED = 2

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      domain_hint : String? = nil
      positional = [] of String
      parser = OptionParser.new do |p|
        p.banner = "USAGE : beryl update [portée] [--apply]   (pkg update — rafraîchit le catalogue des dépôts)"
        # Accepté par habitude (`--apply` partout) : `pkg update` ne touche à
        # aucun paquet installé, il n'y a pas d'essai à blanc à lever.
        p.on("--apply", I18n.t("update.option.apply")) { }
        p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
        p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)
      raw, _ = Beryl::CLI::Scope.args("update", positional) || return EXIT_USAGE

      root = Beryl::Config::Root.load(config_root)
      scope = raw || account_hint || domain_hint
      hosts = PkgOps.freebsd_hosts("update", root, scope) || return EXIT_USAGE
      if hosts.empty?
        STDERR.puts "beryl : aucun host FreeBSD dans la portée."
        return EXIT_USAGE
      end

      failures = 0
      hosts.each do |h|
        Beryl.log_host = h.short_name
        if h.protected?
          PkgOps.log("update", "#{h.short_name} : protégé (protected: true) → SKIP (aucune écriture)")
          next
        end
        unless shell = PkgOps.connect("update", h)
          failures += 1
          next
        end
        ok, output = begin
          PkgOps.run_pkg(shell, "pkg update")
        ensure
          shell.close
        end
        if ok
          PkgOps.log("update", "#{h.short_name} : catalogue à jour")
        else
          PkgOps.log("update", "#{h.short_name} : ÉCHEC — #{output.lines.last?.try(&.strip)}")
          failures += 1
        end
      end
      Beryl.log_host = nil
      failures > 0 ? EXIT_FAILED : EXIT_OK
    rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost
      STDERR.puts "beryl : #{ex.message}"
      EXIT_USAGE
    end
  end

  # `beryl upgrade [portée] [--apply] [--recipes]` — `pkg upgrade`. DRY-RUN par
  # défaut (plan via `pkg upgrade -n`) ; `--apply` exécute réellement.
  module Upgrade
    EXIT_OK     = 0
    EXIT_USAGE  = 1
    EXIT_FAILED = 2

    alias FJ = Beryl::CLI::FleetJob

    # Dépôt du SYSTÈME de base (pkgbase) : réservé à `beryl os-upgrade`.
    BASE_REPO = "FreeBSD-base"

    # {paquets à passer à `software_cmd` (nil = tous), paquets nommés REFUSÉS
    # car hors des recettes avec --recipes (`recipe` non nil)}. Pur.
    def self.select_packages(named : Array(String), recipe : Array(String)?) : {Array(String)?, Array(String)}
      return {recipe, [] of String} if named.empty?
      {named, recipe ? named - recipe : [] of String}
    end

    # Message d'un serveur où des paquets nommés sont hors des recettes. Pur.
    def self.outside_recipes(rejected : Array(String)) : String
      "paquet(s) hors des recettes (--recipes) : #{rejected.join(", ")} — rien n'est mis à jour"
    end

    # `pkg upgrade` des seuls paquets LOGICIELS : les paquets installés HORS du
    # dépôt de base et disponibles dans un dépôt (`pkg upgrade` sans nom
    # toucherait aussi le noyau), restreints à `pkgs` si donné (mode
    # --recipes). Les règles de pkg s'appliquent tel quel à cette liste
    # (versions, options changées, nouvelles dépendances). Lecture seule en
    # dry-run : aucun verrou posé. Aucun paquet logiciel → rien, jamais `pkg
    # upgrade` nu.
    #
    # Un `pkg upgrade -r <dépôt>` PAR DÉPÔT D'ORIGINE (`%R`) : un paquet offert
    # par deux dépôts (gmp, mpfr, libffi… republiés par poudriere dans le
    # dépôt maison, copies de FreeBSD-ports) échappe sinon à la règle « ne pas
    # installer ce qui n'est pas installé » du solveur (posée seulement quand
    # il n'existe qu'UNE variante, libpkg/pkg_solve.c) : pkg l'installait sans
    # que rien ne le réclame, et pkg-autoremove le retirait aussitôt
    # (loulou, quantas, 27 oct. 2026). Un paquet absent de son dépôt d'origine
    # mais présent ailleurs : `pkg upgrade` sans `-r` (« - »), comme avant.
    #
    # `trace` (dry-run seulement) : même plan, avec la trace du solveur
    # (`SOLVER_DEBUG`) sur la sortie d'erreur.
    #
    # `require_all` (paquets nommés sur la ligne de commande) : un nom
    # introuvable (non installé, absent des dépôts, ou du système de base)
    # arrête tout AVANT `pkg upgrade` (code 3), au lieu d'être ignoré.
    def self.software_cmd(apply : Bool, pkgs : Array(String)? = nil, trace : Bool = false,
                          require_all : Bool = false) : String
      flag = apply ? "-y" : "-n"
      upgrade = trace && !apply ? "pkg #{SOLVER_DEBUG} upgrade" : "pkg upgrade"
      want = Process.quote((pkgs || [] of String).join(" "))
      missing = require_all ? <<-SH : ""
        absent=
        for p in $(printf '%s' #{want}); do
          echo "$plan" | awk -v p="$p" '$2 == p { f = 1 } END { exit !f }' || absent="$absent $p"
        done
        if [ -n "$absent" ]; then
          echo "paquet(s) introuvable(s) :$absent (non installé, absent des dépôts ou du système de base) — rien n'est mis à jour"
          exit 3
        fi
        SH
      <<-SH
        pkg update -q || exit $?
        plan=$({ pkg rquery -a '%n %R'; echo --; pkg query '%n %R'; } | awk -v want=#{want} '
          BEGIN { n = split(want, w, " "); for (i = 1; i <= n; i++) keep[w[i]] = 1 }
          !sep && $0 == "--" { sep = 1; next }
          !sep { remote[$1 " " $2] = 1; any[$1] = 1; next }
          $2 != "#{BASE_REPO}" && ($1 in any) && (n == 0 || ($1 in keep)) {
            print ((($1 " " $2) in remote) ? $2 : "-"), $1 }' | sort)
        #{missing}
        [ -n "$plan" ] || { echo "aucun paquet logiciel à examiner"; exit 0; }
        rc=0
        for repo in $(echo "$plan" | cut -d' ' -f1 | uniq); do
          set -- $(echo "$plan" | awk -v r="$repo" '$1 == r { print $2 }')
          if [ "$repo" = - ]; then
            #{upgrade} #{flag} "$@" || rc=$?
          else
            #{upgrade} -r "$repo" #{flag} "$@" || rc=$?
          fi
        done
        exit $rc
        SH
    end

    # Niveau 4 de la trace de pkg : règles « X wants Y » et fournisseurs
    # trouvés pour chaque bibliothèque requise (libpkg/pkg_solve.c,
    # pkg_jobs_universe.c). Assez pour savoir QUI tire un nouveau paquet.
    SOLVER_DEBUG = "-dddd"
    TRACE_MAX    = 40

    # NOUVEAUX paquets annoncés par `pkg upgrade` (section « New packages to
    # be INSTALLED: », `\tnom: version [dépôt]`). Pur.
    def self.new_packages(output : String) : Array(String)
      names = [] of String
      section = false
      output.each_line do |line|
        if line.starts_with?("New packages to be INSTALLED:")
          section = true
        elsif !line.starts_with?('\t') && !line.starts_with?("  ")
          section = false
        elsif section && (item = line.strip.split(':', 2).first?) && !item.empty?
          names << item
        end
      end
      names.uniq
    end

    # Lignes de la trace du solveur (`DBG(n)[pid]> …`) qui nomment l'un des
    # `names`, préfixe retiré, sans doublon : celles du solveur d'abord (les
    # règles « X wants Y »), puis les autres, sans les requêtes SQL internes
    # de pkg (`(db) running: …`, quantas, 27 oct. 2026) ; au plus `TRACE_MAX`
    # (+ décompte du reste). Un nouveau paquet sans dépendant déclaré (mpfr sur loulou, 27
    # oct. 2026, retiré une minute plus tard par pkg-autoremove) y montre la
    # règle qui l'a tiré. Pur.
    def self.solver_trace(output : String, names : Array(String)) : Array(String)
      return [] of String if names.empty?
      re = Regex.new("(?<![\\w.+-])(?:#{names.map { |n| Regex.escape(n) }.join("|")})(?![\\w+])")
      lines = output.each_line.compact_map do |line|
        next unless line.starts_with?("DBG")
        msg = line.sub(/^DBG\(\d+\)\[\d+\]>\s*/, "").strip
        msg if msg.matches?(re) && !msg.starts_with?("(db)")
      end.to_a.uniq
      solver, other = lines.partition(&.starts_with?("(solver)"))
      lines = solver + other
      return lines if lines.size <= TRACE_MAX
      lines.first(TRACE_MAX) << "… #{lines.size - TRACE_MAX} ligne(s) de plus"
    end

    # Trace du solveur pour les nouveaux paquets de `output` (plan d'un
    # dry-run), relancée en lecture seule ; vide s'il n'y en a pas.
    def self.new_packages_trace(shell : Beryl::Apply::Shell, output : String, pkgs : Array(String)?) : Array(String)
      names = new_packages(output)
      return [] of String if names.empty?
      solver_trace(PkgOps.run_pkg(shell, software_cmd(false, pkgs, trace: true))[1], names)
    end

    # Nombre de paquets du système de base en attente (lecture seule), nil si
    # le serveur n'est pas en pkgbase ou si la sonde échoue.
    def self.base_pending(shell : Beryl::Apply::Shell) : Int32?
      base_plan(shell).try { |plan| pending_count(plan) }
    end

    # Plan de `pkg upgrade -n` sur le dépôt de base (lecture seule), nil si le
    # serveur n'est pas en pkgbase ou si la sonde échoue.
    def self.base_plan(shell : Beryl::Apply::Shell) : String?
      return unless shell.exec("pkg query %n FreeBSD-runtime", raise_on_error: false).stdout.strip == "FreeBSD-runtime"
      # Catalogue du dépôt de base rafraîchi d'abord : sinon le décompte vient d'un
      # catalogue périmé (cas du résumé de flotte d'`os-upgrade`).
      shell.exec("IGNORE_OSVERSION=yes pkg update -q -r #{BASE_REPO} >/dev/null 2>&1; IGNORE_OSVERSION=yes pkg upgrade -n -r #{BASE_REPO}", raise_on_error: false).stdout
    rescue
      nil
    end

    # Paquets MODIFIÉS annoncés par `pkg upgrade` (-n ou -y) : sections
    # « Installed packages to be UPGRADED: » (`\tnom: a -> b [dépôt]`) et
    # « … REINSTALLED: » (`\tnom-version [dépôt] (options changed)`). Les
    # nouveaux paquets (INSTALLED) ne font tourner aucun service existant :
    # ignorés. Pur.
    def self.changed_packages(output : String) : Array(String)
      names = [] of String
      section : Symbol? = nil
      output.each_line do |line|
        if line.starts_with?("Installed packages to be UPGRADED:")
          section = :upgraded
        elsif line.starts_with?("Installed packages to be REINSTALLED:")
          section = :reinstalled
        elsif !line.starts_with?('\t') && !line.starts_with?("  ")
          section = nil
        elsif section && (item = line.strip.split.first?)
          names << (section == :upgraded ? item.rchop(':') : (item.rindex('-').try { |i| item[0...i] } || item))
        end
      end
      names.uniq
    end

    # Services ACTIVÉS touchés par une mise à jour : scripts rc.d des paquets
    # modifiés ET de tous ceux qui en dépendent, de proche en proche (une
    # bibliothèque comme expat ou openssl met à jour le code de nginx, git…).
    # Un service qui tourne garde l'ancien code en mémoire tant qu'il n'est pas
    # relancé. Seuls les DÉMONS qui tournent sont relancés : un service activé
    # dont `service <s> status` n'a pas répondu « running » avec succès
    # (« is running as pid », « server is running » de pg_ctl…) — script
    # sans démon comme clevis_zfs, qui redéverrouillait ses jeux de données en
    # interrogeant Tang à chaque relance, upgrade du 3 déc. 2026 ; ou démon
    # arrêté — sort préfixé de « ! » : signalé, jamais relancé. Lecture seule.
    def self.services_cmd(pkgs : Array(String)) : String
      <<-SH
        seen=" "
        set -- #{pkgs.join(" ")}
        while [ $# -gt 0 ]; do
          p=$1; shift
          case "$seen" in *" $p "*) continue ;; esac
          seen="$seen$p "
          set -- "$@" $(pkg query %rn "$p" 2>/dev/null)
        done
        for p in $seen; do pkg query %Fp "$p" 2>/dev/null; done |
          sed -n 's|^/usr/local/etc/rc.d/||p' | sort -u |
          while read -r s; do
            service "$s" enabled >/dev/null 2>&1 || continue
            st=$(service "$s" status </dev/null 2>&1) || { echo "! $s"; continue; }
            case "$st" in
              *[Nn][Oo][Tt]" running"*) echo "! $s" ;;
              *[Rr]unning*) echo "$s" ;;
              *) echo "! $s" ;;
            esac
          done
        SH
    end

    # Sortie de `services_cmd` → {démons à relancer, services sans démon en
    # cours (« ! s »)}. Pur.
    def self.split_services(output : String) : {Array(String), Array(String)}
      lines = output.lines.map(&.strip).reject(&.empty?)
      idle = lines.select(&.starts_with?("! ")).map { |l| l[2..].strip }
      {lines.reject(&.starts_with?("! ")), idle}
    end

    def self.affected_services(shell : Beryl::Apply::Shell, pkgs : Array(String)) : {Array(String), Array(String)}
      return {[] of String, [] of String} if pkgs.empty?
      split_services(shell.exec(services_cmd(pkgs), raise_on_error: false).stdout)
    end

    # « Number of packages to be upgraded: 7 » (+ installed/reinstalled) → 7.
    # 0 si pkg annonce que tout est à jour. Fonction pure.
    def self.pending_count(output : String) : Int32
      output.scan(/^Number of packages to be (?:upgraded|installed|reinstalled): (\d+)/m).sum(&.[1].to_i)
    end

    # `pkg audit` : paquets installés touchés par une vulnérabilité connue.
    # `-F` rafraîchit d'abord la base des vulnérabilités (vuln.xml, comme le
    # periodic quotidien) ; sur un host protégé, base existante seulement
    # (aucune écriture). N'installe ni ne modifie aucun paquet.
    def self.audit_cmd(fetch : Bool) : String
      fetch ? "pkg audit -F -q" : "pkg audit -q"
    end

    # Sortie de `pkg audit -q` → paquets vulnérables (« nom-version », un par
    # ligne). Les lignes de diagnostic (avec espaces) sont ignorées. Pur.
    def self.vulnerable_packages(output : String) : Array(String)
      output.lines.map(&.strip).select { |l| l.matches?(/\A[^\s:]+-[^\s:]+\z/) }.uniq
    end

    # Paquets vulnérables du host, ou nil si l'audit n'a pas pu se faire
    # (base des vulnérabilités absente, pkg en erreur). Lecture seule.
    def self.audit(shell : Beryl::Apply::Shell, fetch : Bool) : Array(String)?
      res = shell.exec(audit_cmd(fetch), raise_on_error: false)
      vulns = vulnerable_packages(res.stdout)
      return vulns if res.success? || !vulns.empty?
      nil
    rescue
      nil
    end

    # Alerte paquets vulnérables, bien visible : un host par ligne avec ses
    # paquets. nil si aucun. Pur.
    def self.audit_alert(vulns : Hash(String, Array(String))) : String?
      found = vulns.reject { |_, v| v.empty? }
      return if found.empty?
      lines = ["", "  ⚠⚠⚠ ALERTE SÉCURITÉ — paquets VULNÉRABLES (pkg audit) ⚠⚠⚠"]
      found.each { |fqdn, v| lines << "  #{fqdn} : #{v.join(", ")}" }
      lines << "  → détail des failles : `pkg audit` sur le serveur ; correctif : `beryl upgrade <host> --apply`."
      lines.join("\n")
    end

    NOTE_SKIPPED = "pas encore installé"
    NOTE_OK      = "à jour"
    VULN_MARK    = "(vulnerable!)"

    # État d'un host pour la sortie de flotte (dry-run) : `note` (une ligne)
    # quand il n'y a rien à lister, sinon `lines` = mises à jour en attente.
    record HostState, fqdn : String, ok : Bool, note : String,
      lines : Array(String) = [] of String, vulns : Array(String)? = [] of String,
      trace : Array(String) = [] of String, accepted : Array(String) = [] of String

    # Failles acceptées (`vuln_accepted:` du host, `Beryl::VulnAccept`) :
    # sorties de `vulns` sauf acceptation invalide ou échue ; une note par
    # acceptation, toujours affichée. nil (audit impossible) inchangé.
    def self.accept_vulns(h, vulns : Array(String)?) : {Array(String)?, Array(String)}
      return {vulns, [] of String} unless vulns
      res = Beryl::VulnAccept.split(vulns, Beryl::VulnAccept.entries(h.vuln_accepted), Time.local.to_s("%F"))
      {res.alert, res.notes}
    end

    # Bloc des acceptations sous l'alerte (ou seul). nil si aucune. Pur.
    def self.accepted_block(fqdn : String, notes : Array(String)) : String?
      return if notes.empty?
      (["", "  ℹ Failles acceptées (`vuln_accepted`) — #{fqdn} :"] + notes.map { |n| "    #{n}" }).join("\n")
    end

    # Lignes de mise à jour de `pkg upgrade -n`, au format de pkg
    # (« nom: a -> b [dépôt] »), toutes sections « … to be X: ». Pur.
    def self.pending_lines(output : String) : Array(String)
      lines = [] of String
      section = false
      output.each_line do |line|
        if line.matches?(/^(Installed|New) packages to be [A-Z]+:/)
          section = true
        elsif !line.starts_with?('\t') && !line.starts_with?("  ")
          section = false
        elsif section && !line.strip.empty?
          lines << line.strip
        end
      end
      lines
    end

    # Nom d'un paquet « nom-version » (sortie de `pkg audit -q`). Pur.
    def self.package_name(pkg_version : String) : String
      pkg_version.rindex('-').try { |i| pkg_version[0...i] } || pkg_version
    end

    # Bloc d'un host : FQDN seul, puis ses mises à jour indentées d'une
    # tabulation, « (vulnerable!) » en fin de ligne d'un paquet vulnérable
    # (`pkg audit`). Un vulnérable SANS mise à jour disponible a sa propre
    # ligne. Rien à lister : « fqdn : note » sur une ligne. Pur.
    def self.fleet_block(st : HostState) : String
      vulns = st.vulns || [] of String
      vuln_names = vulns.map { |v| package_name(v) }
      listed = Set(String).new
      body = st.lines.map do |l|
        name = l.split(':', 2).first
        listed << name
        vuln_names.includes?(name) ? "#{l} #{VULN_MARK}" : l
      end
      vulns.each do |v|
        body << "#{v} #{VULN_MARK} — pas de mise à jour disponible" unless listed.includes?(package_name(v))
      end
      body << "pkg audit impossible" if st.ok && st.vulns.nil?
      st.accepted.each { |n| body << "ℹ #{n}" }
      unless st.trace.empty?
        body << "trace du solveur (nouveaux paquets) :"
        body.concat(st.trace.map { |l| "\t#{l}" })
      end
      return "#{st.fqdn} : #{st.note}" if body.empty?
      ([st.fqdn] + body.map { |l| "\t#{l}" }).join("\n")
    end

    # Sortie de flotte : un bloc par host, séparés par une ligne vide. Pur.
    def self.fleet_output(states : Array(HostState)) : String
      states.map { |st| fleet_block(st) }.join("\n\n")
    end

    # Ligne d'action, SEULEMENT s'il y a quelque chose à faire (mises à jour,
    # paquets vulnérables, injoignables) : décompte non nul + commandes. Pur.
    def self.fleet_hint(states : Array(HostState)) : String?
      counts = {
        "avec mises à jour"        => states.count { |s| !s.lines.empty? },
        "avec paquets vulnérables" => states.count { |s| s.vulns.try(&.empty?) == false },
        "injoignable(s)"           => states.count { |s| !s.ok },
      }.reject { |_, n| n == 0 }
      return if counts.empty?
      "→ #{counts.map { |k, n| "#{n} #{k}" }.join(" · ")} : détail `beryl upgrade <host>`, " \
      "appliquer `beryl upgrade <portée> --apply`."
    end

    def self.run(config_root : String, args : Array(String)) : Int32
      account_hint : String? = nil
      domain_hint : String? = nil
      apply = false
      recipes_only = false
      restart = true
      parallel : Int32? = nil
      sequential = false
      canary : String? = nil
      detach = false
      except_raw : String? = nil
      status = false
      job_dir : String? = nil
      positional = [] of String
      parser = OptionParser.new do |p|
        p.banner = "USAGE : beryl upgrade [portée [paquet,…]] [--apply] [--recipes] [--no-restart] [--parallel N] [--canary HOST] [--except PORTÉE] [--detach]\n" \
                   "        beryl upgrade --status [TÂCHE]\n" \
                   "        Paquets LOGICIELS (le système de base : `beryl os-upgrade`) — DRY-RUN par défaut ; --apply pour exécuter.\n" \
                   "        Paquets nommés après la portée : eux seuls (et ce que pkg doit mettre à jour avec eux),\n" \
                   "        ex. `beryl upgrade a,b git-lite,curl` ; tous les paquets sinon.\n" \
                   "        Les services ACTIVÉS touchés (paquet ou bibliothèque modifiés) sont relancés.\n" \
                   "        Plusieurs serveurs en --apply : CANARI puis PARALLÈLE limité ; état suivi par `--status`."
        p.on("--apply", I18n.t("upgrade.option.apply")) { apply = true }
        p.on("--recipes", I18n.t("upgrade.option.recipes")) { recipes_only = true }
        p.on("--no-restart", I18n.t("upgrade.option.no-restart")) { restart = false }
        p.on("--parallel=N", I18n.t("upgrade.option.parallel")) do |v|
          n = Beryl::CLI::FleetJob.parse_parallel(v)
          n == 0 ? (sequential = true) : (parallel = n)
        end
        p.on("--no-parallel", I18n.t("upgrade.option.no-parallel")) { sequential = true }
        p.on("--canary=HOST", I18n.t("common.option.canary")) { |v| canary = v }
        p.on("--detach", I18n.t("upgrade.option.detach")) { detach = true }
        p.on("--except=PORTÉE", I18n.t("upgrade.option.except")) { |v| except_raw = v }
        p.on("--status", I18n.t("upgrade.option.status")) { status = true }
        p.on("--job=DIR", I18n.t("common.option.job")) { |v| job_dir = v }
        p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
        p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)
      return Beryl::CLI::FleetJob.status("upgrade", positional.first?) if status
      raw, named = Beryl::CLI::Scope.args("upgrade", positional, "paquets") || return EXIT_USAGE
      if jd = job_dir
        return Beryl::CLI::FleetJob.run(jd, Beryl::CLI::FleetJob.self_cmd(config_root))
      end
      if (n = parallel) && n < 1
        STDERR.puts "beryl : --parallel attend un entier ≥ 1."
        return EXIT_USAGE
      end

      root = Beryl::Config::Root.load(config_root)
      scope = raw || account_hint || domain_hint
      named = named.uniq
      hosts, skipped = PkgOps.split_installed("upgrade", root, scope) || return EXIT_USAGE
      # `--except` : serveurs retirés de la portée (installés ou non) ; refus
      # si un élément ne touche rien. Le libellé de la tâche les nomme.
      if ex = except_raw
        kept = Beryl::CLI::Scope.except("upgrade", root, hosts + skipped, ex, scope || "tous") || return EXIT_USAGE
        kept_fqdns = kept.map(&.fqdn).to_set
        hosts = hosts.select { |h| kept_fqdns.includes?(h.fqdn) }
        skipped = skipped.select { |h| kept_fqdns.includes?(h.fqdn) }
        scope = I18n.t("scope.except.label", scope: scope || "tous", except: ex)
      end
      # Plusieurs serveurs en DRY-RUN : par serveur, les seules mises à jour
      # en attente (vulnérables marquées) ; le plan complet de pkg reste sur un
      # serveur nommé.
      if hosts.size > 1 && !apply
        width = sequential ? 1 : Beryl::CLI::FleetJob.parallel_for(hosts, parallel)
        return fleet_summary(config_root, hosts, skipped, recipes_only, named, width)
      end
      skipped.each do |h|
        PkgOps.log("upgrade", "#{h.short_name} : pas encore installé (installed: false) → SKIP")
      end
      if hosts.empty?
        STDERR.puts "beryl : aucun host FreeBSD dans la portée."
        return EXIT_USAGE
      end

      # Plusieurs serveurs en --apply : tâche (canari puis parallèle limité).
      if apply && hosts.size > 1
        width = sequential ? 1 : Beryl::CLI::FleetJob.parallel_for(hosts, parallel)
        # Paquets nommés : vérifiés sur TOUS les serveurs avant de lancer
        # quoi que ce soit (lecture seule) — un paquet introuvable ou hors des
        # recettes sur un seul serveur refuse toute la tâche.
        unless named.empty?
          PkgOps.log("upgrade", "vérification des paquets #{named.join(",")} sur #{hosts.size} serveurs avant de lancer…")
          refused = probe_all(config_root, hosts, recipes_only, named, width).select { |st| refused_note?(st.note) }
          unless refused.empty?
            refused.each { |st| STDERR.puts "  #{st.fqdn} : #{st.note}" }
            STDERR.puts "beryl upgrade : #{refused.size} serveur(s) refusé(s) — rien n'est lancé."
            return EXIT_USAGE
          end
        end
        fqdns = hosts.map(&.fqdn)
        if c = canary
          first = hosts.find { |h| h.fqdn == c || h.short_name == c }
          unless first
            STDERR.puts "beryl : canari « #{c} » absent de la portée #{scope.inspect}."
            return EXIT_USAGE
          end
          fqdns = [first.fqdn] + (fqdns - [first.fqdn])
        end
        # Paquets en tête : l'enfant reçoit `upgrade <fqdn> <paquet,…> --apply`.
        child_args = (named.empty? ? [] of String : [named.join(",")]) + ["--apply"]
        child_args << "--recipes" if recipes_only
        child_args << "--no-restart" unless restart
        PkgOps.log("upgrade", "portée #{scope} : #{fqdns.size} serveurs → canari #{fqdns.first}, puis #{width} en parallèle")
        groups = hosts.compact_map { |h| h.reboot_group.try { |g| {h.fqdn, g} } }.to_h
        dir = Beryl::CLI::FleetJob.create("upgrade", scope || "tous", fqdns, child_args, width, groups,
          account: hosts.first.account_name, config_root: config_root)
        if detach
          pid = Beryl::CLI::FleetJob.detach(dir, Beryl::CLI::FleetJob.self_cmd(config_root))
          PkgOps.log("upgrade", "tâche #{File.basename(dir)} lancée en arrière-plan (pid #{pid}) — suivi : `beryl upgrade --status`")
          return EXIT_OK
        end
        return Beryl::CLI::FleetJob.run(dir, Beryl::CLI::FleetJob.self_cmd(config_root))
      end

      PkgOps.log("upgrade", apply ? "MODE --apply (modifie les serveurs)" : "DRY-RUN (aucune modification ; --apply pour exécuter)")
      failures = 0
      unreachable = 0
      base_hosts = [] of String
      hosts.each do |h|
        r = Beryl.with_log_host(h.short_name) { upgrade_one(config_root, h, apply, recipes_only, named, restart) }
        failures += 1 if r == :failed
        unreachable += 1 if r == :unreachable
        base_hosts << h.short_name if r == :base_pending
      end

      unless base_hosts.empty?
        STDERR.puts "beryl : mises à jour du SYSTÈME en attente sur #{base_hosts.join(", ")} → `beryl os-upgrade <serveur>` (gère le redémarrage)."
      end
      STDERR.puts "beryl : #{unreachable} serveur(s) injoignable(s) en SSH." if unreachable > 0
      STDERR.puts "beryl : #{failures} serveur(s) en échec." if apply && failures > 0
      return EXIT_FAILED if unreachable > 0 || (apply && failures > 0)
      EXIT_OK
    rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost
      STDERR.puts "beryl : #{ex.message}"
      EXIT_USAGE
    end

    # UN serveur. Renvoie :ok, :failed, :unreachable ou :base_pending (paquets
    # faits, mais système de base en attente). Rapporte son état à la tâche de
    # flotte quand il tourne en processus enfant (no-op sinon).
    private def self.upgrade_one(config_root, h, apply : Bool, recipes_only : Bool, named : Array(String), restart : Bool) : Symbol
      FJ.report(FJ::RUNNING, "connexion")
      # Garde-fou : un host protégé refuse toute ÉCRITURE. Le dry-run (-n,
      # lecture seule) reste permis pour voir le plan.
      if apply && h.protected?
        PkgOps.log("upgrade", "#{h.short_name} : protégé (protected: true) → --apply REFUSÉ (dry-run uniquement)")
        FJ.report(FJ::CANCELLED, "protégé (protected: true)")
        return :ok
      end
      unless shell = PkgOps.connect("upgrade", h)
        FJ.report(FJ::FAILED, "SSH injoignable")
        return :unreachable
      end
      # Chiffré + verrouillé : pkg écrirait dans /usr/local/etc (dataset non
      # monté) → on refuse l'écriture tant que ce n'est pas déverrouillé.
      if apply && PkgOps.locked?(h, shell)
        PkgOps.log("upgrade", "#{h.short_name} : chiffré et VERROUILLÉ → `beryl unlock #{h.short_name}` d'abord (SKIP).")
        FJ.report(FJ::FAILED, "chiffré et verrouillé : `beryl unlock #{h.short_name}` d'abord")
        return :failed
      end

      pkgs, rejected = select_packages(named, recipes_only ? Beryl::CLI::Info.recipe_packages(config_root, [h]) : nil)
      unless rejected.empty?
        PkgOps.log("upgrade", "#{h.short_name} : #{outside_recipes(rejected)}")
        FJ.report(FJ::FAILED, outside_recipes(rejected))
        return :failed
      end
      if pkgs && pkgs.empty?
        why = named.empty? ? "aucune recette avec pkg-install" : "aucun des paquets nommés n'est géré par les recettes (--recipes)"
        PkgOps.log("upgrade", "#{h.short_name} : #{why} → rien à faire")
        FJ.report(FJ::UPTODATE, why)
        return :ok
      end

      # Catalogue rafraîchi AVANT de compter le serveur comme modifié : un
      # dépôt injoignable ou un disque plein n'a rien installé, le canari
      # passe au serveur suivant au lieu d'annuler toute la tâche.
      if apply
        FJ.report(FJ::RUNNING, "catalogue")
        fetched, fetch_out = PkgOps.run_pkg(shell, "pkg update -q")
        unless fetched
          puts "───── #{h.short_name} ─────"
          puts fetch_out.strip
          puts
          FJ.report(FJ::FAILED, "pkg update : #{fetch_out.strip.lines.last?}")
          return :failed
        end
      end

      PkgOps.log("upgrade", "#{h.short_name} : paquets logiciels (hors #{BASE_REPO}) → pkg upgrade #{apply ? "-y" : "-n"}")
      FJ.report(FJ::RUNNING, apply ? "mise à jour des paquets" : "plan", touched: apply)
      ok, output = PkgOps.run_pkg(shell, software_cmd(apply, pkgs, require_all: !named.empty?))
      if !ok && !named.empty? && output.includes?("introuvable")
        PkgOps.log("upgrade", "#{h.short_name} : #{output.strip.lines.last?}")
        FJ.report(FJ::FAILED, output.strip.lines.last? || "paquet(s) introuvable(s)")
        return :failed
      end
      # En dry-run, `pkg upgrade -n` sort non-zéro s'il n'y a RIEN à faire sur
      # certaines versions de pkg — on n'en fait pas un échec, on affiche.
      puts "───── #{h.short_name} ─────"
      puts output.strip.empty? ? "(rien à mettre à jour)" : output.strip
      puts
      trace = apply ? [] of String : new_packages_trace(shell, output, pkgs)
      unless trace.empty?
        puts "───── #{h.short_name} : trace du solveur (nouveaux paquets : #{new_packages(output).join(", ")}) ─────"
        trace.each { |l| puts l }
        puts
      end
      if apply && !ok
        FJ.report(FJ::FAILED, "pkg upgrade : #{output.strip.lines.last?}")
        return :failed
      end

      changed = changed_packages(output)
      result = restart_services(h, shell, changed, apply, restart)

      # Système de base : JAMAIS touché ici (redémarrage, local_unbound,
      # jails → `beryl os-upgrade`), seulement signalé, en lecture seule.
      base = base_pending(shell)
      if base && base > 0
        PkgOps.log("upgrade", "#{h.short_name} : système de base — #{base} paquet(s) en attente, NON installés ici → `beryl os-upgrade #{h.short_name}`")
      end
      # Audit APRÈS la mise à jour en --apply : ne reste que ce qui n'a pas
      # (encore) de correctif.
      vulns, accepted = accept_vulns(h, audit(shell, !h.protected?))
      if vulns.nil?
        PkgOps.log("upgrade", "#{h.short_name} : pkg audit impossible (base des vulnérabilités absente ?)")
      elsif alert = audit_alert({h.fqdn => vulns})
        STDERR.puts alert
      end
      if block = accepted_block(h.fqdn, accepted)
        STDERR.puts block
      end
      if apply
        base_note = base && base > 0 ? " ; système : #{base} paquet(s) en attente (os-upgrade)" : ""
        base_note += " ; ⚠ VULNÉRABLES : #{vulns.join(", ")}" if vulns && !vulns.empty?
        if result[:failed].present?
          FJ.report(FJ::FAILED, "#{changed.size} paquet(s) mis à jour, mais service(s) non relancé(s) : #{result[:failed].join(", ")}#{base_note}")
          return :failed
        elsif changed.empty?
          FJ.report(FJ::UPTODATE, "paquets à jour#{base_note}")
        else
          FJ.report(FJ::UPGRADED, "#{changed.size} paquet(s)#{result[:note]}#{base_note}")
        end
      end
      base && base > 0 ? :base_pending : :ok
    ensure
      shell.try(&.close)
    end

    # Sortie de flotte (dry-run, plusieurs serveurs) : par serveur, les mises
    # à jour en attente au format de pkg, vulnérables marquées ; ligne
    # d'action seulement s'il y a quelque chose à faire.
    #
    # Les serveurs sont examinés `width` à la fois (`--parallel`, réglage
    # `parallel:`), chacun annoncé sur STDERR dès qu'il a fini : sans cela,
    # une société d'une trentaine de serveurs (pkg update, plan, `pkg audit
    # -F` chacun) restait muette plusieurs minutes. La sortie finale garde
    # l'ordre de la portée.
    private def self.fleet_summary(config_root, hosts, skipped, recipes_only : Bool, named : Array(String), width : Int32) : Int32
      PkgOps.log("upgrade", "DRY-RUN : examen de #{hosts.size} serveurs (#{width} à la fois)…")
      states = skipped.map { |h| HostState.new(h.fqdn, true, NOTE_SKIPPED) } +
               probe_all(config_root, hosts, recipes_only, named, width)
      puts fleet_output(states)
      if hint = fleet_hint(states)
        puts
        puts hint
      end
      states.all?(&.ok) ? EXIT_OK : EXIT_FAILED
    end

    # `probe_one` sur chaque serveur, `width` fibres à la fois (les commandes
    # SSH sont des processus : leur attente ne bloque pas les autres). Une
    # ligne de progression par serveur terminé ; résultats dans l'ordre de
    # `hosts`.
    private def self.probe_all(config_root, hosts, recipes_only : Bool, named : Array(String), width : Int32) : Array(HostState)
      results = Array(HostState?).new(hosts.size, nil)
      slots = Channel(Nil).new(width)
      done = Channel(Nil).new
      finished = 0
      hosts.each_with_index do |h, i|
        slots.send(nil)
        spawn do
          st = probe_one(config_root, h, recipes_only, named)
          results[i] = st
          finished += 1
          PkgOps.log("upgrade", "[#{finished}/#{hosts.size}] #{progress_note(st)}")
        ensure
          slots.receive
          done.send(nil)
        end
      end
      hosts.size.times { done.receive }
      results.map(&.not_nil!)
    end

    # Note d'un serveur refusé pour ses paquets nommés (introuvables, ou hors
    # des recettes avec --recipes). Pur.
    def self.refused_note?(note : String) : Bool
      note.includes?("introuvable") || note.includes?("hors des recettes")
    end

    # Ligne de progression d'un serveur examiné. Pur.
    def self.progress_note(st : HostState) : String
      return "#{st.fqdn} : #{st.note}" unless st.ok
      parts = [] of String
      parts << "#{st.lines.size} mise(s) à jour" unless st.lines.empty?
      n = st.vulns.try(&.size) || 0
      parts << "#{n} vulnérable(s)" if n > 0
      "#{st.fqdn} : #{parts.empty? ? st.note : parts.join(", ")}"
    end

    # État d'un serveur, en LECTURE SEULE : plan `pkg upgrade -n` et paquets
    # vulnérables (`pkg audit`).
    private def self.probe_one(config_root, h, recipes_only : Bool, named : Array(String)) : HostState
      user, probe = Beryl::CLI::SshProbe.reachable(h, Beryl::CLI::SshProbe::FREEBSD_PROBE)
      unless user
        return HostState.new(h.fqdn, false, Beryl::CLI::SshProbe.describe(probe.stderr, probe.exit_code), vulns: nil)
      end
      shell = Beryl::Apply.root_shell(h.connection(user), user)
      pkgs, rejected = select_packages(named, recipes_only ? Beryl::CLI::Info.recipe_packages(config_root, [h]) : nil)
      return HostState.new(h.fqdn, false, outside_recipes(rejected), vulns: nil) unless rejected.empty?
      ok, output = pkgs && pkgs.empty? ? {true, ""} : PkgOps.run_pkg(shell, software_cmd(false, pkgs, require_all: !named.empty?))
      if !ok && !named.empty? && output.includes?("introuvable")
        return HostState.new(h.fqdn, false, output.strip.lines.last? || "paquet(s) introuvable(s)", vulns: nil)
      end
      trace = output.empty? ? [] of String : new_packages_trace(shell, output, pkgs)
      vulns, accepted = accept_vulns(h, audit(shell, !h.protected?))
      HostState.new(h.fqdn, true, NOTE_OK, pending_lines(output), vulns, trace, accepted)
    rescue ex
      HostState.new(h.fqdn, false, "erreur : #{ex.message}", vulns: nil)
    ensure
      shell.try(&.close)
    end

    # Services touchés par `changed` : relancés (--apply), signalés sinon.
    # Renvoie {failed: services en échec, note: résumé pour l'état}.
    private def self.restart_services(h, shell, changed : Array(String), apply : Bool, restart : Bool) : NamedTuple(failed: Array(String), note: String)
      none = {failed: [] of String, note: ""}
      return none if changed.empty?
      services, idle = affected_services(shell, changed)
      unless idle.empty?
        PkgOps.log("upgrade", "#{h.short_name} : non relancé(s), aucun démon en cours : #{idle.join(", ")}")
      end
      return none if services.empty?
      unless apply && restart
        why = apply ? "--no-restart" : "dry-run"
        PkgOps.log("upgrade", "#{h.short_name} : service(s) touché(s), à relancer (#{why}) : #{services.join(", ")}")
        return {failed: [] of String, note: " ; services à relancer : #{services.join(", ")}"}
      end
      failed = [] of String
      services.each do |svc|
        PkgOps.log("upgrade", "#{h.short_name} : service #{svc} restart (paquet ou bibliothèque mis à jour)")
        if cut = DISRUPTIVE_RESTARTS[svc]?
          PkgOps.log("upgrade", "#{h.short_name} : ⚠ relancer #{svc} #{cut}")
        end
        Beryl::Apply::Primitive.restart_actions(svc).each do |action|
          # Détachée de la session ssh (sinon un démon relancé la retient sans
          # fin : strongswan sur pkg, 26 oct. 2026) et bornée dans le temps.
          r = shell.exec(Beryl::Apply::Primitive.service_command(svc, action, timeout: RESTART_TIMEOUT), raise_on_error: false)
          if r.exit_code == TIMEOUT_EXIT
            PkgOps.log("upgrade", "#{h.short_name} : ⚠ #{svc} #{action} sans réponse après #{RESTART_TIMEOUT} s — vérifiez `service #{svc} status`")
            failed << svc
            break
          elsif !r.success? && action != "stop"
            # `stop` d'un service déjà arrêté échoue : seul `start` compte alors.
            PkgOps.log("upgrade", "#{h.short_name} : ⚠ #{svc} #{action} en échec : #{(r.stderr + r.stdout).strip.lines.last?}")
            failed << svc
            break
          end
        end
      end
      {failed: failed, note: " ; relancé(s) : #{(services - failed).join(", ")}"}
    end

    # Relances qui coupent un accès réseau le temps de redémarrer : annoncées
    # avant d'être faites.
    DISRUPTIVE_RESTARTS = {
      "openvpn"    => "coupe les tunnels OpenVPN quelques secondes",
      "strongswan" => "coupe les tunnels IPsec quelques secondes",
      "tailscaled" => "coupe le réseau Tailscale quelques secondes",
    }

    # Délai maximal d'une relance (secondes) ; `timeout(1)` sort alors en 124.
    RESTART_TIMEOUT = 120
    TIMEOUT_EXIT    = 124
  end
end
