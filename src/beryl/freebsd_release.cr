require "http/client"

module Beryl
  # Détection des RELEASE FreeBSD DISPONIBLES en amont (projet FreeBSD), pour
  # signaler qu'une nouvelle version est sortie (ex. 15.1) sans aller vérifier
  # à la main. Source : le listing du miroir officiel des releases — on ne
  # compte QUE les `X.Y-RELEASE` (pas les -RC/-BETA, ni les snapshots CURRENT).
  #
  # NB : ceci concerne les RELEASE (minor/major, ex. 15.0 → 15.1), PAS les
  # correctifs intra-release (`-pN`) qui relèvent de `freebsd-update`.
  module FreebsdRelease
    LISTING_URL = "https://download.freebsd.org/ftp/releases/amd64/"

    alias Fetcher = Proc(String, String)

    # Fetch HTTP par défaut, suit les redirections (le miroir renvoie souvent
    # un 30x vers un miroir géographique). Injectable pour les tests.
    def self.default_fetch(url : String) : String
      current = url
      5.times do
        resp = HTTP::Client.get(current, headers: HTTP::Headers{"User-Agent" => "beryl"})
        if resp.status.redirection? && (loc = resp.headers["Location"]?)
          current = loc.starts_with?("http") ? loc : "https://download.freebsd.org#{loc}"
          next
        end
        raise "HTTP #{resp.status_code} pour #{current}" unless resp.success?
        return resp.body
      end
      raise "trop de redirections depuis #{url}"
    end

    # Parse le HTML du listing → versions `X.Y` des `X.Y-RELEASE`, triées
    # croissant, dédupliquées. PUR → testable sans réseau.
    def self.parse_listing(html : String) : Array(String)
      html.scan(/(\d+\.\d+)-RELEASE/).map(&.[1]).uniq.sort { |a, b| version_key(a) <=> version_key(b) }
    end

    # Clé de tri numérique d'une version `X.Y` (sinon « 9.0 » > « 10.0 » en alpha).
    def self.version_key(v : String) : {Int32, Int32}
      parts = v.split('.')
      {parts[0]?.try(&.to_i?) || 0, parts[1]?.try(&.to_i?) || 0}
    end

    # Toutes les RELEASE disponibles (versions `X.Y`, triées croissant).
    def self.available(fetcher : Fetcher = ->default_fetch(String)) : Array(String)
      parse_listing(fetcher.call(LISTING_URL))
    end

    # La plus récente toutes branches confondues (ex. « 15.1 »), ou nil.
    def self.latest(fetcher : Fetcher = ->default_fetch(String)) : String?
      available(fetcher).last?
    end

    # Mineures MAINTENUES : la table « Supported FreeBSD releases » de la
    # page sécurité du projet (lignes `releng/X.Y`). Une mineure y entre à
    # son annonce officielle et en sort à sa fin de vie (trois mois après la
    # mineure suivante).
    SECURITY_URL = "https://www.freebsd.org/security/"

    # HTML de la page sécurité → mineures `X.Y` de la table des versions
    # supportées (seulement elle : la prose cite aussi des `releng/…` en
    # exemple), triées croissant. Vide si la table est introuvable. PUR.
    def self.parse_supported(html : String) : Array(String)
      start = html.index(%(id="sup")) || return [] of String
      stop = html.index("</table>", start) || return [] of String
      html[start...stop].scan(/releng\/(\d+\.\d+)/).map(&.[1]).uniq.sort { |a, b| version_key(a) <=> version_key(b) }
    end

    # Mineures maintenues, toutes branches (versions `X.Y`, triées croissant).
    def self.supported(fetcher : Fetcher = ->default_fetch(String)) : Array(String)
      parse_supported(fetcher.call(SECURITY_URL))
    end

    # Mineures d'un majeur à servir : toutes celles publiées (miroir) ou
    # maintenues (table), à partir de la plus ancienne maintenue. Une
    # mineure publiée sur le miroir avant son annonce (ex. 15.2 quelques
    # jours avant) est donc incluse ; une mineure plus ancienne que la plus
    # ancienne maintenue est en fin de vie, donc exclue. nil si la table ne
    # cite aucune mineure de ce majeur (détection inexploitable : rien ne
    # doit être ajouté ni retiré sur cette base). PUR.
    def self.maintained(major : Int32, available : Array(String), supported : Array(String)) : Array(String)?
      of_major = ->(list : Array(String)) { list.select { |v| version_key(v)[0] == major } }
      floor = of_major.call(supported).min_by? { |v| version_key(v) } || return
      (of_major.call(available) + of_major.call(supported)).uniq
        .select { |v| version_key(v) >= version_key(floor) }
        .sort { |a, b| version_key(a) <=> version_key(b) }
    end

    # Mineures à servir pour un majeur (réseau), ou nil si indéterminable.
    def self.maintained_minors(major : Int32, fetcher : Fetcher = ->default_fetch(String)) : Array(String)?
      maintained(major, available(fetcher), supported(fetcher))
    end

    # Mineures maintenues de TOUS les majeurs que la table cite (ex. 14.4,
    # 14.5, 15.1, 15.2), mêmes règles que `maintained`. nil si la table est
    # vide (détection inexploitable). PUR.
    def self.maintained_all(available : Array(String), supported : Array(String)) : Array(String)?
      return if supported.empty?
      supported.map { |v| version_key(v)[0] }.uniq.flat_map { |m| maintained(m, available, supported) || [] of String }
        .sort { |a, b| version_key(a) <=> version_key(b) }
    end

    # Mineures maintenues, tous majeurs (réseau), ou nil si indéterminable.
    def self.all_maintained_minors(fetcher : Fetcher = ->default_fetch(String)) : Array(String)?
      maintained_all(available(fetcher), supported(fetcher))
    end

    # Dernière release par branche MAJEURE : {15 => "15.1", 14 => "14.4", …}.
    def self.latest_by_branch(fetcher : Fetcher = ->default_fetch(String)) : Hash(Int32, String)
      by = {} of Int32 => String
      available(fetcher).each do |v|
        major = version_key(v)[0]
        cur = by[major]?
        by[major] = v if cur.nil? || version_key(v) > version_key(cur)
      end
      by
    end
  end
end
