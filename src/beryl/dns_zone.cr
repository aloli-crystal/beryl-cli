require "socket"
require "./i18n"

module Beryl
  # Un enregistrement DNS d'une zone, indépendant du fournisseur : `name` est
  # le sous-domaine RELATIF à la zone ("" = sommet), `type` en majuscules,
  # `value` en présentation de fichier de zone (TXT entre guillemets, noms
  # absolus avec point final), `ttl` nil = TTL par défaut de la zone.
  record DnsEntry, name : String, type : String, value : String, ttl : Int32? = nil

  # Cœur de `beryl dns record|import|export` et de la primitive `dns-record` :
  # validation des valeurs par type, comparaison, lecture et écriture d'un
  # fichier de zone (RFC 1035), différence entre l'état d'une zone et l'état
  # voulu. Tout est PUR : les appels d'API vivent chez les fournisseurs
  # (`Beryl::Adapter::Dns`).
  #
  # L'unité de travail est le RRSET : toutes les valeurs d'un couple
  # (nom, type). Gandi LiveDNS raisonne ainsi nativement ; chez OVH, un rrset
  # est l'ensemble des enregistrements (subDomain, fieldType).
  module DnsZone
    # Types gérés, triés.
    TYPES = %w[A AAAA CAA CNAME MX NS SRV TXT]

    # Types dont la valeur se termine par un nom de domaine (absolu après
    # normalisation).
    NAME_TYPES = %w[CNAME MX NS SRV]

    # Longueur maximale d'une chaîne TXT (RFC 1035 § 3.3.14) : au-delà, la
    # valeur est coupée en plusieurs chaînes entre guillemets.
    TXT_CHUNK = 255

    # Ce qu'une commande fait d'un rrset : poser l'ensemble EXACT des valeurs
    # données (les autres sont retirées), en AJOUTER sans toucher aux autres,
    # ou en RETIRER.
    enum Mode
      Set
      Add
      Delete
    end

    # Erreur de lecture d'un fichier de zone : `line` = numéro de ligne.
    class ParseError < ArgumentError
      getter line : Int32

      def initialize(message : String, @line : Int32)
        super(I18n.t("dns.zone.parse_error", line: @line, message: message))
      end
    end

    # Changement d'un rrset : valeurs avant et après (après vide = rrset
    # supprimé). `kept`/`added`/`removed` découpent la différence.
    record Change, name : String, type : String, before : Array(String), after : Array(String), ttl : Int32? = nil do
      def kept : Array(String)
        before.select { |v| after.any? { |w| DnsZone.same?(type, v, w) } }
      end

      def added : Array(String)
        after.reject { |w| before.any? { |v| DnsZone.same?(type, v, w) } }
      end

      def removed : Array(String)
        before.reject { |v| after.any? { |w| DnsZone.same?(type, v, w) } }
      end
    end

    # Valide `raw` pour le type et le met en présentation de fichier de zone.
    # Une cible de type nom (CNAME, NS, MX, SRV) est ABSOLUE : point final
    # ajouté s'il manque (sinon la zone le compléterait :
    # `x.example.net.zone.`). Lève `ArgumentError`.
    def self.normalize(type : String, raw : String) : String
      t = raw.strip
      raise ArgumentError.new(I18n.t("dns.record.invalid.unsupported_type", type: type, types: TYPES.join(", "))) unless TYPES.includes?(type)
      raise ArgumentError.new(I18n.t("dns.record.invalid.empty_target")) if t.empty?
      case type
      when "A"
        raise ArgumentError.new(I18n.t("dns.record.invalid.not_ipv4", target: t)) unless Socket::IPAddress.valid_v4?(t)
        t
      when "AAAA"
        raise ArgumentError.new(I18n.t("dns.record.invalid.not_ipv6", target: t)) unless Socket::IPAddress.valid_v6?(t)
        Socket::IPAddress.new(t, 0).address
      when "CNAME", "NS"
        raise ArgumentError.new(I18n.t("dns.record.invalid.name_format", type: type, target: t)) if t.includes?(' ')
        absolute(t)
      when "MX"
        parts = t.split
        unless parts.size == 2 && uint16?(parts[0])
          raise ArgumentError.new(I18n.t("dns.record.invalid.mx_format"))
        end
        "#{parts[0].to_i} #{absolute(parts[1])}"
      when "SRV"
        parts = t.split
        unless parts.size == 4 && parts[0..2].all? { |p| uint16?(p) }
          raise ArgumentError.new(I18n.t("dns.record.invalid.srv_format"))
        end
        "#{parts[0].to_i} #{parts[1].to_i} #{parts[2].to_i} #{absolute(parts[3])}"
      when "CAA"
        m = t.match(/\A(\d{1,3})\s+([A-Za-z0-9]+)\s+(.+)\z/)
        unless m && m[1].to_i <= 255
          raise ArgumentError.new(I18n.t("dns.record.invalid.caa_format"))
        end
        "#{m[1].to_i} #{m[2].downcase} #{quote(unquote(m[3]))}"
      else # TXT
        t.starts_with?('"') ? t : quote_txt(t)
      end
    end

    # Forme de COMPARAISON d'une valeur : deux valeurs de même forme sont le
    # même enregistrement, quelle que soit leur écriture chez le fournisseur
    # (TXT avec ou sans guillemets, coupé en chaînes ou non ; casse des noms ;
    # IPv6 abrégée ou non). Pur.
    def self.canonical(type : String, value : String) : String
      v = value.strip
      case type
      when "TXT"
        unquote(v)
      when "CAA"
        parts = v.split(limit: 3)
        parts.size == 3 ? "#{parts[0].to_i? || parts[0]} #{parts[1].downcase} #{unquote(parts[2])}" : v
      when "AAAA"
        Socket::IPAddress.valid_v6?(v) ? Socket::IPAddress.new(v, 0).address : v.downcase
      else
        v.split.join(' ').downcase
      end
    end

    # Même enregistrement ? (cf. `canonical`). Pur.
    def self.same?(type : String, a : String, b : String) : Bool
      canonical(type, a) == canonical(type, b)
    end

    # Valeurs d'un rrset après une commande `mode` (cf. `Mode`), dans l'ordre
    # de `before` puis des ajouts. Pur.
    def self.apply_mode(mode : Mode, type : String, before : Array(String), values : Array(String)) : Array(String)
      case mode
      in Mode::Set
        kept = before.select { |v| values.any? { |w| same?(type, v, w) } }
        kept + values.reject { |w| kept.any? { |v| same?(type, v, w) } }
      in Mode::Add
        before + values.reject { |w| before.any? { |v| same?(type, v, w) } }.uniq { |w| canonical(type, w) }
      in Mode::Delete
        before.reject { |v| values.any? { |w| same?(type, v, w) } }
      end
    end

    # Enregistrements gérés par beryl : tous sauf le SOA et les NS du
    # sommet, qui restent ceux du fournisseur (une zone déléguée chez lui
    # ne doit pas perdre ses serveurs de noms). Pur.
    def self.managed?(entry : DnsEntry) : Bool
      return false if entry.type == "SOA"
      !(entry.type == "NS" && entry.name.empty?)
    end

    # Différence entre l'état d'une zone et l'état voulu, rrset par rrset,
    # sur les seuls enregistrements gérés (cf. `managed?`). Le TTL n'entre
    # pas dans la comparaison ; celui du fichier est posé avec les valeurs
    # nouvelles. Ordre : suppressions complètes d'abord (un CNAME doit
    # partir avant qu'un A prenne son nom), puis par nom et type. Pur.
    def self.plan(current : Array(DnsEntry), wanted : Array(DnsEntry)) : Array(Change)
      cur = rrsets(current.select { |e| managed?(e) })
      want = rrsets(wanted.select { |e| managed?(e) })
      changes = (cur.keys | want.keys).sort.compact_map do |key|
        before = cur[key]?.try(&.map(&.value)) || [] of String
        target = want[key]?.try(&.map(&.value)) || [] of String
        after = apply_mode(Mode::Set, key[1], before, target)
        next if after.size == before.size && after.all? { |w| before.any? { |v| same?(key[1], v, w) } }
        Change.new(key[0], key[1], before, after, want[key]?.try(&.compact_map(&.ttl).first?))
      end
      deletions, others = changes.partition(&.after.empty?)
      deletions + others
    end

    # Regroupe par (nom, type), noms en minuscules, valeurs dédoublonnées.
    private def self.rrsets(entries : Array(DnsEntry)) : Hash({String, String}, Array(DnsEntry))
      groups = {} of {String, String} => Array(DnsEntry)
      entries.each do |e|
        list = groups[{e.name.downcase, e.type}] ||= [] of DnsEntry
        list << e unless list.any? { |o| same?(e.type, o.value, e.value) }
      end
      groups
    end

    # Fichier de zone des enregistrements gérés, triés par nom, type et
    # valeur, colonnes alignées ; `@` pour le sommet. Pur.
    def self.format(entries : Array(DnsEntry), zone : String) : String
      rows = entries.select { |e| managed?(e) }.sort_by { |e| {e.name, e.type, canonical(e.type, e.value)} }
      width = rows.max_of?(&.name.size) || 1
      String.build do |s|
        s << "$ORIGIN " << zone.rchop('.') << ".\n" # i18n: format
        rows.each do |e|
          s << (e.name.empty? ? "@" : e.name).ljust({width, 1}.max) << "  "
          s << (e.ttl.try(&.to_s) || "").ljust(6) << "  IN  " << e.type.ljust(5) << "  " << e.value << "\n"
        end
      end
    end

    # Lit un fichier de zone (RFC 1035 § 5) : directives `$ORIGIN` et `$TTL`,
    # commentaires `;`, parenthèses sur plusieurs lignes, nom omis (= celui
    # de la ligne précédente), `@`, noms relatifs (complétés par l'origine),
    # TTL avec unités (`1h`, `2d`…), classe `IN` facultative. Le SOA est lu
    # puis ignoré (cf. `managed?`) ; un type hors `TYPES`, une classe autre
    # que IN, un nom hors de la zone ou `$INCLUDE` sont refusés
    # (`ParseError`, avec le numéro de ligne). Pur.
    def self.parse(text : String, zone : String) : Array(DnsEntry)
      zone = zone.downcase.rchop('.')
      origin = "#{zone}."
      default_ttl : Int32? = nil
      previous : String? = nil
      entries = [] of DnsEntry
      logical_lines(text).each do |lineno, raw, indented|
        tokens = tokenize(raw, lineno)
        next if tokens.empty?
        case tokens[0].upcase
        when "$ORIGIN"
          raise ParseError.new(I18n.t("dns.zone.bad_directive", directive: "$ORIGIN"), lineno) unless tokens.size == 2
          origin = absolute_name(tokens[1], origin)
          next
        when "$TTL"
          raise ParseError.new(I18n.t("dns.zone.bad_directive", directive: "$TTL"), lineno) unless tokens.size == 2
          default_ttl = ttl_seconds(tokens[1]) || raise ParseError.new(I18n.t("dns.zone.bad_ttl", ttl: tokens[1]), lineno)
          next
        when "$INCLUDE"
          raise ParseError.new(I18n.t("dns.zone.include_refused"), lineno)
        end
        owner = if indented
                  previous || raise ParseError.new(I18n.t("dns.zone.no_owner"), lineno)
                else
                  absolute_name(tokens.shift, origin)
                end
        previous = owner
        ttl = default_ttl
        2.times do
          break if tokens.empty?
          if seconds = ttl_seconds(tokens[0])
            ttl = seconds
            tokens.shift
          elsif %w[IN CH HS CS].includes?(tokens[0].upcase)
            raise ParseError.new(I18n.t("dns.zone.bad_class", klass: tokens[0]), lineno) unless tokens[0].upcase == "IN"
            tokens.shift
          end
        end
        raise ParseError.new(I18n.t("dns.zone.no_type"), lineno) if tokens.empty?
        type = tokens.shift.upcase
        next if type == "SOA"
        raise ParseError.new(I18n.t("dns.zone.unsupported_type", type: type, types: TYPES.join(", ")), lineno) unless TYPES.includes?(type)
        raise ParseError.new(I18n.t("dns.zone.no_value", type: type), lineno) if tokens.empty?
        if NAME_TYPES.includes?(type)
          tokens[-1] = absolute_name(tokens[-1], origin)
        end
        value = begin
          normalize(type, tokens.join(' '))
        rescue ex : ArgumentError
          raise ParseError.new(ex.message.to_s, lineno)
        end
        entries << DnsEntry.new(relative_name(owner, zone, lineno), type, value, ttl)
      end
      entries
    end

    # Lignes LOGIQUES : commentaires retirés, lignes entre parenthèses
    # jointes. {numéro de la 1ʳᵉ ligne, texte, indentée ?}.
    private def self.logical_lines(text : String) : Array({Int32, String, Bool})
      out = [] of {Int32, String, Bool}
      buffer = ""
      start = 0
      depth = 0
      text.each_line.with_index(1) do |line, lineno|
        stripped = strip_comment(line)
        if depth == 0
          start = lineno
          buffer = stripped
        else
          buffer += " " + stripped
        end
        depth += paren_balance(stripped)
        next if depth > 0
        depth = 0
        indented = buffer.size > 0 && (buffer[0] == ' ' || buffer[0] == '\t')
        out << {start, buffer.gsub(/[()]/, " "), indented} unless buffer.strip.empty?
      end
      raise ParseError.new(I18n.t("dns.zone.unclosed_paren"), start) if depth > 0
      out
    end

    # Retire le commentaire `;` (hors guillemets) d'une ligne.
    private def self.strip_comment(line : String) : String
      quoted = false
      escaped = false
      line.each_char_with_index do |c, i|
        if escaped
          escaped = false
        elsif c == '\\'
          escaped = true
        elsif c == '"'
          quoted = !quoted
        elsif c == ';' && !quoted
          return line[0, i]
        end
      end
      line.chomp
    end

    # Parenthèses ouvertes moins fermées, hors guillemets.
    private def self.paren_balance(line : String) : Int32
      quoted = false
      escaped = false
      n = 0
      line.each_char do |c|
        if escaped
          escaped = false
        elsif c == '\\'
          escaped = true
        elsif c == '"'
          quoted = !quoted
        elsif !quoted
          n += 1 if c == '('
          n -= 1 if c == ')'
        end
      end
      n
    end

    # Mots d'une ligne ; une chaîne entre guillemets est UN mot, guillemets
    # gardés (`"v=spf1 -all"`).
    private def self.tokenize(line : String, lineno : Int32) : Array(String)
      tokens = [] of String
      current = String::Builder.new
      has = false
      quoted = false
      escaped = false
      line.each_char do |c|
        if escaped
          current << c
          escaped = false
        elsif c == '\\'
          current << c
          escaped = true
        elsif c == '"'
          current << c
          has = true
          quoted = !quoted
        elsif !quoted && (c == ' ' || c == '\t')
          tokens << current.to_s if has
          current = String::Builder.new
          has = false
        else
          current << c
          has = true
        end
      end
      raise ParseError.new(I18n.t("dns.zone.unclosed_quote"), lineno) if quoted
      tokens << current.to_s if has
      tokens
    end

    # TTL en secondes (`3600`, `1h`, `1h30m`, `2d`, `1w`), nil si ce n'est
    # pas un TTL.
    def self.ttl_seconds(token : String) : Int32?
      return token.to_i? if token.matches?(/\A\d+\z/)
      return unless token.matches?(/\A(\d+[smhdwSMHDW])+\z/)
      units = {'s' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400, 'w' => 604_800}
      token.downcase.scan(/(\d+)([smhdw])/).sum { |m| m[1].to_i * units[m[2][0]] }
    end

    # Nom absolu (point final) : `@` = origine, nom relatif complété.
    private def self.absolute_name(token : String, origin : String) : String
      return origin if token == "@"
      token.ends_with?('.') ? token.downcase : "#{token.downcase}.#{origin}"
    end

    # Sous-domaine relatif à la zone ("" = sommet) ; `ParseError` hors zone.
    private def self.relative_name(absolute : String, zone : String, lineno : Int32) : String
      name = absolute.rchop('.')
      return "" if name == zone
      return name.rchop(".#{zone}") if name.ends_with?(".#{zone}")
      raise ParseError.new(I18n.t("dns.zone.out_of_zone", name: name, zone: zone), lineno)
    end

    # Nom absolu : point final ajouté s'il manque.
    private def self.absolute(name : String) : String
      name.ends_with?('.') ? name : "#{name}."
    end

    # Entier 0–65535 (priorité, poids, port).
    private def self.uint16?(s : String) : Bool
      (n = s.to_i?) ? 0 <= n <= 65_535 : false
    end

    # Texte d'une valeur entre guillemets, chaînes jointes
    # (`"a" "b"` → `ab`), échappements résolus ; tel quel sans guillemets.
    def self.unquote(value : String) : String
      v = value.strip
      return v unless v.starts_with?('"')
      String.build do |s|
        quoted = false
        escaped = false
        v.each_char do |c|
          if escaped
            s << c
            escaped = false
          elsif c == '\\'
            escaped = true
          elsif c == '"'
            quoted = !quoted
          elsif quoted
            s << c
          end
        end
      end
    end

    # Texte entre guillemets, `"` et `\` échappés.
    private def self.quote(text : String) : String
      %("#{text.gsub('\\', "\\\\").gsub('"', "\\\"")}")
    end

    # TXT en présentation : chaînes de 255 caractères au plus.
    private def self.quote_txt(text : String) : String
      return quote(text) if text.size <= TXT_CHUNK
      text.each_char.slice(TXT_CHUNK).map { |chunk| quote(chunk.join) }.join(' ')
    end
  end
end
