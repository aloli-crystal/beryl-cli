require "../../spec_helper"
require "../../../src/beryl/cli/os_upgrade"

# Sortie de `pkg -vv` (extrait « Repositories: ») d'un serveur 15.1 ;
# `minor` = mineure détendue dans les URL qui suivent `${VERSION_MINOR}`.
private def pkg_vv(minor : Int32) : String
  <<-OUT
    Repositories:
      FreeBSD-ports: {
        url             : "pkg+https://pkg.FreeBSD.org/FreeBSD:15:amd64/quarterly",
        enabled         : yes,
        priority        : 0,
        mirror_type     : "SRV"
      }
      FreeBSD-kmods: {
        url             : "pkg+https://pkg.FreeBSD.org/FreeBSD:15:amd64/kmods_quarterly_#{minor}",
        enabled         : no,
        priority        : 0
      }
      FreeBSD-base: {
        url             : "pkg+https://pkg.FreeBSD.org/FreeBSD:15:amd64/base_release_1",
        enabled         : yes,
        priority        : 0
      }
      maison: {
        url             : "http://pkg.example.net/FreeBSD:15:amd64-#{minor}",
        enabled         : yes,
        priority        : 10
      }
    OUT
end

describe "Beryl::CLI::OsUpgrade — dépôts qui suivent la mineure" do
  it "enabled_repo_urls : dépôts activés seulement" do
    repos = Beryl::CLI::OsUpgrade.enabled_repo_urls(pkg_vv(1))
    repos.keys.sort.should eq(["FreeBSD-base", "FreeBSD-ports", "maison"])
    repos["maison"].should eq("http://pkg.example.net/FreeBSD:15:amd64-1")
  end

  it "minor_dependent_repos : seuls les dépôts dont l'URL change avec VERSION_MINOR" do
    Beryl::CLI::OsUpgrade.minor_dependent_repos(pkg_vv(1), pkg_vv(2))
      .should eq({"maison" => "http://pkg.example.net/FreeBSD:15:amd64-2"})
  end

  it "minor_dependent_repos : aucun dépôt par mineure → rien à vérifier" do
    Beryl::CLI::OsUpgrade.minor_dependent_repos(pkg_vv(1), pkg_vv(1)).should be_empty
  end
end
