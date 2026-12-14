require "../spec_helper"

# HTML représentatif d'un autoindex du miroir releases/amd64/ : on y mêle des
# RC (à IGNORER) et une vieille branche pour vérifier le tri NUMÉRIQUE (9 < 10).
private LISTING = <<-HTML
  <html><head><title>Index of /ftp/releases/amd64/</title></head><body>
  <a href="../">../</a>
  <a href="9.3-RELEASE/">9.3-RELEASE/</a>
  <a href="13.5-RELEASE/">13.5-RELEASE/</a>
  <a href="14.3-RELEASE/">14.3-RELEASE/</a>
  <a href="14.4-RELEASE/">14.4-RELEASE/</a>
  <a href="15.0-RELEASE/">15.0-RELEASE/</a>
  <a href="15.1-RELEASE/">15.1-RELEASE/</a>
  <a href="15.2-RC1/">15.2-RC1/</a>
  <a href="ISO-IMAGES/">ISO-IMAGES/</a>
  </body></html>
  HTML

private FETCHER = ->(_url : String) { LISTING }

describe Beryl::FreebsdRelease do
  describe ".parse_listing" do
    it "extrait les X.Y des X.Y-RELEASE, triés numériquement, sans les RC" do
      Beryl::FreebsdRelease.parse_listing(LISTING).should eq(["9.3", "13.5", "14.3", "14.4", "15.0", "15.1"])
    end

    it "déduplique" do
      Beryl::FreebsdRelease.parse_listing("15.1-RELEASE 15.1-RELEASE 15.0-RELEASE").should eq(["15.0", "15.1"])
    end
  end

  describe ".version_key" do
    it "trie numériquement (9 < 10, pas alphabétique)" do
      (Beryl::FreebsdRelease.version_key("9.3") < Beryl::FreebsdRelease.version_key("10.0")).should be_true
      (Beryl::FreebsdRelease.version_key("15.1") > Beryl::FreebsdRelease.version_key("15.0")).should be_true
    end
  end

  describe ".latest" do
    it "renvoie la plus récente toutes branches" do
      Beryl::FreebsdRelease.latest(FETCHER).should eq("15.1")
    end
  end

  describe ".latest_by_branch" do
    it "donne la dernière de chaque branche majeure" do
      Beryl::FreebsdRelease.latest_by_branch(FETCHER).should eq({9 => "9.3", 13 => "13.5", 14 => "14.4", 15 => "15.1"})
    end
  end
end

# Extrait représentatif de https://www.freebsd.org/security/ : la prose cite
# un `releng/…` en exemple (à IGNORER), seule la table compte.
private SECURITY = <<-HTML
  <p>The Security Branch tags have names like <code>releng/13.9</code>.</p>
  <h2 id="sup">Supported FreeBSD releases</h2>
  <table><tbody>
  <tr><td><p>stable/15</p></td><td><p>n/a</p></td></tr>
  <tr><td><p>releng/15.1</p></td><td><p>15.1-RELEASE</p></td></tr>
  <tr><td><p>stable/14</p></td><td><p>n/a</p></td></tr>
  <tr><td><p>releng/14.5</p></td><td><p>14.5-RELEASE</p></td></tr>
  <tr><td><p>releng/14.4</p></td><td><p>14.4-RELEASE</p></td></tr>
  </tbody></table>
  <p>Branch names like releng/12.4 are retired.</p>
  HTML

describe "Beryl::FreebsdRelease (mineures maintenues)" do
  it "parse_supported : lit la seule table des versions supportées" do
    Beryl::FreebsdRelease.parse_supported(SECURITY).should eq(["14.4", "14.5", "15.1"])
  end

  it "parse_supported : table introuvable → vide" do
    Beryl::FreebsdRelease.parse_supported("<html>maintenance</html>").should be_empty
  end

  it "maintained : mineure publiée avant son annonce incluse, mineure en fin de vie exclue" do
    available = ["14.3", "14.4", "15.0", "15.1", "15.2"]
    Beryl::FreebsdRelease.maintained(15, available, ["14.4", "14.5", "15.1"]).should eq(["15.1", "15.2"])
    Beryl::FreebsdRelease.maintained(14, available, ["14.4", "14.5", "15.1"]).should eq(["14.4", "14.5"])
  end

  it "maintained : 15.1 sortie de la table (fin de vie) → retirée" do
    Beryl::FreebsdRelease.maintained(15, ["15.0", "15.1", "15.2"], ["15.2"]).should eq(["15.2"])
  end

  it "maintained : aucune mineure du majeur dans la table → nil (rien à conclure)" do
    Beryl::FreebsdRelease.maintained(16, ["16.0"], ["15.1"]).should be_nil
    Beryl::FreebsdRelease.maintained(15, ["15.1"], [] of String).should be_nil
  end

  it "maintained_minors : réunit miroir et table" do
    fetcher = ->(url : String) { url == Beryl::FreebsdRelease::SECURITY_URL ? SECURITY : LISTING }
    Beryl::FreebsdRelease.maintained_minors(15, fetcher).should eq(["15.1"])
  end

  it "maintained_all : tous les majeurs de la table, table vide → nil" do
    available = ["14.3", "14.4", "15.0", "15.1", "15.2"]
    Beryl::FreebsdRelease.maintained_all(available, ["14.4", "14.5", "15.1"]).should eq(["14.4", "14.5", "15.1", "15.2"])
    Beryl::FreebsdRelease.maintained_all(available, [] of String).should be_nil
  end
end
