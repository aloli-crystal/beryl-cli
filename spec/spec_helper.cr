require "spec"
require "../src/beryl"

# Specs en français : les textes (locales/fr.yml) et les dates comparés
# sont ceux d'un utilisateur francophone, quelle que soit la locale du
# poste ou de la CI. Messages et dates seulement : pas de LC_ALL, qui
# changerait aussi l'ordre de `sort` dans les scripts essayés par les
# specs (attendu en ordre C, celui des serveurs).
ENV.delete("LC_ALL")
ENV["LC_COLLATE"] = "C"
ENV["LC_MESSAGES"] = "fr_FR.UTF-8"
ENV["LC_TIME"] = "fr_FR.UTF-8"

# Les commandes posent `Beryl.log_host` (préfixe des journaux) sans toujours
# le remettre à zéro : sans ceci, une spec héritait du serveur de la
# précédente, selon l'ordre des fichiers (différent sous Linux et FreeBSD :
# CI en échec du 11 au 12 déc. 2026, invisible sous macOS).
Spec.before_each { Beryl.log_host = nil }
