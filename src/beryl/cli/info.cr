require "option_parser"
require "./scope"
require "./option_errors"
require "./fmt"
require "./config_git"
require "./adapter_scope"
require "../apply"
require "../freebsd_release" # RELEASE FreeBSD disponibles en amont (--freebsd)
require "./apply"            # Beryl::CLI::Apply.recipes_search_path (paquets gérés par recettes)
require "../vrack_plan"
require "../ssh_config"
require "../ipv6_plan"
require "../i18n"

module Beryl::CLI
  # `beryl info [host] [--usage]` : inventaire des serveurs.
  #   - sans host  : tableau récap de TOUS les hosts (gamme, CPU, RAM, disques)
  #                  + total parc. Lecture HORS-LIGNE (depuis les host.yml
  #                  alimentés par `beryl scan` — instantané, pas de réseau).
  #   - avec host  : fiche détaillée d'un host.
  #   - --usage    : utilisation LIVE (zpool/df/uptime via SSH) en plus.
  module Info
    EXIT_OK    = 0
    EXIT_USAGE = 1

    def self.run(config_root : String, args : Array(String)) : Int32
      usage = false
      system_ssh = false
      refresh = false
      ovh_network = false
      no_commit = false
      adoc = false
      html = false
      versions = false
      updates = false
      all_pkgs = false
      freebsd_releases = false
      adoc_name : String? = nil
      account_hint : String? = nil
      domain_hint : String? = nil
      positional = [] of String
      apply = false

      # OptionParser ne gère pas l'argument OPTIONNEL d'un flag : on extrait
      # `--adoc=NOM` AVANT le parse, et on laisse `--adoc` nu à OptionParser.
      args = args.reject do |a|
        if a.starts_with?("--adoc=")
          adoc = true
          v = a.split('=', 2)[1]
          adoc_name = v unless v.empty? # `--adoc=` (vide) → stdout, pas un fichier ".adoc"
          true
        else
          false
        end
      end

      parser = OptionParser.new do |p|
        p.banner = "USAGE : beryl info [host] [--usage [--system-ssh]] [--adoc[=NOM]|--html]\n" \
                   "        beryl info --versions [--all-pkgs] [société|domaine]   (matrice serveurs × paquets, live)\n" \
                   "        beryl info --updates [société|domaine]                 (versions dispo vs installées, recettes)\n" \
                   "        beryl info --freebsd                                   (dernières RELEASE FreeBSD en amont, ex. 15.1)\n" \
                   "        beryl info --refresh [société|domaine] [--apply]       (MAJ fiches via l'API de l'hébergeur)\n" \
                   "        beryl info --ovh-network <portée>                       (réponses brutes réseau de l'API OVH, lecture seule)"
        p.on("--usage", I18n.t("info.option.usage")) { usage = true }
        p.on("--system-ssh", I18n.t("info.option.system-ssh")) { system_ssh = true }
        p.on("--adoc", I18n.t("info.option.adoc")) { adoc = true }
        p.on("--html", I18n.t("info.option.html")) { html = true }
        p.on("--ovh-network", I18n.t("info.option.ovh-network")) { ovh_network = true }
        p.on("--refresh", I18n.t("info.option.refresh")) { refresh = true }
        p.on("--apply", I18n.t("info.option.apply")) { apply = true }
        p.on("--no-commit", I18n.t("info.option.no-commit")) { no_commit = true }
        p.on("--versions", I18n.t("info.option.versions")) { versions = true }
        p.on("--updates", I18n.t("info.option.updates")) { updates = true }
        p.on("--all-pkgs", I18n.t("info.option.all-pkgs")) { all_pkgs = true }
        p.on("--freebsd", I18n.t("info.option.freebsd")) { freebsd_releases = true }
        p.on("-a NAME", "--account=NAME", I18n.t("common.option.account")) { |v| account_hint = v }
        p.on("-d NAME", "--domain=NAME", I18n.t("common.option.domain")) { |v| domain_hint = v }
        p.on("-h", "--help", I18n.t("common.option.help")) { puts p; exit 0 }
        p.unknown_args { |rest, _| positional = rest }
      end
      Beryl::CLI.handle_option_errors(parser).parse(args)
      raw_scope, _ = Beryl::CLI::Scope.args("info", positional) || return EXIT_USAGE
      positional = raw_scope ? [raw_scope] : [] of String

      return render_freebsd_releases if freebsd_releases # réseau seul, pas de config requise

      root = Beryl::Config::Root.load(config_root)
      # Chaque élément de la portée doit désigner au moins un serveur.
      return EXIT_USAGE if raw_scope && !Beryl::CLI::Scope.hosts("info", root, raw_scope) { true }
      return refresh_metadata(root, positional.first?, no_commit, dry_run: !apply) if refresh
      return render_ovh_network(root, positional.first?) if ovh_network
      if versions
        return render_pkg_versions(config_root, root, positional.first?, all_pkgs, system_ssh)
      end
      if updates
        return render_pkg_updates(config_root, root, positional.first?, system_ssh)
      end
      if html
        hosts = scoped_hosts(root, positional.first?)
        usage_map, os_map = usage ? gather_usage_map(hosts, system_ssh) : {nil, nil}
        return render_html_site(config_root, positional.first?, hosts, usage_map, os_map)
      end
      if adoc
        hosts = scoped_hosts(root, positional.first?)
        usage_map, os_map = usage ? gather_usage_map(hosts, system_ssh) : {nil, nil}
        doc = build_adoc(hosts, positional.first?, usage_map, os_map)
        return render_adoc_pdf(doc, adoc_name) if adoc_name
        puts doc
        return EXIT_OK
      end

      if raw = positional.first?
        parsed = Beryl::CLI::AccountUtils.split_host_path(raw)
        host = root.resolve(parsed[:host],
          account_hint: account_hint || parsed[:account],
          domain_hint: domain_hint || parsed[:domain])
        show_host(host, usage, system_ssh)
      else
        show_all(root, usage)
      end
      EXIT_OK
    rescue ex : Beryl::Config::Root::HostNotFound | Beryl::Config::Root::AmbiguousHost
      STDERR.puts "beryl : #{ex.message}"
      EXIT_USAGE
    end

    # Tableau récap de tous les hosts + total parc.
    private def self.show_all(root : Beryl::Config::Root, usage : Bool) : Nil
      hosts = root.all_hosts_by_fqdn.keys.sort.compact_map do |fqdn|
        root.resolve(fqdn)
      rescue
        nil
      end

      header = ["HOST", "RÔLE", "GAMME", "CPU", "RAM", "DISQUES"]
      rows = hosts.map do |h|
        hw = h.hardware
        [
          h.short_name,
          h.role || "—",
          h.inventory.commercial_range || "—",
          hw ? "#{hw.cores}c/#{hw.threads}t" : "(non scanné)",
          hw ? "#{hw.ram_gb} Go" : "—",
          hw ? (hw.disks.empty? ? "—" : hw.disks.join(" + ")) : "—",
        ]
      end
      print_table(header, rows)

      scanned = hosts.count(&.hardware)
      puts
      puts "#{hosts.size} host(s) — #{scanned} scanné(s), #{hosts.size - scanned} à scanner."
      unless (plan = Beryl::VrackPlan.problems(Beryl::VrackPlan.entries(hosts))).empty?
        puts
        puts "⚠ Plan d'adressage vRack :"
        plan.each { |p| puts "  · #{p}" }
      end
      unless (v6 = Beryl::Ipv6Plan.problems(hosts)).empty?
        puts
        puts "⚠ IPv6 (fiche ≠ bloc OVH) :"
        v6.each { |p| puts "  · #{p}" }
      end
      if usage
        puts
        puts "ℹ --usage est ignoré sans host précis : `beryl info <host> --usage`."
      end
    end

    # Fiche détaillée d'un host (specs hors-ligne + utilisation live si --usage).
    private def self.show_host(host : Beryl::Config::ResolvedHost, usage : Bool, system_ssh : Bool) : Nil
      # Si --usage, on collecte AVANT d'afficher la fiche : l'OS LIVE (uname -sr)
      # remplace alors l'`os:` théorique du YAML (avec version + patch).
      res = usage ? gather_usage(host, system_ssh) : nil
      live_os = res.try(&.os)
      puts "host:           #{host.fqdn}"
      puts "rôle:           #{host.role || "—"}"
      puts "provider:       #{host.provider || "—"}"
      puts "référence:      #{Beryl::CLI::AdapterScope.ref_value(host) || "—"}"
      puts "gamme:          #{host.inventory.commercial_range || "—"}"
      puts "baie (rack):    #{host.inventory.rack || "—"}"
      puts "prix/mois:      #{host.inventory.price || "—"}"
      puts "ipv4 publique:  #{host.inventory.ipv4 || "—"}"
      puts "ipv6 publique:  #{host.inventory.ipv6 || "—"}"
      puts "ip vRack:       #{host.vrack_ip || "—"}"
      os_line = live_os ? "#{live_os} (live)" : host.os
      if live_os
        begin
          if hint = freebsd_upgrade_hint(live_os, Beryl::FreebsdRelease.latest_by_branch)
            os_line += "   #{hint}"
          end
        rescue
          # Réseau indispo : on n'ajoute pas le flag, l'OS reste affiché.
        end
      end
      puts "os:             #{os_line}"
      if hw = host.hardware
        puts "cpu:            #{hw.cpu} (#{hw.cores}c/#{hw.threads}t)"
        puts "ram:            #{hw.ram_gb} Go"
        puts "raid:           #{hw.raid || "aucun (RAID logiciel/ZFS)"}"
        puts "disques (provider) :"
        hw.disks.each { |d| puts "  - #{d}" }
      else
        puts "(host non scanné — lancez `beryl scan #{host.fqdn}` pour les specs/disques)"
      end
      if notes = host.notes
        puts "notes :"
        notes.each_line { |l| puts "  #{l}" }
      end

      return unless res
      puts
      puts "utilisation (live#{system_ssh ? ", via votre ssh" : ""}) :"
      display_usage(res, host, system_ssh)
    end

    # Affiche l'utilisation disque LIVE d'un host (table) à partir d'un résultat
    # déjà collecté. En cas d'échec, on DÉTAILLE la raison par utilisateur tenté
    # (auth, timeout, DNS…) plutôt qu'un « injoignable » muet.
    private def self.display_usage(res : UsageResult, host : Beryl::Config::ResolvedHost, system_ssh : Bool) : Nil
      if rows = res.rows
        if rows.empty?
          puts "  (connecté en #{res.via}, mais aucun volume détecté)"
        else
          print_table(["VOLUME", "TAILLE", "UTILISÉ", "LIBRE", "% LIBRE"],
            rows.map { |r| [r.label, r.size, r.used, r.free, r.pct] })
        end
        return
      end
      puts "  ✗ utilisation indisponible :"
      res.notes.each { |n| puts "    · #{n}" }
      if !system_ssh && (diag = host.ssh_key_diagnostic)
        puts "    ⚠️  #{diag}"
      end
      puts "    → ajoutez --system-ssh pour passer par VOTRE ssh (clé perso)." unless system_ssh
    end

    # Utilisation disque normalisée (une ligne par volume).
    record UsageRow, label : String, size : String, used : String, free : String, pct : String

    # Issue d'une collecte d'usage : `rows` = volumes (nil si aucun user n'a
    # répondu) ; `via` = user qui a réussi ; `notes` = raison d'échec par user ;
    # `os` = OS LIVE déduit du serveur (`uname -sr`, ex. « FreeBSD 15.0-RELEASE-p10 »).
    record UsageResult, rows : Array(UsageRow)?, via : String?, notes : Array(String), os : String? = nil

    # Sortie brute d'une commande distante (lecture seule).
    record Probe, ok : Bool, stdout : String, stderr : String

    # Tentatives de connexion `{user, cible}` ordonnées :
    #   - `--system-ssh` : on IMITE `ssh <fqdn>` — on vise le FQDN et on laisse
    #     VOTRE `~/.ssh/config` résoudre user/hostname/proxyjump. user `nil` = login
    #     par défaut (1ʳᵉ tentative), puis `deploy` en repli (hosts beryl).
    #   - clé beryl : on vise l'hôte SSH réel (service name / IP vRack) en
    #     `connect_user` (admin…) puis `deploy`.
    def self.usage_attempts(host : Beryl::Config::ResolvedHost, system_ssh : Bool) : Array({String?, String})
      # Host CACHÉ derrière le vRack : aucune route publique (port 22 fermé).
      # On vise l'IP vRack (= ssh_host) via le ProxyJump du bastion (ajouté par
      # `remote`), en connect_user puis deploy — dans les DEUX modes. `--system-ssh`
      # par FQDN ne marcherait pas : le FQDN public ne répond pas.
      if host.hidden?
        return [host.connect_user, "deploy"].uniq.map { |u| {u.as(String?), host.ssh_host} }
      end
      # Route directe : on PRÉFÈRE le FQDN logique (ex. ke.example.net, qui résout
      # en DNS public et que vous joignez à la main) et on BASCULE sur le nom OVH
      # (service_name) en repli s'il diffère. Un `ssh_host:` explicite est respecté
      # tel quel (pas de FQDN deviné).
      targets = host.ssh_host_is_provider_name? ? [host.fqdn, host.ssh_host] : [host.ssh_host]
      users = system_ssh ? [nil.as(String?), "deploy".as(String?)] : [host.connect_user, "deploy"].uniq.map(&.as(String?))
      targets.flat_map { |t| users.map { |u| {u, t} } }
    end

    # Récupère l'utilisation disque EN LIVE (best-effort). Tente chaque
    # `{user, cible}` ; `zfs list` des racines de pool sinon `df -h` (sans
    # sudo). Garde la raison
    # d'échec de chaque tentative qui n'a pas répondu.
    #
    # PAS de `2>/dev/null` : le shell de login distant peut être csh (défaut
    # FreeBSD pour `admin`), qui ne comprend PAS la redirection Bourne `2>` et
    # passerait `2` en argument (`uname 2` → « usage: uname »). On capture déjà
    # stderr séparément dans le Probe, donc la redirection est inutile.
    private def self.gather_usage(host : Beryl::Config::ResolvedHost, system_ssh : Bool) : UsageResult
      notes = [] of String
      usage_attempts(host, system_ssh).each do |user, target|
        dest = user ? "#{user}@#{target}" : target
        # `uname -sr` sert À LA FOIS de test d'accès ET de détection OS (nom +
        # version + patch, ex. « FreeBSD 15.0-RELEASE-p10 »). csh-safe (pas de redir).
        pr = remote(host, user, target, "uname -sr", system_ssh)
        unless pr.ok && !pr.stdout.strip.empty? # injoignable / auth KO → tentative suivante
          notes << "#{dest} : #{ssh_reason(pr)}"
          next
        end
        os = pr.stdout.strip
        zp = remote(host, user, target, "zfs list -Hp -d 0 -o name,used,avail", system_ssh).stdout.strip
        rows = zp.empty? ? parse_df(remote(host, user, target, "df -h", system_ssh).stdout) : parse_zfs_roots(zp)
        return UsageResult.new(sort_volumes(rows), dest, notes, os)
      end
      UsageResult.new(nil, nil, notes)
    end

    # Distille le stderr SSH en une cause courte et lisible.
    private def self.ssh_reason(pr : Probe) : String
      e = pr.stderr.downcase
      if e.includes?("permission denied")
        "auth refusée (clé beryl non installée ?)"
      elsif e.includes?("timed out") || e.includes?("timeout")
        "timeout (injoignable — derrière le vRack ?)"
      elsif e.includes?("could not resolve") || e.includes?("name or service not known")
        "DNS introuvable"
      elsif e.includes?("connection refused")
        "connexion refusée (sshd absent / mauvais port ?)"
      elsif e.includes?("no route to host")
        "pas de route"
      else
        pr.stderr.each_line.map(&.strip).reject(&.empty?).first? || "échec ssh"
      end
    end

    # Exécute une commande LECTURE SEULE sur `target` en tant que `user`
    # (`nil` = login par défaut de votre ssh).
    #   - `system_ssh` → shelle vers `ssh` SANS rien forcer d'autre que les
    #     timeouts : c'est VOTRE `~/.ssh/config` (+ agent) qui résout user, vrai
    #     hostname et ProxyJump — on imite `ssh <fqdn>`.
    #   - sinon → SSH HERMÉTIQUE de beryl (sa clé + son ProxyJump dérivé).
    # ConnectTimeout=10s pour ne pas pendouiller. Renvoie TOUJOURS un Probe.
    private def self.remote(host : Beryl::Config::ResolvedHost, user : String?, target : String, cmd : String, system_ssh : Bool) : Probe
      if system_ssh
        args = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new"]
        # Host caché derrière le vRack : rebond par le bastion, puis les autres
        # (replis). Rien pour un host à route directe.
        args.concat(Beryl::SshConfig.jump_options(host.proxy_jumps(user)))
        args << (user ? "#{user}@#{target}" : target) << cmd
        obuf = IO::Memory.new
        ebuf = IO::Memory.new
        st = Process.run("ssh", args, output: obuf, error: ebuf)
        Probe.new(st.success?, obuf.to_s, ebuf.to_s)
      else
        eff_user = user || host.connect_user
        opts = {"ConnectTimeout" => "10"}
        jumps = host.proxy_jumps(eff_user)
        opts["ProxyJump"] = jumps.first unless jumps.empty?
        conn = Beryl.ssh_connection(host: target, user: eff_user, port: host.port,
          identity_file: host.identity_file, options: opts, jump_fallbacks: jumps.skip(1))
        res = conn.exec(cmd, raise_on_error: false)
        Probe.new(res.success?, res.stdout, res.stderr)
      end
    rescue ex
      Probe.new(false, "", ex.message || "erreur de connexion")
    end

    # ─── Versions de paquets (--versions / --updates) ───────────────────────

    # Paquets « gérés » = union des `packages:` des steps `pkg-install` de TOUTES
    # les recettes du chemin de recherche des hosts du périmètre (générique +
    # privé société). C'est la liste « logiciels nécessaires aux applications »,
    # fournie par la mise en œuvre des recettes (pas une liste à maintenir à part).
    def self.recipe_packages(config_root : String, hosts : Array(Beryl::Config::ResolvedHost)) : Array(String)
      dirs = hosts.flat_map { |h| Beryl::CLI::Apply.recipes_search_path(config_root, h) }.uniq
      packages_in_dirs(dirs)
    end

    # Extrait (trié, dédupliqué) les paquets des steps `pkg-install` de tous les
    # `*.recipe.yml` des dossiers donnés. Pur (filesystem) → testable.
    def self.packages_in_dirs(dirs : Array(String)) : Array(String)
      pkgs = [] of String
      dirs.each do |dir|
        next unless Dir.exists?(dir)
        Dir.glob(File.join(dir, "*.recipe.yml")).each do |file|
          doc =
            begin
              YAML.parse(File.read(file))
            rescue
              next
            end
          steps = doc["steps"]?
          next unless steps && steps.as_a?
          steps.as_a.each do |step|
            pi = step["pkg-install"]?
            next unless pi
            arr = pi["packages"]?
            next unless arr && arr.as_a?
            arr.as_a.each { |p| (s = p.as_s?) && pkgs << s }
          end
        end
      end
      pkgs.uniq.sort
    end

    # Parse une sortie `pkg query/rquery '%n %v'` (une ligne « nom version »
    # par paquet) en map nom→version. Pur → testable.
    def self.parse_pkg_lines(output : String) : Hash(String, String)
      map = {} of String => String
      output.each_line do |line|
        n, _, v = line.strip.partition(' ')
        map[n] = v unless n.empty?
      end
      map
    end

    # Map paquet→version pour un host (live SSH). `rquery: true` interroge le
    # dépôt (versions DISPONIBLES) au lieu de l'installé. Tente les users comme
    # `gather_usage`. {nil, nil} si injoignable. csh-safe (pas de redir Bourne).
    def self.gather_pkg_map(host : Beryl::Config::ResolvedHost, system_ssh : Bool, rquery : Bool) : {Hash(String, String)?, String?}
      cmd = rquery ? "pkg rquery -a '%n %v'" : "pkg query -a '%n %v'"
      usage_attempts(host, system_ssh).each do |user, target|
        pr = remote(host, user, target, cmd, system_ssh)
        next unless pr.ok && !pr.stdout.strip.empty?
        return {parse_pkg_lines(pr.stdout), user ? "#{user}@#{target}" : target}
      end
      {nil, nil}
    end

    # `--versions` : matrice serveurs (colonnes) × paquets (lignes), versions
    # INSTALLÉES (live). Lignes = paquets des recettes (défaut) ou TOUS installés.
    private def self.render_pkg_versions(config_root : String, root : Beryl::Config::Root, scope : String?, all_pkgs : Bool, system_ssh : Bool) : Int32
      hosts = scoped_hosts(root, scope)
      if hosts.empty?
        STDERR.puts "beryl : aucun host dans le périmètre."
        return EXIT_USAGE
      end
      STDERR.puts "Versions installées (live SSH) sur #{hosts.size} serveur(s)…"
      maps = {} of String => Hash(String, String)
      unreachable = [] of String
      hosts.each do |h|
        m, _ = gather_pkg_map(h, system_ssh, rquery: false)
        m ? (maps[h.short_name] = m) : (unreachable << h.short_name)
      end
      reachable = hosts.reject { |h| unreachable.includes?(h.short_name) }
      if reachable.empty?
        STDERR.puts "beryl : aucun serveur joignable."
        return EXIT_USAGE
      end

      packages =
        if all_pkgs
          maps.values.flat_map(&.keys).uniq.sort
        else
          recipe_packages(config_root, hosts)
        end
      if packages.empty?
        STDERR.puts "beryl : aucun paquet à afficher (#{all_pkgs ? "rien d'installé ?" : "aucune recette avec pkg-install"})."
        return EXIT_USAGE
      end

      header = ["PAQUET"] + reachable.map(&.short_name)
      rows = packages.map do |pkg|
        [pkg] + reachable.map { |h| maps[h.short_name][pkg]? || "—" }
      end
      print_table(header, rows)
      puts
      puts "#{packages.size} paquet(s) × #{reachable.size} serveur(s)#{all_pkgs ? " (tous installés)" : " (recettes)"}. « — » = non installé."
      puts "injoignables : #{unreachable.join(", ")}" unless unreachable.empty?
      EXIT_OK
    end

    # `--updates` : pour les paquets des recettes, version DISPONIBLE au dépôt vs
    # installée par serveur. « ↑ » = une autre version est disponible au dépôt.
    private def self.render_pkg_updates(config_root : String, root : Beryl::Config::Root, scope : String?, system_ssh : Bool) : Int32
      hosts = scoped_hosts(root, scope)
      if hosts.empty?
        STDERR.puts "beryl : aucun host dans le périmètre."
        return EXIT_USAGE
      end
      packages = recipe_packages(config_root, hosts)
      if packages.empty?
        STDERR.puts "beryl : aucun paquet de recette (pkg-install) dans le périmètre."
        return EXIT_USAGE
      end
      STDERR.puts "Installé + disponible (live SSH) sur #{hosts.size} serveur(s)…"
      installed = {} of String => Hash(String, String)
      avail = {} of String => String # paquet → version dispo (1ʳᵉ source qui répond)
      reachable = [] of Beryl::Config::ResolvedHost
      hosts.each do |h|
        inst, _ = gather_pkg_map(h, system_ssh, rquery: false)
        next unless inst
        reachable << h
        installed[h.short_name] = inst
        # Une seule interro dépôt (même repo pour la flotte) sur le 1er joignable.
        if avail.empty?
          rq, _ = gather_pkg_map(h, system_ssh, rquery: true)
          rq.try(&.each { |n, v| avail[n] = v })
        end
      end
      if reachable.empty?
        STDERR.puts "beryl : aucun serveur joignable."
        return EXIT_USAGE
      end

      header = ["PAQUET", "DISPO"] + reachable.map(&.short_name)
      rows = packages.map do |pkg|
        a = avail[pkg]? || "—"
        cells = reachable.map do |h|
          iv = installed[h.short_name][pkg]?
          if iv.nil?
            "—"
          elsif a != "—" && iv != a
            "↑ #{iv}"
          else
            iv
          end
        end
        [pkg, a] + cells
      end
      print_table(header, rows)
      puts
      puts "DISPO = version au dépôt. « ↑ <v> » = installé v, une autre version est dispo. « — » = absent."
      EXIT_OK
    end

    # À partir d'un OS live (ex. « FreeBSD 15.0-RELEASE-p10 ») et des dernières
    # RELEASE par branche, renvoie un flag d'upgrade (« ↑ 15.1-RELEASE dispo »
    # et/ou « branche 16.x dispo ») ou nil si à jour / version illisible. Pur.
    def self.freebsd_upgrade_hint(live_os : String, by_branch : Hash(Int32, String)) : String?
      return unless live_os.includes?("FreeBSD") # ne compare que des hosts FreeBSD
      m = live_os.match(/(\d+)\.(\d+)/)
      return unless m
      major = m[1].to_i
      inst = "#{m[1]}.#{m[2]}"
      hints = [] of String
      if (bl = by_branch[major]?) && Beryl::FreebsdRelease.version_key(bl) > Beryl::FreebsdRelease.version_key(inst)
        hints << "↑ #{bl}-RELEASE dispo"
      end
      if nm = by_branch.keys.select { |mj| mj > major }.max?
        hints << "branche #{by_branch[nm]}-RELEASE dispo"
      end
      hints.empty? ? nil : hints.join(" ; ")
    end

    # `--freebsd` : dernières RELEASE FreeBSD disponibles en amont (réseau, pas
    # de SSH ni de config). Répond à « une nouvelle version est-elle sortie ? »
    # (ex. 15.1) sans aller vérifier à la main. Une ligne par branche majeure.
    private def self.render_freebsd_releases : Int32
      STDERR.puts "Interrogation des RELEASE FreeBSD disponibles (download.freebsd.org)…"
      by_branch =
        begin
          Beryl::FreebsdRelease.latest_by_branch
        rescue ex
          STDERR.puts "beryl : impossible de récupérer la liste des RELEASE FreeBSD — #{ex.message}"
          return EXIT_USAGE
        end
      if by_branch.empty?
        STDERR.puts "beryl : aucune RELEASE détectée (format du listing inattendu ?)."
        return EXIT_USAGE
      end
      latest = by_branch.values.max_by { |v| Beryl::FreebsdRelease.version_key(v) }
      puts
      puts "RELEASE FreeBSD disponibles (dernière de chaque branche) :"
      by_branch.keys.sort.reverse_each do |major|
        v = by_branch[major]
        puts "  #{v}-RELEASE#{v == latest ? "   ← la plus récente" : ""}"
      end
      puts
      puts "Correctifs intra-release (-pN) : `freebsd-update` sur chaque serveur."
      puts "Versions installées sur vos serveurs : `beryl info <host> --usage` (OS live)."
      EXIT_OK
    end

    # Convertit un pourcentage d'UTILISÉ (ex. `zpool cap`, `df Capacity`) en
    # pourcentage de LIBRE (`36%` → `64%`). Renvoie la chaîne d'origine si on
    # n'arrive pas à la lire (jamais censé arriver).
    def self.free_pct(used : String) : String
      n = used.rstrip('%').to_i?
      n ? "#{100 - n}%" : used
    end

    # Entier d'un pourcentage (`64%` → 64), ou nil.
    def self.pct_int(s : String) : Int32?
      s.rstrip('%').to_i?
    end

    # Ordre des volumes : `zroot` TOUJOURS en premier, puis les autres pools par
    # ordre alphabétique (zdata, ztank…).
    def self.sort_volumes(rows : Array(UsageRow)) : Array(UsageRow)
      rows.sort_by { |r| {r.label == "zroot" ? 0 : 1, r.label} }
    end

    # Parse `zfs list -Hp -d 0 -o name,used,avail` (racine de chaque pool, en
    # octets) → une ligne par pool. Libre = AVAIL de ZFS, comme `df -h` : ce
    # qu'on peut encore écrire, réserve de sécurité (1/32 du pool), parité
    # RAIDZ et réservations déduites. (FREE de `zpool list` les compte encore :
    # zora, 27 oct. 2026, 50,8 Go « libres » pour 21,5 Go écrivables.) Taille =
    # utilisé + libre, comme `df`. Colonne % = le LIBRE.
    def self.parse_zfs_roots(output : String) : Array(UsageRow)
      output.each_line.compact_map do |l|
        f = l.split
        next unless f.size >= 3 && (used = f[1].to_i64?) && (avail = f[2].to_i64?)
        total = used + avail
        pct = total > 0 ? "#{(avail * 100 / total).round.to_i}%" : "0%"
        UsageRow.new(f[0], zfs_size(total), zfs_size(used), zfs_size(avail), pct)
      end.to_a
    end

    # Octets → forme de `zfs list -h` (puissances de 1024, 3 chiffres
    # significatifs : `944G`, `21.5G`, `2.35G`). Pur.
    def self.zfs_size(bytes : Int64) : String
      units = {"B", "K", "M", "G", "T", "P"}
      v = bytes.to_f
      i = 0
      while v >= 1024 && i < units.size - 1
        v /= 1024
        i += 1
      end
      return "#{bytes}B" if i == 0
      fmt = v >= 100 ? "%.0f" : (v >= 10 ? "%.1f" : "%.2f")
      "#{fmt % v}#{units[i]}"
    end

    # Parse `df -h` → utilisation par POOL : un dataset ZFS (`zroot/...`, `zdata`)
    # est regroupé sous son pool (segment avant le 1er `/`), en gardant le montage
    # le plus court (racine du pool) ; un device classique (UFS/ext4) = son montage.
    # Pseudo-FS (devfs/tmpfs/proc…) filtrés. Fonction PURE (sans sudo côté hôte).
    def self.parse_df(output : String) : Array(UsageRow)
      skip = {"devfs", "tmpfs", "procfs", "fdescfs", "linprocfs", "none", "run", "udev", "overlay"}
      best = {} of String => {mnt: String, row: UsageRow}
      order = [] of String
      output.split('\n')[1..].each do |l|
        f = l.split
        next if f.size < 6
        fs = f[0]
        mnt = f[5..].join(" ")
        next if skip.includes?(fs) || !mnt.starts_with?("/")
        next if {"/dev", "/proc", "/sys", "/run"}.any? { |p| mnt == p || mnt.starts_with?("#{p}/") }
        # Dataset ZFS (ne commence PAS par `/`, ex. `zroot/...` ou `zdata`) →
        # regroupé par pool ; device classique (`/dev/...`) → par montage.
        key = fs.starts_with?('/') ? mnt : fs.split('/').first
        cur = best[key]?
        if cur.nil? || mnt.size < cur[:mnt].size
          order << key unless best.has_key?(key)
          best[key] = {mnt: mnt, row: UsageRow.new(key, f[1], f[2], f[3], free_pct(f[4]))}
        end
      end
      order.map { |k| best[k][:row] }
    end

    # Collecte l'usage + l'OS live de chaque host (pour `--adoc`/`--html`).
    # Progrès sur STDERR (stdout = le document). Renvoie {carte d'usage (nil =
    # injoignable), carte OS live (fqdn → « FreeBSD 15.0-RELEASE-p10 »)}.
    private def self.gather_usage_map(hosts : Array(Beryl::Config::ResolvedHost), system_ssh : Bool) : {Hash(String, Array(UsageRow)?), Hash(String, String)}
      rows_map = {} of String => Array(UsageRow)?
      os_map = {} of String => String
      hosts.each do |h|
        STDERR.print "  usage #{h.short_name} … "
        res = gather_usage(h, system_ssh)
        # Diagnostic À L'ÉCRAN (STDERR) — le document (stdout/HTML) reste épuré :
        # il affiche juste `injoignable`, mais ici on dit POURQUOI (auth, timeout,
        # vRack…), host par host, pour savoir où ça coince.
        if rows = res.rows
          STDERR.puts rows.empty? ? "aucun volume" : "ok (#{res.via}, #{res.os})"
        else
          STDERR.puts "✗ injoignable"
          res.notes.each { |n| STDERR.puts "      · #{n}" }
          if !system_ssh && (diag = h.ssh_key_diagnostic)
            STDERR.puts "      ⚠️  #{diag}"
          end
        end
        rows_map[h.fqdn] = res.rows
        os_map[h.fqdn] = res.os.not_nil! if res.os
      end
      {rows_map, os_map}
    end

    # `--refresh [périmètre]` : pour chaque host OVH du périmètre (société,
    # domaine, host, ou tous), récupère gamme + specs via l'API OVH et les
    # écrit dans le host.yml. AUCUN SSH, aucune modif serveur. Le périmètre
    # filtre par société / domaine / fqdn / nom court.
    # Hosts résolus du périmètre (société / domaine / fqdn / nom court ; vide = tous).
    # Public : réutilisé par `beryl update`/`upgrade` pour cibler une portée.
    def self.scoped_hosts(root : Beryl::Config::Root, scope : String?) : Array(Beryl::Config::ResolvedHost)
      hosts = root.all_hosts_by_fqdn.keys.sort.compact_map do |fqdn|
        root.resolve(fqdn)
      rescue
        nil
      end
      return hosts unless (s = scope)
      # LISTE `a,b,c` : union des portées citées (serveur, groupe, domaine…),
      # dans l'ordre de la liste, sans doublon.
      if s.includes?(',')
        return s.split(',').map(&.strip).reject(&.empty?)
          .flat_map { |part| scoped_hosts(root, part) }.uniq(&.fqdn)
      end
      # Forme CHEMIN `société[/domaine]/host` (ex. `acme/pkg`) : on filtre
      # par composants (l'host par nom court OU fqdn).
      if s.includes?("/")
        p = Beryl::CLI::AccountUtils.split_host_path(s)
        return hosts.select do |h|
          (p[:account].nil? || h.account_name == p[:account]) &&
            (p[:domain].nil? || h.domain_name == p[:domain]) &&
            {h.short_name, h.fqdn}.includes?(p[:host])
        end
      end
      # Forme simple : société, domaine, groupe (`<groupe>.group.yml`), fqdn ou
      # nom court.
      hosts.select { |h| {h.account_name, h.domain_name, h.group_name, h.fqdn, h.short_name}.includes?(s) }
    end

    # `--ovh-network <portée>` : pour chaque serveur OVH, les réponses BRUTES de
    # l'API réseau (`/ips`, `specifications/network`) et ce que la fiche en a
    # retenu. Lecture seule (rien n'est écrit), pour un diagnostic ou un ticket.
    private def self.render_ovh_network(root : Beryl::Config::Root, scope : String?) : Int32
      hosts = scoped_hosts(root, scope).reject(&.virtual).select { |h| h.provider == "ovh" && h.ovh_service_name }
      if hosts.empty?
        puts "Aucun serveur OVH dans la portée #{scope || "(tous)"}."
        return EXIT_OK
      end
      hosts.group_by(&.account_name).each do |account, group|
        group.first.apply_all_credentials_to_env!
        ovh = Beryl::Adapter::Ovh.new
        unless ovh.available?
          puts "⚠ #{account} : credentials OVH absents — #{group.size} serveur(s) ignoré(s)."
          next
        end
        group.each do |h|
          sn = h.ovh_service_name.not_nil!
          raw = ovh.network_raw(sn)
          puts "═══ #{h.short_name} — #{sn}#{h.inventory.rack ? " — baie #{h.inventory.rack}" : ""}"
          puts "fiche : ipv6 #{h.inventory.ipv6 || "—"}, passerelle #{h.inventory.ipv6_gateway || "—"}"
          puts "GET /dedicated/server/#{sn}/ips :"
          puts raw[:ips].try(&.to_pretty_json) || "  (erreur API)"
          puts "GET /dedicated/server/#{sn}/specifications/network :"
          puts raw[:network].try(&.to_pretty_json) || "  (erreur API)"
          puts
        end
      end
      EXIT_OK
    end

    # Inventaire d'un serveur selon son hébergeur, écrit par `--refresh`.
    # `ref` : référence trouvée par l'IP, à écrire dans la fiche ; nil si la
    # fiche la donnait déjà.
    record Refreshed, inventory : Beryl::Adapter::Inventory, ref : Beryl::Adapter::ServerRef?

    # `--refresh [portée] [--apply]` : pour chaque serveur de la portée, l'inventaire
    # que donne l'API de son hébergeur (gamme, baie, adresses, prix,
    # matériel), écrit dans sa fiche puis commité. Aucun SSH, aucune
    # modification du serveur. Fiche sans référence chez l'hébergeur : le
    # serveur est cherché par l'IP de son nom (`find_by_ip`), et la
    # référence trouvée est écrite. Essai à blanc par défaut : l'API est lue,
    # les fiches qui changeraient sont marquées `≠`, rien n'est écrit ni
    # commité. `fresh` et `resolve_ip` : specs.
    def self.refresh_metadata(
      root : Beryl::Config::Root,
      scope : String?,
      no_commit : Bool = false,
      fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
      resolve_ip : Proc(String, String?) = ->(name : String) { Beryl::CLI::Scan.resolve_host_ipv4(name) },
      dry_run : Bool = true,
    ) : Int32
      targets = scoped_hosts(root, scope).reject(&.virtual).select do |h|
        Beryl::CLI::AdapterScope.capable?(h, "inventory") ||
          Beryl::CLI::AdapterScope.capable?(h, "find_by_ip", needs_ref: false)
      end
      if targets.empty?
        puts I18n.t("info.refresh.none", scope: scope || I18n.t("info.refresh.all"))
        return EXIT_OK
      end

      ok = 0
      # Par compte (un dépôt de configuration chacun) : fiches récrites, et
      # noms courts de celles que CE passage a modifiées.
      written = Hash(String?, Array(String)).new { |hash, k| hash[k] = [] of String }
      changed = Hash(String?, Array(String)).new { |hash, k| hash[k] = [] of String }
      warned = Set({String?, String}).new
      Beryl::CLI::AdapterScope.each_server(root, targets, fresh) do |server|
        h = server.host
        unless server.adapter.available?
          if warned.add?({h.account_name, server.adapter.name})
            puts I18n.t("info.refresh.no_credentials", account: h.account_name.to_s, provider: server.adapter.display_name)
          end
          next
        end
        unless got = refresh_one(server, resolve_ip)
          puts I18n.t("info.refresh.no_ref", host: h.short_name, provider: server.adapter.display_name)
          next
        end
        path = h.node.source_path
        before = File.read(path)
        content = before
        got.ref.try { |ref| content = upsert_key(content, server.adapter.provider_name, server.adapter.as(Beryl::Adapter::Compute).ref_field, ref.value) }
        content = upsert_block(content, "inventory", inventory_block(got.inventory))
        got.inventory.hardware.try { |hw| content = upsert_block(content, "hardware", hardware_block(hw)) }
        differs = Beryl::CLI::Fmt.normalize(path, content) != before
        changed[h.account_name] << h.short_name if differs
        unless dry_run
          Beryl::CLI::Fmt.write(path, content)
          written[h.account_name] << path
        end
        ok += 1
        puts refreshed_line(h.short_name, got.inventory, dry_run ? (differs ? "≠" : "=") : "✓")
      rescue ex : Beryl::Adapter::Error
        puts I18n.t("info.refresh.api_error", host: server.host.short_name, message: ex.message)
      end
      # Fiches récrites, confiées à git ensemble : il ne commite que celles
      # qui diffèrent du dernier commit (modifications d'un --refresh
      # antérieur comprises) et dit « rien à committer » sinon.
      written.each do |account, paths|
        names = changed[account]
        names = names.empty? ? I18n.t("info.refresh.commit_pending") : names.join(", ")
        Beryl::CLI::ConfigGit.commit(paths, I18n.t("info.refresh.commit", names: names), no_commit)
      end
      puts
      if dry_run
        puts I18n.t("info.refresh.dry_run", changed: changed.values.sum(&.size), total: targets.size,
          command: Beryl.rerun_hint("info", ["--refresh", scope, no_commit ? "--no-commit" : nil].compact))
        return EXIT_OK
      end
      puts I18n.t("info.refresh.summary", ok: ok, total: targets.size)
      EXIT_OK
    end

    # Référence du serveur (fiche, sinon recherche par l'IP de son nom) et
    # son inventaire. nil si l'hébergeur ne le trouve pas.
    private def self.refresh_one(server : Beryl::Server, resolve_ip : Proc(String, String?)) : Refreshed?
      if server.ref?
        return Refreshed.new(server.inventory, nil)
      end
      return unless server.supports?("find_by_ip")
      ip = resolve_ip.call(server.host.ssh_host) || return
      compute = server.adapter.as(Beryl::Adapter::Compute)
      ref = server.adapter.guard { compute.find_by_ip(ip) } || return
      Refreshed.new(server.with_ref(ref.value).inventory, ref)
    end

    # Ligne de compte rendu d'un serveur rafraîchi. Pur.
    def self.refreshed_line(name : String, inv : Beryl::Adapter::Inventory, mark : String) : String
      range = inv.commercial_range || I18n.t("info.refresh.range_unknown")
      rack = inv.rack.try { |r| " [#{r}]" }     # i18n: format
      price = inv.price.try { |pr| " — #{pr}" } # i18n: format
      specs = inv.hardware.try { |hw| I18n.t("info.refresh.specs", cores: hw.cores, threads: hw.threads, ram: hw.ram_gb, disks: hw.disks.size) } ||
              I18n.t("info.refresh.no_specs")
      I18n.t("info.refresh.done", mark: mark, host: name, range: range, rack: rack.to_s, price: price.to_s, specs: specs)
    end

    # Pose `key: value` dans le bloc top-level `block:`, en gardant ses
    # autres clés (remplace la ligne si la clé y est déjà) ; crée le bloc
    # s'il est absent.
    def self.upsert_key(content : String, block : String, key : String, value : String) : String
      lines = content.split('\n')
      line = "  #{key}: #{yaml_text(value)}"
      start = lines.index { |l| l.rstrip == "#{block}:" }
      return upsert_block(content, block, ["#{block}:", line]) unless start
      i = start + 1
      while i < lines.size && lines[i].starts_with?(" ")
        if lines[i].starts_with?("  #{key}:")
          lines[i] = line
          return lines.join('\n')
        end
        i += 1
      end
      lines.insert(start + 1, line)
      lines.join('\n')
    end

    # Lignes du bloc neutre `inventory:`, quel que soit l'hébergeur. Clés par
    # ordre alphabétique, comme `beryl fmt` : un refresh ne réordonne pas le
    # bloc. Un champ inconnu de l'hébergeur n'est pas écrit.
    def self.inventory_block(inv : Beryl::Adapter::Inventory) : Array(String)
      b = ["inventory:"]
      inv.commercial_range.try { |v| b << "  commercial_range: #{yaml_text(v)}" }
      inv.datacenter.try { |v| b << "  datacenter: #{yaml_text(v)}" }
      inv.ipv4.try { |v| b << "  ipv4: #{v}" }
      # IPv6 TOUJOURS quotées : pleines de `:` (et parfois finissant par `::`),
      # YAML les lirait mal sans guillemets.
      inv.ipv6.try { |v| b << %(  ipv6: "#{v}") }
      inv.ipv6_block.try { |v| b << %(  ipv6_block: "#{v}") }
      inv.ipv6_gateway.try { |v| b << %(  ipv6_gateway: "#{v}") }
      if pr = inv.price
        b << "  price:" << "    amount: #{"%.2f" % pr.amount}"
        pr.currency.try { |c| b << "    currency: #{yaml_text(c)}" }
        b << "    period_months: #{pr.period_months}"
      end
      inv.rack.try { |v| b << "  rack: #{yaml_text(v)}" }
      b
    end

    # Texte libre venu d'une API (modèle, zone, baie…) : écrit nu s'il se
    # relit tel quel en YAML, sinon entre guillemets. Ex. la zone brute d'un
    # VPS OVH, « Region OpenStack: os-bhs6 », dont le « : » cassait le fichier.
    def self.yaml_text(value : String) : String
      parsed = YAML.parse("k: #{value}\n")["k"].raw rescue nil
      parsed == value ? value : value.to_json
    end

    # Lignes du bloc `hardware:` (specs déclarées par le provider).
    private def self.hardware_block(hw : Beryl::HardwareSpec) : Array(String)
      # Clés par ordre alphabétique, comme `beryl fmt`.
      b = ["hardware:", "  cores: #{hw.cores}", "  cpu: #{hw.cpu}"]
      unless hw.disks.empty?
        b << "  disks:"
        hw.disks.each { |d| b << "    - #{d}" }
      end
      b << "  raid: #{hw.raid}" if hw.raid
      b << "  ram_gb: #{hw.ram_gb}"
      b << "  threads: #{hw.threads}"
      b
    end

    # Remplace le bloc top-level `key:` (sa ligne + les lignes indentées qui
    # suivent) par `block`, en PRÉSERVANT tout le reste (commentaires inclus).
    # Si le bloc est absent, l'ajoute en fin de fichier (ligne vide de séparation).
    def self.upsert_block(content : String, key : String, block : Array(String)) : String
      lines = content.split('\n')
      if start = lines.index { |l| l.rstrip == "#{key}:" }
        i = start + 1
        while i < lines.size && lines[i].starts_with?(" ")
          i += 1
        end
        return (lines[0...start] + block + lines[i..]).join('\n')
      end
      out = lines.dup
      while !out.empty? && out.last.empty?
        out.pop
      end
      out << ""
      out.concat(block)
      out << ""
      out.join('\n')
    end

    # Document AsciiDoc récapitulatif : synthèse + matériel + réseau vRack +
    # (si `usage` fourni) utilisation disque LIVE. Régénérable :
    # `beryl info --adoc [--usage] <périmètre> > inventaire.adoc`.
    def self.build_adoc(
      hosts : Array(Beryl::Config::ResolvedHost),
      scope : String?,
      usage : Hash(String, Array(UsageRow)?)? = nil,
      os_map : Hash(String, String)? = nil,
      generated : String = Beryl.format_timestamp(Time.local),
    ) : String
      esc = ->(s : String) { s.gsub("|", "\\|") }
      String.build do |io|
        io << "= Inventaire des serveurs"
        io << " — " << scope if scope
        io << '\n'
        # Rendu PDF en PAYSAGE (crystal-asciidoctor-pdf) : tables larges lisibles.
        io << ":pdf-page-layout: landscape\n:pdf-page-size: A4\n"
        # Neutralise le sommaire injecté par la config user de
        # crystal-asciidoctor-pdf (`toc: macro` + `x-title-page-toc`) : inutile
        # pour un inventaire de quelques sections, et il s'affichait sur la page
        # de garde. Les attributs du doc priment sur la user config.
        io << ":toc!:\n:!x-title-page-toc:\n"
        io << ":generated: " << generated << "\n\n"
        io << "_Document généré le #{generated}._\n\n" # date d'écriture visible

        cores = hosts.sum { |h| h.hardware.try(&.cores) || 0 }
        ram = hosts.sum { |h| h.hardware.try(&.ram_gb) || 0 }
        price = hosts.sum { |h| h.inventory.price.try(&.monthly) || 0.0 }
        io << "== Synthèse\n\n[cols=\"1,>1\",frame=ends,grid=rows]\n|===\n"
        io << "| Serveurs | #{hosts.size}\n"
        io << "| Cœurs (vCPU) | #{cores}\n"
        io << "| RAM totale | #{ram} Go\n"
        io << "| Coût mensuel _(prix connus)_ | #{"%.2f" % price} €\n"
        io << "|===\n\n"

        io << "== Matériel\n\n"
        io << "[options=\"header\",cols=\"2,2,2,1,2,3,1,3,>2\"]\n|===\n"
        io << "| Host | Rôle | Nom commercial | Datacentre | Baie | CPU | RAM | Disques | Prix/mois\n\n"
        hosts.each do |h|
          hw = h.hardware
          # « Nom commercial » = la gamme SEULE (ex. RISE-1), sans le CPU qui
          # suit après `|` (redondant avec la colonne CPU).
          gamme = (h.inventory.commercial_range || "—").split('|').first.strip
          cells = [
            h.short_name,
            h.role || "—",
            gamme,
            h.inventory.datacenter.try(&.upcase) || "—",
            h.inventory.rack || "—",
            hw ? "#{hw.cpu} (#{hw.cores}c/#{hw.threads}t)" : "—",
            hw ? "#{hw.ram_gb} Go" : "—",
            # Un groupe de disques par LIGNE (`+` = saut de ligne AsciiDoc).
            (hw && !hw.disks.empty?) ? hw.disks.join(" +\n") : "—",
            h.inventory.price.try(&.to_s) || "—",
          ]
          io << "| " << cells.map { |c| esc.call(c) }.join(" | ") << '\n'
        end
        io << "|===\n\n"

        # Alerte CO-LOCALISATION : baies hébergeant ≥ 2 serveurs (panne baie =
        # perte simultanée → à éviter pour des serveurs redondants).
        racks = Hash(String, Array(String)).new
        hosts.each do |h|
          if r = h.inventory.rack
            (racks[r] ||= [] of String) << h.short_name
          end
        end
        shared = racks.select { |_, v| v.size >= 2 }
        unless shared.empty?
          io << "[WARNING]\n====\n"
          # Chaque baie sur SA ligne : sauts forcés AsciiDoc (` +`) — un simple
          # `\n` serait avalé (texte reflué) dans le bloc admonition.
          lines = ["Serveurs CO-LOCALISÉS (même baie → une panne de baie les perd ensemble) :"]
          shared.each { |r, hs| lines << "*#{esc.call(r)}* : #{hs.join(", ")}" }
          io << lines.join(" +\n") << "\n"
          io << "====\n\n"
        end

        net_hosts = hosts.select { |h| Beryl::CLI::AdapterScope.ref_value(h) || h.inventory.ipv4 || h.inventory.ipv6 || h.vrack_ip }
        unless net_hosts.empty?
          # « Référence » : celle du serveur chez son hébergeur (OVH :
          # `ovh.service_name`, ns….eu, le nom des tickets ; Scaleway : UUID…),
          # distincte du FQDN.
          io << "== Réseau\n\n[options=\"header\",cols=\"2,3,2,3,2,2\"]\n|===\n"
          io << "| Host | Référence | IPv4 publique | IPv6 publique | vRack | Accès SSH\n\n"
          net_hosts.each do |h|
            io << "| #{h.short_name} | #{esc.call(Beryl::CLI::AdapterScope.ref_value(h) || "—")} | #{h.inventory.ipv4 || "—"} | #{h.inventory.ipv6 || "—"} "
            io << "| #{h.vrack_ip || "—"} | #{esc.call(adoc_role(h))}\n"
          end
          io << "|===\n\n"
          Beryl::VrackPlan.problems(Beryl::VrackPlan.entries(hosts)).each { |p| io << "WARNING: Plan d'adressage vRack : #{esc.call(p)}\n\n" }
          Beryl::Ipv6Plan.problems(hosts).each { |p| io << "WARNING: IPv6 : #{esc.call(p)}\n\n" }
        end

        if usage
          io << "== Utilisation disque _(live)_\n\n"
          io << "[options=\"header\",cols=\"2,2,2,1,1,1,>1\"]\n|===\n"
          io << "| Host | OS | Volume | Taille | Utilisé | Libre | % libre\n\n"
          low = [] of String # volumes sous 10% de libre (host / volume : N% libre)
          hosts.each do |h|
            os = os_map.try(&.[h.fqdn]?) || "—" # OS LIVE (uname -sr), colonne 2
            rows = usage[h.fqdn]?
            if rows.nil?
              io << "| #{h.short_name} | — | _injoignable_ | — | — | — | —\n"
            elsif rows.empty?
              io << "| #{h.short_name} | #{esc.call(os)} | _aucun volume_ | — | — | — | —\n"
            else
              rows.each_with_index do |r, i|
                io << "| #{i.zero? ? h.short_name : ""} | #{i.zero? ? esc.call(os) : ""} | #{esc.call(r.label)} | #{r.size} | #{r.used} | #{r.free} | #{r.pct}\n"
                if (fp = pct_int(r.pct)) && fp < 10
                  low << "*#{h.short_name}* / #{r.label} : #{r.pct} libre" # nom serveur en gras (esc.call appliqué plus bas)
                end
              end
            end
          end
          io << "|===\n\n"

          # Alerte SATURATION : un volume sous 10% de libre = risque imminent.
          unless low.empty?
            io << "[WARNING]\n====\n"
            lines = ["Volumes SOUS 10 % de libre (risque de saturation) :"]
            low.each { |l| lines << esc.call(l) }
            io << lines.join(" +\n") << "\n"
            io << "====\n\n"
          end
        end
      end
    end

    # URL du dépôt de l'outil de conversion PDF (message d'erreur s'il manque).
    ASCIIDOCTOR_PDF_TOOL = "crystal-asciidoctor-pdf"
    ASCIIDOCTOR_PDF_URL  = "https://github.com/aloli-crystal/crystal-asciidoctor-pdf"

    # `--adoc=NOM` : écrit `NOM.adoc`, le convertit en PDF via
    # crystal-asciidoctor-pdf (`NOM.adoc.pdf`) et l'ouvre (`open`). Si l'outil
    # est absent, on garde le `.adoc` et on pointe vers la page GitHub.
    private def self.render_adoc_pdf(doc : String, name : String) : Int32
      stem = name.rchop(".adoc") # tolère que l'utilisateur ait déjà mis .adoc
      adoc_path = "#{stem}.adoc"
      File.write(adoc_path, doc)
      puts "✓ #{adoc_path}"

      unless Process.find_executable(ASCIIDOCTOR_PDF_TOOL)
        STDERR.puts "beryl : `#{ASCIIDOCTOR_PDF_TOOL}` introuvable — PDF non généré."
        STDERR.puts "        Installez-le : #{ASCIIDOCTOR_PDF_URL}"
        STDERR.puts "        (#{adoc_path} est écrit ; vous pourrez le convertir ensuite.)"
        return EXIT_USAGE
      end

      unless Process.run(ASCIIDOCTOR_PDF_TOOL, [adoc_path], output: STDOUT, error: STDERR).success?
        STDERR.puts "beryl : échec de #{ASCIIDOCTOR_PDF_TOOL} sur #{adoc_path}."
        return EXIT_USAGE
      end

      pdf_path = "#{adoc_path}.pdf" # crystal-asciidoctor-pdf suffixe .pdf au nom complet
      puts "✓ #{pdf_path}"
      # Ouverture best-effort (macOS `open`) — n'échoue pas la commande.
      Process.run("open", [pdf_path], output: STDOUT, error: STDERR) rescue nil
      EXIT_OK
    end

    # Rôle réseau lisible : bastion / caché (via <z>) / public.
    private def self.adoc_role(h : Beryl::Config::ResolvedHost) : String
      return "bastion" if h.bastion?
      if pj = h.proxy_jump(h.connect_user)
        return "caché (via #{pj.split('@').last.split('.').first})"
      end
      "public"
    end

    # ─── Site HTML (`--html`) : index triable + 1 page par serveur ───────────

    # Échappe une valeur pour insertion HTML (texte ou attribut).
    def self.hesc(s : String) : String
      s.gsub('&', "&amp;").gsub('<', "&lt;").gsub('>', "&gt;").gsub('"', "&quot;")
    end

    # Clé de tri d'une IPv4 (`data-sort`) : un nombre, octet par octet
    # (`192.168.42.4` → 192168042004) ; sans adresse, -1 (en tête). Pur.
    def self.ipv4_sort_key(ip : String?) : Int64
      parts = ip.try(&.split('.').map(&.to_i64?))
      return -1_i64 unless parts && parts.size == 4 && parts.all? { |p| p && p >= 0 && p <= 255 }
      parts.reduce(0_i64) { |acc, p| acc * 1000 + p.not_nil! }
    end

    # Clé de tri d'une IPv6 (`data-sort`) : la forme COMPLÈTE, 8 groupes de 4
    # chiffres hexadécimaux, comparée comme du texte (`2001:41d0:364:4100::1` →
    # `2001:41d0:0364:4100:0000:0000:0000:0001`) ; sans adresse, chaîne vide. Pur.
    def self.ipv6_sort_key(ip : String?) : String
      return "" unless ip && ip.includes?(':')
      head, sep, tail = ip.downcase.partition("::")
      left = head.empty? ? [] of String : head.split(':')
      right = tail.empty? ? [] of String : tail.split(':')
      fill = sep.empty? ? 0 : 8 - left.size - right.size
      return "" if fill < 0
      (left + Array.new(fill, "0") + right).map(&.rjust(4, '0')).join(':')
    end

    # Convertit une taille humaine (`14T`, `460G`, `512K`, `8.0G`) en octets,
    # pour un tri numérique correct des colonnes (`data-sort`). 0 si illisible.
    def self.size_bytes(s : String) : Int64
      m = s.strip.match(/^([\d.]+)\s*([KMGTP]?)/i)
      return 0_i64 unless m
      n = m[1].to_f? || 0.0
      mult = case (m[2]? || "").upcase
             when "K" then 1024.0
             when "M" then 1024.0 ** 2
             when "G" then 1024.0 ** 3
             when "T" then 1024.0 ** 4
             when "P" then 1024.0 ** 5
             else          1.0
             end
      (n * mult).to_i64
    end

    # Répertoire de sortie : `<config>/<société>/info` (périmètre société) ou
    # `<config>/<société>/<domaine>/info` (périmètre domaine ou host). Régénéré
    # à chaque lancement (comme la gem coverage).
    def self.info_dir(config_root : String, scope : String?, hosts : Array(Beryl::Config::ResolvedHost)) : String
      h = hosts.first?
      return File.join(config_root, "info") unless h
      if scope && scope == h.account_name
        File.join(config_root, h.account_name, "info")
      else
        File.join(config_root, h.account_name, h.domain_name, "info")
      end
    end

    # En-tête HTML commun (lie style.css + viewport).
    private def self.html_head(title : String) : String
      "<!DOCTYPE html>\n<html lang=\"fr\">\n<head>\n<meta charset=\"utf-8\">\n" \
      "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n" \
      "<title>#{hesc(title)}</title>\n<link rel=\"stylesheet\" href=\"style.css\">\n</head>\n<body>\n"
    end

    private def self.html_foot : String
      "<script src=\"sort.js\"></script>\n</body>\n</html>\n"
    end

    # Génère le site complet sous `<config>/<scope>/info/` et ouvre l'index.
    private def self.render_html_site(config_root : String, scope : String?,
                                      hosts : Array(Beryl::Config::ResolvedHost),
                                      usage : Hash(String, Array(UsageRow)?)?,
                                      os_map : Hash(String, String)? = nil) : Int32
      if hosts.empty?
        STDERR.puts "beryl : aucun host pour le périmètre#{scope ? " « #{scope} »" : ""}."
        return EXIT_USAGE
      end
      dir = info_dir(config_root, scope, hosts)
      generated = Beryl.format_timestamp(Time.local)
      Dir.mkdir_p(dir)
      File.write(File.join(dir, "style.css"), HTML_STYLE)
      File.write(File.join(dir, "sort.js"), HTML_SORT_JS)
      File.write(File.join(dir, "index.html"), build_html_index(hosts, scope, usage, generated, os_map))
      hosts.each do |h|
        rows = usage ? usage[h.fqdn]? : nil
        File.write(File.join(dir, "#{h.short_name}.html"),
          build_html_host(h, rows, !usage.nil?, generated, os_map.try(&.[h.fqdn]?)))
      end
      index = File.join(dir, "index.html")
      puts "✓ #{hosts.size + 3} fichier(s) écrit(s) dans #{dir}"
      puts "  → #{index}"
      Process.run("open", [index], output: STDOUT, error: STDERR) rescue nil
      EXIT_OK
    end

    # Page d'index : synthèse + alertes + tableaux TRIABLES (clic sur l'en-tête),
    # avec lien vers la page de chaque serveur.
    def self.build_html_index(hosts : Array(Beryl::Config::ResolvedHost), scope : String?,
                              usage : Hash(String, Array(UsageRow)?)?, generated : String,
                              os_map : Hash(String, String)? = nil) : String
      title = "Inventaire des serveurs#{scope ? " — #{scope}" : ""}"
      String.build do |io|
        io << html_head(title)
        io << "<h1>#{hesc(title)}</h1>\n"
        io << "<p class=\"meta\">Document généré le #{hesc(generated)}.</p>\n"

        cores = hosts.sum { |h| h.hardware.try(&.cores) || 0 }
        ram = hosts.sum { |h| h.hardware.try(&.ram_gb) || 0 }
        price = hosts.sum { |h| h.inventory.price.try(&.monthly) || 0.0 }
        io << "<h2>Synthèse</h2>\n<table class=\"kv\">\n"
        io << "<tr><th>Serveurs</th><td>#{hosts.size}</td></tr>\n"
        io << "<tr><th>Cœurs (vCPU)</th><td>#{cores}</td></tr>\n"
        io << "<tr><th>RAM totale</th><td>#{ram} Go</td></tr>\n"
        io << "<tr><th>Coût mensuel <em>(prix connus)</em></th><td>#{"%.2f" % price} €</td></tr>\n</table>\n"

        racks = Hash(String, Array(String)).new
        hosts.each { |h| (racks[h.inventory.rack.not_nil!] ||= [] of String) << h.short_name if h.inventory.rack }
        shared = racks.select { |_, v| v.size >= 2 }
        unless shared.empty?
          io << "<div class=\"warn\"><strong>Serveurs CO-LOCALISÉS</strong> (même baie → une panne de baie les perd ensemble) :\n<ul>\n"
          shared.each { |r, hs| io << "<li><strong>#{hesc(r)}</strong> : #{hesc(hs.join(", "))}</li>\n" }
          io << "</ul></div>\n"
        end

        io << "<h2>Matériel</h2>\n<table class=\"sortable\">\n<thead><tr>"
        %w[Host Rôle Nom\ commercial Datacentre Baie CPU Cœurs RAM Disques Prix/mois].each { |th| io << "<th>#{hesc(th)}</th>" }
        io << "</tr></thead>\n<tbody>\n"
        hosts.each do |h|
          hw = h.hardware
          gamme = (h.inventory.commercial_range || "—").split('|').first.strip
          io << "<tr>"
          io << "<td><a href=\"#{hesc(h.short_name)}.html\">#{hesc(h.short_name)}</a></td>"
          io << "<td>#{hesc(h.role || "—")}</td>"
          io << "<td>#{hesc(gamme)}</td>"
          io << "<td>#{hesc(h.inventory.datacenter.try(&.upcase) || "—")}</td>"
          io << "<td>#{hesc(h.inventory.rack || "—")}</td>"
          io << "<td>#{hesc(hw.try(&.cpu) || "—")}</td>"
          io << "<td data-sort=\"#{hw.try(&.cores) || 0}\">#{hw ? "#{hw.cores}c/#{hw.threads}t" : "—"}</td>"
          io << "<td data-sort=\"#{hw.try(&.ram_gb) || 0}\">#{hw ? "#{hw.ram_gb} Go" : "—"}</td>"
          io << "<td>#{hw && !hw.disks.empty? ? hesc(hw.disks.join(" / ")) : "—"}</td>"
          io << "<td data-sort=\"#{h.inventory.price.try(&.monthly) || 0.0}\">#{(p = h.inventory.price) ? hesc(p.to_s) : "—"}</td>"
          io << "</tr>\n"
        end
        io << "</tbody></table>\n"

        net_hosts = hosts.select { |h| Beryl::CLI::AdapterScope.ref_value(h) || h.inventory.ipv4 || h.inventory.ipv6 || h.vrack_ip }
        unless net_hosts.empty?
          io << "<h2>Réseau</h2>\n<table class=\"sortable\">\n<thead><tr>"
          ["Host", "Référence", "IPv4 publique", "IPv6 publique", "vRack", "Accès SSH"].each { |th| io << "<th>#{hesc(th)}</th>" }
          io << "</tr></thead>\n<tbody>\n"
          net_hosts.each do |h|
            io << "<tr><td><a href=\"#{hesc(h.short_name)}.html\">#{hesc(h.short_name)}</a></td>"
            io << "<td>#{hesc(Beryl::CLI::AdapterScope.ref_value(h) || "—")}</td>"
            io << "<td data-sort=\"#{ipv4_sort_key(h.inventory.ipv4)}\">#{hesc(h.inventory.ipv4 || "—")}</td>"
            io << "<td data-sort=\"#{ipv6_sort_key(h.inventory.ipv6)}\">#{hesc(h.inventory.ipv6 || "—")}</td>"
            io << "<td data-sort=\"#{ipv4_sort_key(h.vrack_ip)}\">#{hesc(h.vrack_ip || "—")}</td><td>#{hesc(adoc_role(h))}</td></tr>\n"
          end
          io << "</tbody></table>\n"
          unless (plan = Beryl::VrackPlan.problems(Beryl::VrackPlan.entries(hosts))).empty?
            io << "<div class=\"warn\"><strong>Plan d'adressage vRack</strong><ul>"
            plan.each { |p| io << "<li>#{hesc(p)}</li>" }
            io << "</ul></div>\n"
          end
          unless (v6 = Beryl::Ipv6Plan.problems(hosts)).empty?
            io << "<div class=\"warn\"><strong>IPv6 (fiche ≠ bloc OVH)</strong><ul>"
            v6.each { |p| io << "<li>#{hesc(p)}</li>" }
            io << "</ul></div>\n"
          end
        end

        if usage
          io << "<h2>Utilisation disque <em>(live)</em></h2>\n<table class=\"sortable\">\n<thead><tr>"
          ["Host", "OS", "Volume", "Taille", "Utilisé", "Libre", "% libre"].each { |th| io << "<th>#{hesc(th)}</th>" }
          io << "</tr></thead>\n<tbody>\n"
          low = [] of {String, String}
          hosts.each do |h|
            link = "<a href=\"#{hesc(h.short_name)}.html\">#{hesc(h.short_name)}</a>"
            os = os_map.try(&.[h.fqdn]?) || "—" # OS LIVE (uname -sr), colonne 2
            rows = usage[h.fqdn]?
            if rows.nil?
              io << "<tr><td>#{link}</td><td>—</td><td colspan=\"5\"><em>injoignable</em></td></tr>\n"
            elsif rows.empty?
              io << "<tr><td>#{link}</td><td>#{hesc(os)}</td><td colspan=\"5\"><em>aucun volume</em></td></tr>\n"
            else
              rows.each do |r|
                low_row = (fp = pct_int(r.pct)) && fp < 10
                # Host et OS sur CHAQUE ligne (pas seulement la 1ʳᵉ du serveur) : le
                # tableau est triable, une ligne doit rester lisible seule.
                io << "<tr#{low_row ? " class=\"low\"" : ""}><td>#{link}</td>"
                io << "<td>#{hesc(os)}</td>"
                io << "<td>#{hesc(r.label)}</td>"
                io << "<td data-sort=\"#{size_bytes(r.size)}\">#{hesc(r.size)}</td>"
                io << "<td data-sort=\"#{size_bytes(r.used)}\">#{hesc(r.used)}</td>"
                io << "<td data-sort=\"#{size_bytes(r.free)}\">#{hesc(r.free)}</td>"
                io << "<td data-sort=\"#{pct_int(r.pct) || 0}\">#{hesc(r.pct)}</td></tr>\n"
                low << {h.short_name, "#{r.label} : #{r.pct} libre"} if low_row
              end
            end
          end
          io << "</tbody></table>\n"
          unless low.empty?
            io << "<div class=\"warn\"><strong>Volumes SOUS 10 % de libre</strong> (risque de saturation) :\n<ul>\n"
            low.each { |s, rest| io << "<li><strong>#{hesc(s)}</strong> / #{hesc(rest)}</li>\n" }
            io << "</ul></div>\n"
          end
        end

        io << html_foot
      end
    end

    # Page détaillée d'UN serveur (fiche + son utilisation disque). `live_os` =
    # OS déduit du serveur (`uname -sr`) ; remplace l'`os:` théorique du YAML.
    def self.build_html_host(host : Beryl::Config::ResolvedHost, rows : Array(UsageRow)?,
                             show_usage : Bool, generated : String, live_os : String? = nil) : String
      hw = host.hardware
      String.build do |io|
        io << html_head(host.fqdn)
        io << "<p><a href=\"index.html\">← Inventaire</a></p>\n"
        io << "<h1>#{hesc(host.fqdn)}</h1>\n<table class=\"kv\">\n"
        kv = ->(k : String, v : String) { io << "<tr><th>#{hesc(k)}</th><td>#{hesc(v)}</td></tr>\n" }
        kv.call("Provider", host.provider || "—")
        kv.call("Référence", Beryl::CLI::AdapterScope.ref_value(host) || "—")
        kv.call("Nom commercial", host.inventory.commercial_range || "—")
        kv.call("Datacentre", host.inventory.datacenter.try(&.upcase) || "—")
        kv.call("Baie (rack)", host.inventory.rack || "—")
        price = host.inventory.price
        kv.call("Prix/mois", price.try(&.to_s) || "—")
        kv.call("IPv4 publique", host.inventory.ipv4 || "—")
        kv.call("IPv6 publique", host.inventory.ipv6 || "—")
        kv.call("IP vRack", host.vrack_ip || "—")
        kv.call("Rôle", host.role || "—")
        kv.call("Accès réseau", adoc_role(host))
        kv.call("OS", live_os ? "#{live_os} (live)" : host.os)
        kv.call("CPU", hw ? "#{hw.cpu} (#{hw.cores}c/#{hw.threads}t)" : "—")
        kv.call("RAM", hw ? "#{hw.ram_gb} Go" : "—")
        kv.call("RAID", hw.try(&.raid) || "aucun (RAID logiciel/ZFS)")
        io << "</table>\n"

        if notes = host.notes
          io << "<h2>Notes</h2>\n<p class=\"notes\">#{hesc(notes)}</p>\n"
        end

        if hw && !hw.disks.empty?
          io << "<h2>Disques (provider)</h2>\n<ul>\n"
          hw.disks.each { |d| io << "<li>#{hesc(d)}</li>\n" }
          io << "</ul>\n"
        end

        if show_usage
          io << "<h2>Utilisation disque <em>(live)</em></h2>\n"
          if rows.nil?
            io << "<p class=\"warn\">injoignable</p>\n"
          elsif rows.empty?
            io << "<p><em>aucun volume détecté</em></p>\n"
          else
            io << "<table class=\"sortable\">\n<thead><tr>"
            ["Volume", "Taille", "Utilisé", "Libre", "% libre"].each { |th| io << "<th>#{hesc(th)}</th>" }
            io << "</tr></thead>\n<tbody>\n"
            rows.each do |r|
              low_row = (fp = pct_int(r.pct)) && fp < 10
              io << "<tr#{low_row ? " class=\"low\"" : ""}><td>#{hesc(r.label)}</td>"
              io << "<td data-sort=\"#{size_bytes(r.size)}\">#{hesc(r.size)}</td>"
              io << "<td data-sort=\"#{size_bytes(r.used)}\">#{hesc(r.used)}</td>"
              io << "<td data-sort=\"#{size_bytes(r.free)}\">#{hesc(r.free)}</td>"
              io << "<td data-sort=\"#{pct_int(r.pct) || 0}\">#{hesc(r.pct)}</td></tr>\n"
            end
            io << "</tbody></table>\n"
          end
        end

        io << "<p class=\"meta\">Généré le #{hesc(generated)}.</p>\n"
        io << html_foot
      end
    end

    # Feuille de style du site (écrite une fois dans info/style.css).
    HTML_STYLE = <<-CSS
      :root { --fg:#1c1e21; --muted:#65676b; --line:#dfe1e5; --accent:#1a73e8; --warn-bg:#fff4e5; --warn-bd:#f0a020; --low:#fde8e8; }
      * { box-sizing:border-box; }
      body { font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,Helvetica,Arial,sans-serif; color:var(--fg); margin:0 auto; max-width:1100px; padding:1.5rem; line-height:1.45; }
      h1 { font-size:1.6rem; margin:.2rem 0 .4rem; }
      h2 { font-size:1.15rem; margin:1.6rem 0 .5rem; border-bottom:2px solid var(--line); padding-bottom:.2rem; }
      a { color:var(--accent); text-decoration:none; } a:hover { text-decoration:underline; }
      p.meta { color:var(--muted); font-size:.85rem; margin:.2rem 0 1rem; }
      table { border-collapse:collapse; width:100%; font-size:.9rem; margin:.3rem 0; }
      th, td { border:1px solid var(--line); padding:.35rem .55rem; text-align:left; }
      thead th { background:#f5f6f7; position:sticky; top:0; }
      table.sortable thead th { cursor:pointer; user-select:none; }
      table.sortable thead th::after { content:"\\2195"; color:var(--muted); font-size:.75em; margin-left:.35em; }
      table.sortable thead th[data-asc="true"]::after { content:"\\2191"; color:var(--accent); }
      table.sortable thead th[data-asc="false"]::after { content:"\\2193"; color:var(--accent); }
      table.kv th { background:#f5f6f7; width:14rem; }
      p.notes { white-space:pre-wrap; }
      tbody tr:nth-child(even) { background:#fafbfc; }
      tr.low td { background:var(--low); }
      div.warn { background:var(--warn-bg); border-left:4px solid var(--warn-bd); padding:.6rem .9rem; margin:1rem 0; border-radius:3px; }
      div.warn ul { margin:.4rem 0 0; }
      CSS

    # Tri des tableaux `.sortable` au clic sur l'en-tête (numérique via data-sort,
    # sinon alphabétique ; bascule asc/desc). Vanilla JS, aucune dépendance.
    HTML_SORT_JS = <<-JS
      document.querySelectorAll("table.sortable").forEach(function (table) {
        var heads = table.tHead.rows[0].cells;
        Array.prototype.forEach.call(heads, function (th, idx) {
          th.addEventListener("click", function () {
            var asc = th.getAttribute("data-asc") !== "true";
            Array.prototype.forEach.call(heads, function (o) { o.removeAttribute("data-asc"); });
            th.setAttribute("data-asc", asc ? "true" : "false");
            var tb = table.tBodies[0];
            var rows = Array.prototype.slice.call(tb.rows);
            rows.sort(function (a, b) {
              var ca = a.cells[idx], cb = b.cells[idx];
              if (!ca || !cb) return 0;
              var xa = ca.getAttribute("data-sort"), xb = cb.getAttribute("data-sort");
              var num = function (v) { return v.trim() !== "" && !isNaN(Number(v)); };
              var r;
              if (xa !== null && xb !== null && !(num(xa) && num(xb))) {
                // Clés textuelles (IPv6 en forme complète) : ordre des caractères.
                r = xa < xb ? -1 : (xa > xb ? 1 : 0);
              } else {
                var na = parseFloat(xa !== null ? xa : ca.textContent);
                var nb = parseFloat(xb !== null ? xb : cb.textContent);
                if (!isNaN(na) && !isNaN(nb)) { r = na - nb; }
                else { r = ca.textContent.trim().localeCompare(cb.textContent.trim()); }
              }
              return asc ? r : -r;
            });
            rows.forEach(function (row) { tb.appendChild(row); });
          });
        });
      });
      JS

    # Table alignée (colonnes ljust), en-tête souligné.
    private def self.print_table(header : Array(String), rows : Array(Array(String))) : Nil
      all = [header] + rows
      widths = (0...header.size).map { |i| all.map { |r| r[i].size }.max }
      line = ->(r : Array(String)) do
        r.each_with_index.map { |c, i| c.ljust(widths[i]) }.to_a.join("  ")
      end
      puts line.call(header)
      puts widths.map { |w| "─" * w }.join("──")
      rows.each { |r| puts line.call(r) }
    end
  end
end
