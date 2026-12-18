require "../../spec_helper"
require "file_utils"
require "../../../src/beryl/cli/bake_seed"
require "../../../src/beryl/cli/env"
require "../../../src/beryl/cli/rotate_key"

# Aucune commande n'écrit ni n'agit sans `--apply`.

private UNSORTED = "[ovh]\nB = \"2\"\nA = \"1\"\n"
private SORTED   = Beryl::CLI::VaultSort.sort(UNSORTED)

private def with_dir(&)
  dir = File.join(Dir.tempdir, "beryl-apply-required-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(File.join(dir, "initech"))
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

# Coffre en clair dans un fichier jetable, à la place du coffre chiffré.
private def with_vault(&)
  with_dir do |dir|
    path = File.join(dir, "initech", Beryl::Config::EnvFile::VAULT_FILENAME)
    File.write(path, UNSORTED)
    reader, writer = Beryl::CLI::Env.read_file, Beryl::CLI::Env.write_file
    Beryl::CLI::Env.read_file = ->(p : String) { File.read(p) }
    Beryl::CLI::Env.write_file = ->(p : String, text : String) { File.write(p, text); nil }
    begin
      yield dir, path
    ensure
      Beryl::CLI::Env.read_file = reader
      Beryl::CLI::Env.write_file = writer
    end
  end
end

describe "--apply obligatoire" do
  it "bake-seed : image écrite seulement avec --apply" do
    with_dir do |dir|
      pubkey = File.join(dir, "cle.pub")
      File.write(pubkey, "ssh-ed25519 AAAA x@example.net\n")
      image = File.join(dir, "out", "seed.img")
      args = ["--pubkey=#{pubkey}", "--output=#{image}"]
      Beryl::CLI::BakeSeed.run(args).should eq(0)
      Dir.exists?(File.dirname(image)).should be_false
      Beryl::CLI::BakeSeed.run(args + ["--apply"]).should eq(0)
      File.exists?(image).should be_true
    end
  end

  it "env edit : ni éditeur, ni coffre créé" do
    with_dir do |dir|
      vault = File.join(dir, "initech", Beryl::Config::EnvFile::VAULT_FILENAME)
      Beryl::CLI::Env.run(dir, ["edit", "initech"]).should eq(1) # absent, sans --create
      Beryl::CLI::Env.run(dir, ["edit", "--create", "initech"]).should eq(0)
      File.exists?(vault).should be_false
    end
  end

  it "env fmt : code 3 sans écrire ; --apply trie ; puis plus rien à faire" do
    with_vault do |dir, path|
      Beryl::CLI::Env.run(dir, ["fmt", "initech"]).should eq(Beryl::CLI::Env::EXIT_PENDING)
      File.read(path).should eq(UNSORTED)
      Beryl::CLI::Env.run(dir, ["fmt", "initech", "--apply", "--no-commit"]).should eq(0)
      File.read(path).should eq(SORTED)
      Beryl::CLI::Env.run(dir, ["fmt", "initech"]).should eq(0)
    end
  end

  it "env migrate : ni coffre écrit, ni .env.yml purgé" do
    with_dir do |dir|
      yml = File.join(dir, ".env.yml")
      File.write(yml, "initech:\n  ovh:\n    OVH_APPLICATION_KEY: x\n")
      before = File.read(yml)
      Beryl::CLI::Env.run(dir, ["migrate", "--purge-yaml"]).should eq(0)
      File.read(yml).should eq(before)
      File.exists?(File.join(dir, "initech", Beryl::Config::EnvFile::VAULT_FILENAME)).should be_false
    end
  end

  it "env set : s'arrête avant de demander la valeur" do
    with_vault do |dir, path|
      Beryl::CLI::Env.run(dir, ["set", "initech", "ovh", "C"]).should eq(0)
      Beryl::CLI::Env.run(dir, ["set", "initech", "ovh", "A", "--replace"]).should eq(0)
      File.read(path).should eq(UNSORTED)
    end
  end

  it "env unset : variable retirée seulement avec --apply" do
    with_vault do |dir, path|
      Beryl::CLI::Env.run(dir, ["unset", "initech", "ovh", "B"]).should eq(0)
      File.read(path).should eq(UNSORTED)
      Beryl::CLI::Env.run(dir, ["unset", "initech", "ovh", "B", "--apply", "--no-commit"]).should eq(0)
      File.read(path).should_not contain("B =")
      File.read(path).should contain("A =")
    end
  end

  it "rotate-key : liste les rotations, fiche intacte" do
    with_dir do |dir|
      domain = File.join(dir, "initech", "initech.example")
      Dir.mkdir_p(domain)
      File.write(File.join(dir, "initech", "initech.example.domain.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
      path = File.join(domain, "web1.host.yml")
      File.write(path, "freebsd:\n  users:\n    - name: deploy\n      ssh_keys:\n        - [old.pub, new.pub]\n")
      %w[old new].each { |n| File.write(File.join(dir, "#{n}.pub"), "ssh-ed25519 AAAA#{n} #{n}\n") }
      before = File.read(path)
      Beryl::CLI::RotateKey.run(dir, ["web1.initech.example"], ssh_dir: dir).should eq(0)
      File.read(path).should eq(before)
      Beryl::CLI::RotateKey.run(dir, ["web1.initech.example", "--oops"]).should eq(Beryl::CLI::RotateKey::EXIT_USAGE)
    end
  end
end
