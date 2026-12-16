# Identité age jetable : {clé privée, clé publique}, ou nil si `age-keygen`
# n'est pas installé. Installé mais sortie illisible : erreur, jamais un test
# sauté en silence.
#
# Clé classique (X25519) demandée : age ≥ 1.4 crée par défaut des clés
# post-quantiques (`AGE-SECRET-KEY-PQ-1…`), que le shard `secrets` refuse. Les
# versions plus anciennes ne connaissent pas l'option.
def throwaway_identity : {String, String}?
  return unless Process.find_executable("age-keygen")
  lines = [["-pq=false"], [] of String].each do |args|
    output = IO::Memory.new
    status = Process.run("age-keygen", args, output: output, error: Process::Redirect::Close)
    break output.to_s.lines if status.success?
  end
  identity = lines.try(&.find(&.starts_with?("AGE-SECRET-KEY-1")))
  recipient = lines.try(&.find(&.starts_with?("# public key:")))
  raise "age-keygen : sortie illisible" unless identity && recipient
  {identity.strip, recipient.split(' ', 4).last.strip}
end
