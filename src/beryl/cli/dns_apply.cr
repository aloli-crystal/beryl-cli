require "../config"
require "../server"
require "../zone"
require "../adapters"
require "./adapter_scope"
require "./account_utils"
require "./scope"

module Beryl::CLI
  # Cœur partagé du nommage DNS multi-hébergeur (ADR-014), extrait de
  # `beryl dns host` pour que `beryl scan --dns` ET `beryl dns host` posent les
  # records EXACTEMENT de la même façon :
  #
  #   - forward A/AAAA  → la zone, servie par l'adaptateur de son
  #     **dns_provider** (`host.dns_provider`, ex. gandi) : `Beryl::Zone`,
  #     rrset remplacé puis zone propagée ;
  #   - reverse PTR     → le serveur, chez l'hébergeur propriétaire de l'IP
  #     (`host.provider`, ex. ovh) : `Beryl::Server#reverse_dns!` (Gandi ne
  #     sait pas).
  #
  # Avant l'extraction, `scan --dns` passait par `DnsSetup` (100% OVH) :
  # une zone hébergée chez Gandi (cas acme : dns_provider=gandi,
  # provider=ovh) faisait 404 « This service does not exist » sur
  # `GET /domain/zone/<zone>/record` — OVH ne connaît pas la zone
  # (constaté qsbg, 9 juin 2026). En passant par le dns_provider réel
  # de la zone, le forward marche quel que soit l'hébergeur DNS.
  #
  # Les adresses sont relues chez l'hébergeur à chaque fois
  # (`Beryl::Server#public_addresses`), quel qu'il soit : une fiche à
  # l'inventaire périmé ne pose jamais une ancienne adresse. Seule l'IPv6
  # de la fiche prime (`inventory.ipv6`, l'adresse que `netif-ipv6` pose
  # vraiment sur le serveur).
  module DnsApply
    extend self

    # Issue d'une tentative de nommage. `beryl dns host` la traduit en code
    # de sortie ; `scan --dns` s'en sert pour continuer en best-effort
    # (le DNS est SECONDAIRE par rapport au scan disques + write).
    enum Outcome
      Applied # forward posé (host joignable) ; secondaires éventuels en `warnings`
      DryRun  # plan affiché, aucun appel API
      Aborted # l'opérateur a refusé au prompt
      Usage   # config invalide (dns_provider manquant, adresse introuvable…)
      Failed  # le forward (BLOQUANT) a échoué
    end

    # Résultat structuré. `short_name` est toujours renseigné (calculé
    # avant tout appel API) pour que `scan` puisse nommer le YAML même
    # quand le DNS échoue.
    struct Result
      getter outcome : Outcome
      getter short_name : String
      getter warnings : Array(String)

      def initialize(@outcome : Outcome, @short_name : String, @warnings : Array(String) = [] of String)
      end
    end

    # Adresses publiques du serveur, lues chez l'hébergeur (appel à l'API) ;
    # l'IPv6 de la fiche prime sur celle que l'API déduit du bloc. Lève
    # `Adapter::Error`.
    def public_addresses(host : Beryl::Config::ResolvedHost, server : Beryl::Server) : Beryl::Adapter::Inventory
      declared = server.public_addresses
      declared.copy_with(ipv6: host.inventory.ipv6 || declared.ipv6)
    end

    # Zone `zone` servie par l'adaptateur du `dns_provider` de la fiche, neuf
    # (son client lit les identifiants déjà chargés). Lève si la fiche n'en
    # déclare pas, ou si l'adaptateur ne sert pas de zones.
    def dns_zone(host : Beryl::Config::ResolvedHost, zone : String,
                 fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH) : Beryl::Zone
      name = host.dns_provider
      if name.nil? || name.empty?
        raise "aucun `dns_provider` pour #{host.fqdn} (déclarez-le dans le .domain.yml)"
      end
      registered = Beryl::Adapter.find(name)
      unless registered && registered.supports?("records")
        raise "`#{name}` ne sert pas de zones DNS (aucun adaptateur DNS de ce nom)"
      end
      Beryl::Zone.new(zone, fresh.call(registered))
    end

    # Pose / resynchronise le DNS de `host` (déjà résolu, credentials
    # déjà appliqués par l'appelant via `apply_all_credentials_to_env!`).
    #
    # `cmd` préfixe les messages (« beryl dns host » ou « beryl scan ») pour
    # que la sortie reste juste selon l'appelant. `fresh` : construction des
    # adaptateurs (specs : faux clients). `ref` : référence du serveur, à la
    # place de celle de la fiche (`scan`, qui vient de la trouver).
    #
    # Ne lève PAS sur un échec de forward : retourne `Outcome::Failed`.
    # L'appelant décide si c'est bloquant (`beryl dns host`) ou best-effort
    # (`scan --dns`).
    def for_host(
      host : Beryl::Config::ResolvedHost,
      hostname_flag : String?,
      zone_flag : String?,
      dry_run : Bool,
      non_interactive : Bool,
      cmd : String = "beryl dns",
      fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
      ref : Beryl::Adapter::ServerRef? = nil,
    ) : Result
      short : String = hostname_flag || host.fqdn.split('.').first
      zone : String = zone_flag || host.domain_name
      fqdn = "#{short}.#{zone}"

      # --- zone et serveur ---------------------------------------------------
      dns_provider_name = host.dns_provider.to_s
      begin
        dns = dns_zone(host, zone, fresh)
        server = Beryl::Server.new(host, fresh.call(Beryl::Server.for(host).adapter), ref)
      rescue ex
        STDERR.puts "#{cmd} : #{ex.message}"
        return Result.new(Outcome::Usage, short)
      end
      compute_provider_name = server.adapter.provider_name

      # --- adresses : relues chez l'hébergeur ------------------------------
      begin
        addresses = public_addresses(host, server)
      rescue ex : Beryl::Adapter::Error
        STDERR.puts "#{cmd} : adresses de #{host.fqdn} illisibles — #{ex.message}"
        return Result.new(Outcome::Usage, short)
      end
      ipv4 = addresses.ipv4
      unless ipv4
        STDERR.puts "#{cmd} : aucune IPv4 publique déclarée par #{compute_provider_name} pour #{host.fqdn}."
        return Result.new(Outcome::Usage, short)
      end
      ipv6 = addresses.ipv6

      log = ->(m : String) { STDERR.puts "[#{Beryl.format_timestamp(Time.local)}] [#{cmd}] #{m}"; nil }

      # --- plan ------------------------------------------------------------
      STDERR.puts
      STDERR.puts "Plan DNS pour #{fqdn}"
      STDERR.puts "─" * 60
      # Labels « action (provider) » alignés sur la plus longue → les `:`
      # tombent en colonne, même si dns_provider ≠ compute_provider.
      fwd = "forward (#{dns_provider_name})"
      rev = "reverse (#{compute_provider_name})"
      ren = I18n.t("dns.host.rename_label", provider: compute_provider_name)
      renames = server.supports?("rename!")
      w = [fwd.size, rev.size, renames ? ren.size : 0].max
      STDERR.puts "  #{fwd.ljust(w)} : A    #{short}.#{zone}  →  #{ipv4}"
      STDERR.puts "  #{fwd.ljust(w)} : AAAA #{short}.#{zone}  →  #{ipv6}" if ipv6
      STDERR.puts "  #{rev.ljust(w)} : #{ipv4}  →  #{fqdn}"
      STDERR.puts "  #{rev.ljust(w)} : #{ipv6}  →  #{fqdn}" if ipv6
      STDERR.puts "  #{ren.ljust(w)} : #{short}" if renames # i18n: format
      STDERR.puts "─" * 60

      if dry_run
        STDERR.puts "DRY-RUN : aucun appel API effectué."
        return Result.new(Outcome::DryRun, short)
      end
      unless non_interactive
        STDERR.print "Exécuter ces actions ? [o/N] : "
        ans = (gets || "").strip.downcase
        unless ans.starts_with?("o") || ans.starts_with?("y")
          STDERR.puts "Abandon."
          return Result.new(Outcome::Aborted, short)
        end
      end

      # --- exécution (résiliente par étape) --------------------------------
      # Le FORWARD est le but principal (host joignable par son nom) → un
      # échec là est bloquant. Le reverse est secondaire : ses échecs sont
      # collectés mais n'annulent pas le reste (ex. le reverse IPv6 OVH peut
      # 404 si l'IP devinée n'est pas la bonne).
      warnings = [] of String

      # 1. forward via la zone (BLOQUANT)
      begin
        forward(dns, short, ipv4, ipv6, log)
      rescue ex
        STDERR.puts "#{cmd} : échec du forward (#{dns_provider_name}) — #{ex.message}"
        return Result.new(Outcome::Failed, short)
      end

      # 2. reverse chez l'hébergeur du serveur (best-effort, propriétaire de l'IP)
      if server.supports?("reverse_dns!")
        warnings.concat(reverse(server, ipv4, fqdn, nil, "IPv4", log))
        if v6 = ipv6
          warnings.concat(reverse(server, v6, fqdn, addresses.ipv6_block, "IPv6", log))
        end
      else
        warnings << "reverse non posé : `#{compute_provider_name}` n'expose pas le reverse DNS."
        Beryl::CLI::Scope.warn("reverse non posé")
      end

      # 3. nom dans la console de l'hébergeur (best-effort)
      if renames
        begin
          server.rename!(short)
          log.call(I18n.t("dns.host.renamed", provider: compute_provider_name, name: short))
        rescue ex : Beryl::Adapter::Error
          warnings << I18n.t("dns.host.rename_failed", provider: compute_provider_name, message: ex.message)
        end
      end

      # --- bilan -----------------------------------------------------------
      if warnings.empty?
        log.call("terminé : #{fqdn} (forward + reverse)")
      else
        STDERR.puts
        STDERR.puts "#{cmd} : forward DNS posé ✓, mais des étapes SECONDAIRES ont échoué :"
        warnings.each { |msg| STDERR.puts "  ⚠ #{msg}" }
        STDERR.puts "  (Le host reste joignable par son nom — ces étapes sont secondaires.)"
        STDERR.puts "  → pour rejouer le reverse quand l'API répond : beryl dns host #{Beryl::CLI::AccountUtils.host_ref(host)} --apply"
      end
      Result.new(Outcome::Applied, short, warnings)
    end

    # Pose le forward A/AAAA via la zone du `dns_provider` RÉEL de la fiche,
    # puis propage. C'est la brique du forward, partagée : `for_host`, et les
    # flux de `scan` qui ont déjà leurs adresses, l'appellent.
    #
    # Lève si `dns_provider` est absent ou sans adaptateur DNS, ou sur
    # échec de l'API — l'appelant décide du caractère bloquant (dans
    # `scan`, tout le DNS est best-effort).
    def forward_via_dns_provider(
      host : Beryl::Config::ResolvedHost,
      zone : String,
      short : String,
      ipv4 : String,
      ipv6 : String?,
      log : Proc(String, Nil),
      fresh : Beryl::CLI::AdapterScope::Fresh = Beryl::CLI::AdapterScope::FRESH,
    ) : Nil
      forward(dns_zone(host, zone, fresh), short, ipv4, ipv6, log, " (#{host.dns_provider})")
    end

    # A (et AAAA) de `short` remplacés par l'adresse du serveur : une valeur
    # déjà en place n'est pas touchée, une valeur périmée en trop est
    # retirée. Puis la zone est propagée.
    private def forward(dns : Beryl::Zone, short : String, ipv4 : String, ipv6 : String?, log : Proc(String, Nil), suffix : String = "") : Nil
      dns.replace_rrset!(short, "A", [ipv4])
      log.call("✓ A    #{short}.#{dns.name} → #{ipv4}#{suffix}")
      if v6 = ipv6
        dns.replace_rrset!(short, "AAAA", [v6])
        log.call("✓ AAAA #{short}.#{dns.name} → #{v6}#{suffix}")
      end
      dns.refresh!
    end

    # Reverse d'une adresse ; rend l'avertissement d'un échec (vide sinon).
    private def reverse(server : Beryl::Server, ip : String, fqdn : String, block : String?, family : String, log : Proc(String, Nil)) : Array(String)
      server.reverse_dns!(ip, fqdn, block)
      log.call("✓ reverse #{ip} → #{fqdn}")
      [] of String
    rescue ex
      if reverse_already_set?(ex)
        log.call("✓ reverse #{ip} → #{fqdn} (déjà posé)")
        return [] of String
      end
      Beryl::CLI::Scope.warn("reverse #{family}")
      detail = ex.message
      if ex.is_a?(Beryl::Adapter::Forbidden)
        detail = "#{detail}\n#{I18n.t("dns.reverse_forbidden", provider: server.adapter.provider_name, account: server.host.account_name)}"
      end
      ["reverse #{family} (#{server.adapter.provider_name}) : #{detail}"]
    end

    # Vrai si l'exception est un « reverse déjà posé à la bonne valeur » :
    # OVH renvoie HTTP 409 « … is already setted » quand le reverse demandé
    # est DÉJÀ celui en place (le message inclut le reverse voulu). C'est
    # idempotent → succès, pas un échec.
    def self.reverse_already_set?(ex : Exception) : Bool
      msg = ex.message || ""
      msg.includes?("already setted") || msg.includes?("already set")
    end
  end
end
