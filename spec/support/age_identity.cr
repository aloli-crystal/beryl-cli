# Identité age jetable : {clé privée, clé publique}, ou nil si `age-keygen`
# n'est pas installé. Installé mais trop ancien (avant 1.3, sans clé
# post-quantique) ou sortie illisible : erreur, jamais un test sauté en
# silence.
def throwaway_identity : {String, String}?
  return unless Process.find_executable("age-keygen")
  pair = Secrets::MasterKey.new_pair
  {pair.identity, pair.recipient}
end
