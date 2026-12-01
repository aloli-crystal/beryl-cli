require "../../spec_helper"
require "../../support/fake_shell"

describe Beryl::Apply::SudoShell do
  it "enrobe chaque commande dans `sudo sh -c`" do
    inner = FakeShell.new
    sudo = Beryl::Apply::SudoShell.new(inner)
    sudo.exec("pkg info -e zsh")
    inner.ran?(/sudo sh -c/).should be_true
  end

  it "écrit un fichier via temp + `sudo install` dans un voisin, mis en place par `mv` (atomique)" do
    inner = FakeShell.new
    inner.stub(/mktemp/, stdout: "/tmp/tmp.AbC\n")
    sudo = Beryl::Apply::SudoShell.new(inner)
    sudo.write_file("/etc/ssh/sshd_config.d/10-foo.conf", "Port 22", mode: "0644")
    inner.ran?(/mktemp/).should be_true
    inner.ran?(/^sudo sh -c/).should be_true
    script = inner.commands.find! { |c| c.includes?("install -m") }
    script.should contain("d=/etc/ssh/sshd_config.d/10-foo.conf")
    script.should contain(%(install -m 0644 /tmp/tmp.AbC "$n" && mv -f "$n" "$d"))
    script.should contain(%(n="$d.beryl-new"))
    inner.ran?(%r{rm -f /tmp/tmp.AbC}).should be_true
  end

  it "écrit le voisin d'un lien symbolique à côté de sa cible" do
    script = Beryl::Apply.atomic_install_script("/tmp/x", "/etc/lien", "0600")
    script.should contain(%([ -L "$d" ] && d=$(realpath "$d")))
  end
end
