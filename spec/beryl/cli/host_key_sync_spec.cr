require "../../spec_helper"
require "../../../src/beryl/cli/host_key_sync"

private alias Sync = Beryl::CLI::HostKeySync

describe Beryl::CLI::HostKeySync do
  it "reconnaît la clé hybride, et elle seule" do
    Sync.hybrid("ssh-mldsa44-ed25519 MMM root@a.example\n").should eq "MMM"
    Sync.hybrid("ssh-ed25519 EEE root@a.example\n").should be_nil
    Sync.hybrid("").should be_nil
  end

  it "ajoute ou remplace la clé hybride sans toucher aux autres" do
    before = Beryl::HostKey.with_entry("z.example ssh-ed25519 ZZZ\n", "a.example", "ssh-ed25519 EEE")
    once = Sync.with_hybrid(before, "a.example", "MMM")
    once.should eq "#{Beryl::HostKey::HEADER}\na.example ssh-ed25519 EEE\na.example ssh-mldsa44-ed25519 MMM\nz.example ssh-ed25519 ZZZ\n"
    Beryl::HostKey.entries(Sync.with_hybrid(once, "a.example", "NEW"), "a.example")
      .should eq({"ssh-ed25519" => "EEE", "ssh-mldsa44-ed25519" => "NEW"})
  end

  # `ssh -G` : les options que ssh retient vraiment.
  it "relit la clé par une connexion stricte, hors session partagée" do
    connection = Beryl.ssh_connection(host: "192.0.2.7", user: "admin", options: {"BatchMode" => "yes"})
    args = Sync.verified_args(connection, "a.example", "/tmp/dossier avec espace/known_hosts")
    output = IO::Memory.new
    Process.run("ssh", ["-G"] + args, output: output).success?.should be_true
    kept = output.to_s.lines
    kept.should contain("hostkeyalgorithms ssh-ed25519")
    kept.should contain("hostkeyalias a.example")
    kept.should contain("stricthostkeychecking true")
    kept.should contain("userknownhostsfile /tmp/dossier avec espace/known_hosts")
    kept.should contain("controlmaster false")
    kept.none?(&.starts_with?("controlpath /")).should be_true
  end

  it "préfère la clé hybride sans gêner un ssh qui ne la connaît pas" do
    output = IO::Memory.new
    Process.run("ssh", ["-F", "/dev/null", "-G", "-o", "HostKeyAlgorithms=#{Beryl::SshConfig::PREFER_HYBRID}", "a.example"], output: output).success?.should be_true
    list = output.to_s.lines.find!(&.starts_with?("hostkeyalgorithms ")).split[1].split(',')
    list.should contain("ssh-ed25519")
    if hybrid = list.index("ssh-mldsa44-ed25519")
      hybrid.should be < list.index!("ssh-ed25519")
    end
  end
end
