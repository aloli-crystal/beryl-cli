require "file_utils"

# Configuration jetable pour éprouver une commande d'hébergeur de bout en
# bout : société `initech`, domaine `initech.example`, un hôte `srv1` dont
# la fiche est `fiche`. `HOME` pointe sur un dossier jetable pendant le
# bloc : la commande ne touche jamais au `known_hosts` réel.
def with_command_config(fiche : String, &)
  root = File.join(Dir.tempdir, "beryl-command-spec-#{Random::Secure.hex(6)}")
  dom = File.join(root, "initech", "initech.example")
  Dir.mkdir_p(dom)
  File.write(File.join(root, "initech", "initech.example.yml"), "ssh_keys:\n  - ssh-ed25519 AAAA admin@initech.example\n")
  File.write(File.join(dom, "srv1.host.yml"), fiche)
  home = ENV["HOME"]?
  ENV["HOME"] = File.join(root, "home")
  begin
    yield root
  ensure
    home ? (ENV["HOME"] = home) : ENV.delete("HOME")
    FileUtils.rm_rf(root)
  end
end
