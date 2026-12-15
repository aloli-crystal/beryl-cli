require "http/client"
require "json"
require "../i18n"

module Beryl::Bootstrap
  # Recherche de l'image mfsBSD SE dans les releases d'un dépôt GitHub :
  # celui de la configuration (`mfsbsd_repo`, ex. nos images), sinon celui
  # du projet mfsBSD. `mfsbsd_version` limite la recherche : « 15 » = la
  # dernière 15.x, « 15.1 » = celle-là seulement.
  #
  # **Pourquoi dynamique :** mfsBSD évolue dans son coin côté Martin
  # Matuska, au fil des releases FreeBSD. Figer une version en dur dans
  # beryl (ex: « 14.2 ») condamne l'outil à devoir être rebuildé à
  # chaque nouvelle release. La détection au runtime évite ça et garantit
  # qu'un bootstrap utilise la dernière version disponible au moment du
  # lancement.
  #
  # **mfsBSD SE contient les dists FreeBSD** (base.txz + kernel.txz +
  # MANIFEST) de la MÊME version : installer FreeBSD X.Y via mfsBSD SE
  # X.Y évite le téléchargement et le mismatch pkg. C'est pour ça que
  # `freebsd_version` et `mfsbsd_version` sont synchronisés dans beryl.
  #
  # **Pas de défaut silencieux** (principe) : si la détection échoue
  # (réseau HS, API GitHub en panne, JSON malformé), on lève
  # `DetectionFailed` — pas de fallback sur une valeur arbitraire.
  # L'opérateur peut forcer une version avec
  # `beryl bootstrap --freebsd-version=X.Y`.
  module MfsBSDRelease
    # Dépôt du projet mfsBSD, pris sans `mfsbsd_repo`.
    OFFICIAL_REPO = "mmatuska/mfsbsd"

    # Pattern extrayant la version FreeBSD d'un nom d'asset mfsBSD SE.
    # Accepte `.iso` (format actuel GitHub) et `.img` (ancien format vx.sk).
    SE_ASSET_RX = /^mfsbsd-se-(\d+)\.(\d+)-RELEASE-amd64\.(iso|img)$/

    # Info complète sur une release mfsBSD SE.
    struct Info
      getter version : String   # ex: "15.0"
      getter major : String     # ex: "15"
      getter abi : String       # ex: "FreeBSD:15:amd64"
      getter image_url : String # URL complète du .iso / .img
      getter sha256 : String    # empreinte publiée par GitHub

      def initialize(@version, @major, @abi, @image_url, @sha256)
      end
    end

    class DetectionFailed < Exception
    end

    # Fetcher injectable : reçoit une URL, retourne le corps texte.
    alias Fetcher = String -> String

    # Fetcher par défaut : `HTTP::Client` avec User-Agent (GitHub API
    # refuse les requêtes sans User-Agent). Panne de réseau comprise, tout
    # échec est un `DetectionFailed`.
    def self.default_fetch(url : String) : String
      client = HTTP::Client.new(URI.parse(url))
      client.connect_timeout = 10.seconds
      client.read_timeout = 30.seconds
      response = client.get(
        URI.parse(url).request_target,
        HTTP::Headers{
          "User-Agent" => "beryl/#{Beryl::VERSION}",
          "Accept"     => "application/vnd.github+json",
        },
      )
      raise DetectionFailed.new(
        "HTTP #{response.status_code} sur #{url}"
      ) unless response.status_code == 200
      response.body
    rescue ex : IO::Error | OpenSSL::Error
      raise DetectionFailed.new("#{url} : #{ex.message}")
    end

    # Plus haute version publiée par `repo` qui répond à `wanted` (nil :
    # toutes). Brouillons et préversions ignorés. Une image sans empreinte
    # est refusée : rien ne permettrait de vérifier le téléchargement.
    #
    # `fetcher` est injectable pour les tests.
    def self.latest(repo : String? = nil, wanted : String? = nil, fetcher : Fetcher = ->default_fetch(String)) : Info
      repo ||= OFFICIAL_REPO
      fail!(I18n.t("bootstrap.image.invalid_repo", repo: repo)) unless repo.matches?(/\A[A-Za-z0-9_-]+\/[A-Za-z0-9._-]+\z/)
      fail!(I18n.t("bootstrap.image.invalid_version", version: wanted)) if wanted && !wanted.matches?(/\A\d+(\.\d+)?\z/)

      best = candidates(fetcher.call("https://api.github.com/repos/#{repo}/releases?per_page=100"), repo)
        .select { |c| wanted.nil? || wanted == c.version || wanted == c.version.split('.').first }
        .max_by? { |c| c.version.split('.').map(&.to_i) }
      fail!(I18n.t("bootstrap.image.no_image", repo: repo, version: wanted || "X.Y")) unless best
      sha256 = best.digest.to_s.lchop("sha256:")
      fail!(I18n.t("bootstrap.image.no_digest", url: best.url)) unless sha256.matches?(/\A[0-9a-f]{64}\z/)

      major = best.version.split('.').first
      Info.new(version: best.version, major: major, abi: "FreeBSD:#{major}:amd64", image_url: best.url, sha256: sha256)
    end

    private record Candidate, version : String, url : String, digest : String?

    # Images SE des releases publiées, dans l'ordre de GitHub (la plus
    # récente d'abord : à version égale, c'est elle qui est gardée).
    private def self.candidates(body : String, repo : String) : Array(Candidate)
      releases = JSON.parse(body).as_a? || fail!(I18n.t("bootstrap.image.unreadable", repo: repo))
      releases.reject { |r| r["draft"]?.try(&.as_bool?) || r["prerelease"]?.try(&.as_bool?) }
        .flat_map { |r| r["assets"]?.try(&.as_a?) || [] of JSON::Any }
        .compact_map do |asset|
          m = SE_ASSET_RX.match(asset["name"]?.try(&.as_s?).to_s)
          url = asset["browser_download_url"]?.try(&.as_s?)
          next unless m && url && url.matches?(%r{\Ahttps://[^\s"'`$\\]+\z})
          Candidate.new("#{m[1]}.#{m[2]}", url, asset["digest"]?.try(&.as_s?))
        end
    rescue JSON::ParseException
      fail!(I18n.t("bootstrap.image.unreadable", repo: repo))
    end

    private def self.fail!(message : String) : NoReturn
      raise DetectionFailed.new(message)
    end
  end

  # Version à installer en pkgbase : la dernière release PUBLIÉE de la même
  # majeure que mfsBSD (ex. mfsBSD 15.0 + release 15.1 sortie → 15.1). Jamais
  # en-dessous de la version mfsBSD ; sans info de releases → version mfsBSD.
  def self.pkgbase_target(mfsbsd_version : String, latest_by_branch : Hash(Int32, String)) : String
    major = Beryl::FreebsdRelease.version_key(mfsbsd_version)[0]
    latest = latest_by_branch[major]?
    return mfsbsd_version unless latest
    Beryl::FreebsdRelease.version_key(latest) > Beryl::FreebsdRelease.version_key(mfsbsd_version) ? latest : mfsbsd_version
  end

  # Branche du dépôt pkgbase d'une release X.Y : « 15.1 » → « base_release_1 ».
  def self.base_release_branch(version : String) : String
    "base_release_#{Beryl::FreebsdRelease.version_key(version)[1]}"
  end
end
