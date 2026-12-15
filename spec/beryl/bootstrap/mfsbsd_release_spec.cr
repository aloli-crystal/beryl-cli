require "../../spec_helper"

private alias Images = Beryl::Bootstrap::MfsBSDRelease

private def asset(version : String, digest : String? = "sha256:#{"ab" * 32}", prefix = "mfsbsd-se", ext = "iso", tag = version)
  name = "#{prefix}-#{version}-RELEASE-amd64.#{ext}"
  {name: name, browser_download_url: "https://example.org/#{tag}/#{name}", digest: digest}
end

private def release(*assets, draft = false, prerelease = false)
  {assets: assets.to_a, draft: draft, prerelease: prerelease}
end

# Réponse de l'API GitHub simulée, sans réseau.
private def fetcher(*releases) : Images::Fetcher
  body = releases.to_a.to_json
  ->(_url : String) { body }
end

describe Beryl::Bootstrap::MfsBSDRelease do
  describe ".latest" do
    published = fetcher(release(asset("15.2")), release(asset("16.0")), release(asset("15.10")), release(asset("14.4")))

    it "majeure seule : la dernière de cette majeure, jamais la suivante" do
      info = Images.latest("initech/mfsbsd-se", "15", published)
      info.version.should eq("15.10")
      info.major.should eq("15")
      info.abi.should eq("FreeBSD:15:amd64")
      info.image_url.should eq("https://example.org/15.10/mfsbsd-se-15.10-RELEASE-amd64.iso")
      info.sha256.should eq("ab" * 32)
    end

    it "version précise : celle-là ; sans version : la plus haute" do
      Images.latest("initech/mfsbsd-se", "15.2", published).version.should eq("15.2")
      Images.latest("initech/mfsbsd-se", nil, published).version.should eq("16.0")
    end

    it "interroge le dépôt déclaré, sinon celui du projet mfsBSD" do
      urls = [] of String
      spy = ->(url : String) { urls << url; [release(asset("15.0"))].to_json }
      Images.latest("initech/mfsbsd-se", "15", spy)
      Images.latest(nil, nil, spy)
      urls.should eq([
        "https://api.github.com/repos/initech/mfsbsd-se/releases?per_page=100",
        "https://api.github.com/repos/mmatuska/mfsbsd/releases?per_page=100",
      ])
    end

    it "à version égale, garde la release la plus récente" do
      f = fetcher(release(asset("15.2", tag: "neuve")), release(asset("15.2", tag: "ancienne")))
      Images.latest("initech/mfsbsd-se", "15", f).image_url.should contain("/neuve/")
    end

    it "ignore brouillons, préversions et images autres que SE ; accepte .img" do
      f = fetcher(
        release(asset("15.4"), draft: true),
        release(asset("15.3"), prerelease: true),
        release(asset("15.2", prefix: "mfsbsd"), asset("15.2", prefix: "mfsbsd-mini"), asset("15.1", ext: "img")),
      )
      Images.latest("initech/mfsbsd-se", "15", f).image_url.should end_with("mfsbsd-se-15.1-RELEASE-amd64.img")
    end

    it "aucune image de la version voulue : erreur qui nomme le dépôt" do
      expect_raises(Images::DetectionFailed, /mfsbsd-se-17 .*initech\/mfsbsd-se/) do
        Images.latest("initech/mfsbsd-se", "17", published)
      end
    end

    it "sans empreinte publiée : refus" do
      [nil, "", "md5:abc"].each do |digest|
        expect_raises(Images::DetectionFailed, /empreinte/) do
          Images.latest("initech/mfsbsd-se", "15", fetcher(release(asset("15.2", digest: digest))))
        end
      end
    end

    it "dépôt ou version mal écrits : refus avant toute requête" do
      offline = ->(url : String) : String { raise "requête inattendue : #{url}" }
      ["initech", "https://github.com/initech/mfsbsd-se", "a/b/c"].each do |repo|
        expect_raises(Images::DetectionFailed, /mfsbsd_repo/) { Images.latest(repo, "15", offline) }
      end
      ["latest", "15.", "15.1.2"].each do |version|
        expect_raises(Images::DetectionFailed, /version/) { Images.latest("initech/mfsbsd-se", version, offline) }
      end
    end

    it "réponse illisible : DetectionFailed" do
      [%({"message": "Not Found"}), "<html>"].each do |body|
        expect_raises(Images::DetectionFailed, /illisible/) do
          Images.latest("initech/mfsbsd-se", "15", ->(_url : String) { body })
        end
      end
    end
  end

  describe ".pkgbase_target" do
    it "prend la dernière release de la même majeure, même si mfsBSD est en retard" do
      Beryl::Bootstrap.pkgbase_target("15.0", {15 => "15.1", 14 => "14.4"}).should eq("15.1")
    end

    it "garde la version mfsBSD si rien de plus récent (ou pas d'info réseau)" do
      Beryl::Bootstrap.pkgbase_target("15.1", {15 => "15.1"}).should eq("15.1")
      Beryl::Bootstrap.pkgbase_target("15.0", {} of Int32 => String).should eq("15.0")
    end

    it "ne change jamais de majeure" do
      Beryl::Bootstrap.pkgbase_target("15.0", {16 => "16.0"}).should eq("15.0")
    end
  end

  describe ".base_release_branch" do
    it "mappe X.Y → base_release_<mineure>" do
      Beryl::Bootstrap.base_release_branch("15.1").should eq("base_release_1")
      Beryl::Bootstrap.base_release_branch("15.0").should eq("base_release_0")
    end
  end
end
