require "../spec_helper"
require "../../src/beryl/i18n"

# Garde-fous du chantier i18n (adoc/i18n-messages-architecture.adoc) : les
# textes de beryl vivent dans src/beryl/locales/*.yml, pas dans le code.

private SRC         = File.expand_path("../../src", __DIR__)
private LOCALES     = File.join(SRC, "beryl", "locales")
private PLURALS     = {"one", "other"}
private PLACEHOLDER = /%\{(\w+)\}/

# Lignes de code qui affichent encore un texte écrit en dur. Le plafond ne
# doit JAMAIS monter : un nouveau texte s'écrit dans locales/fr.yml. Quand
# un fichier est migré, baissez-le au « reste N » qu'affiche cette spec.
# Ligne sans texte à traduire (gabarit, erreur interne) : commentaire
# `# i18n: <raison>` en fin de ligne, ignorée ici.
private HARD_CODED_CEILING = 984
private HARD_CODED_LINE    = /(STDERR\.puts|\bputs|\bprint|\bp\.on|raise [A-Za-z:]+\.new)\b.*"/

# Deuxième filet : tout texte français entre guillemets ou dans un bloc,
# quelle que soit la façon dont il sera affiché (message rangé dans une
# liste, commentaire écrit dans une fiche…). Reconnu à ses accents, ou à un
# mot courant. Même règle : le plafond ne monte jamais. `# i18n:` n'en
# dispense PAS : un gabarit n'a pas de texte.
private FRENCH_CEILING = 1993
private FRENCH_WORDS   = /".*\b(attendue?s?|aucune?|avec|dans|depuis|est|introuvable|invalide|manque|pas|pour|sans|sur|une)\b.*"/

private def source_files : Array(String)
  Dir.glob(File.join(SRC, "**", "*.cr")).sort
end

# Ligne de commentaire (`#{…}` en tête de ligne, dans un bloc, n'en est pas un).
private def comment?(line : String) : Bool
  line.lstrip.starts_with?('#') && !line.lstrip.starts_with?("\#{")
end

# Clés appelées dans le code : `I18n.t("…")` écrites en toutes lettres.
private def used_keys : Set(String)
  keys = Set(String).new
  source_files.each do |f|
    File.read_lines(f).reject { |l| comment?(l) }.each do |l|
      l.scan(/I18n\.t\(\s*"([^"]+)"/) { |m| keys << m[1] }
    end
  end
  keys
end

private def hard_coded_lines : Int32
  source_files.sum do |f|
    File.read_lines(f).count do |l|
      !comment?(l) && !l.includes?("I18n.t(") && !l.includes?("# i18n:") && HARD_CODED_LINE.matches?(l)
    end
  end
end

# Dans un bloc (`<<-YAML`…), une ligne en `#` est du texte écrit quelque part,
# pas un commentaire du code : elle compte.
private def french_lines : Array(String)
  source_files.flat_map do |f|
    found = [] of String
    block = nil
    File.read_lines(f).each.with_index(1) do |line, number|
      if block
        block = nil if line.lstrip.starts_with?(block)
      elsif comment?(line)
        next
      end
      code = block ? line : line.sub(/\s# .*\z/, "")
      found << "#{Path[f].relative_to(SRC)}:#{number}" if !code.ascii_only? || FRENCH_WORDS.matches?(code)
      block ||= line[/<<-'?([A-Z_]+)/, 1]?
    end
    found
  end
end

# Clé d'appel d'une entrée à plat (`x.one` → `x`).
private def call_key(flat : String) : String
  last = flat.rpartition('.')
  PLURALS.includes?(last[2]) ? last[0] : flat
end

private def unsorted_paths(node : YAML::Any, path = "") : Array(String)
  bad = [] of String
  if h = node.as_h?
    keys = h.keys.map(&.as_s)
    bad << (path.empty? ? "(racine)" : path) unless keys == keys.sort
    h.each { |k, v| bad.concat(unsorted_paths(v, path.empty? ? k.as_s : "#{path}.#{k.as_s}")) }
  end
  bad
end

describe "locales (garde-fous i18n)" do
  fr = Beryl::I18n.catalog("fr")

  it "un fichier par langue de SOURCES, clés triées à chaque niveau" do
    Dir.children(LOCALES).select(&.ends_with?(".yml")).map(&.rchop(".yml")).sort
      .should eq Beryl::I18n::SOURCES.keys.sort
    Beryl::I18n::SOURCES.each do |lang, text|
      unsorted_paths(YAML.parse(text)).should eq([] of String), "#{lang}.yml : clés à trier"
    end
  end

  it "toute clé appelée dans le code existe dans fr.yml" do
    missing = used_keys.reject { |k| fr.has_key?(k) || fr.has_key?("#{k}.other") }
    missing.sort.should eq([] of String), "absentes de fr.yml : #{missing.sort.join(", ")}"
  end

  it "aucune clé de fr.yml n'est orpheline" do
    orphans = fr.keys.map { |k| call_key(k) }.uniq.reject { |k| used_keys.includes?(k) }
    orphans.sort.should eq([] of String), "jamais appelées : #{orphans.sort.join(", ")}"
  end

  it "pluriels complets : one ET other" do
    fr.keys.select { |k| PLURALS.includes?(k.rpartition('.')[2]) }.each do |k|
      base = call_key(k)
      PLURALS.each { |form| fr.has_key?("#{base}.#{form}").should be_true, "#{base}.#{form} absente" }
    end
  end

  it "autres langues : clés de fr.yml seulement, mêmes paramètres ; complètes si proposées" do
    Beryl::I18n::SOURCES.keys.reject(&.==(Beryl::I18n::REFERENCE)).each do |lang|
      other = Beryl::I18n.catalog(lang)
      (other.keys - fr.keys).should eq([] of String), "#{lang}.yml : clés inconnues de fr.yml"
      other.each do |k, v|
        v.scan(PLACEHOLDER).map(&.[1]).sort.should eq(fr[k].scan(PLACEHOLDER).map(&.[1]).sort),
          "#{lang}.yml : #{k} n'a pas les paramètres de fr.yml"
      end
      if Beryl::I18n::ACTIVE_LANGUAGES.includes?(lang)
        (fr.keys - other.keys).should eq([] of String), "#{lang} proposé mais incomplet"
      end
    end
  end

  it "textes en dur : jamais plus que le plafond" do
    n = hard_coded_lines
    n.should be <= HARD_CODED_CEILING
    puts "\n  textes en dur : reste #{n} (plafond #{HARD_CODED_CEILING})" if n < HARD_CODED_CEILING
  end

  it "textes français dans le code, quel que soit leur usage : jamais plus que le plafond" do
    n = french_lines.size
    n.should be <= FRENCH_CEILING
    puts "\n  textes français en dur : reste #{n} (plafond #{FRENCH_CEILING})" if n < FRENCH_CEILING
  end

  it "machines virtuelles : aucun texte français dans le code" do
    french_lines.select(&.matches?(/(vm_\w+|\/vm|bootstrap_vm|freebsd_vm_disk)\.cr:/)).should eq([] of String)
  end
end
