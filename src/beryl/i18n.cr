require "yaml"

module Beryl
  # Textes affichés par beryl, hors du code : un fichier YAML par langue
  # (`src/beryl/locales/<langue>.yml`), lu À LA COMPILATION et intégré au
  # binaire (aucun fichier à installer à côté de beryl).
  #
  #     Beryl::I18n.t("dns.unknown_subcommand", sub: "ah", list: "alias, host")
  #     Beryl::I18n.t("keys.loaded", count: 3, path: "~/.ssh")   # pluriel
  #
  # Règles d'écriture (vérifiées par spec/beryl/locales_spec.cr) :
  #
  # * clés à points, par commande (`<commande>.<élément>`), triées
  #   alphabétiquement à chaque niveau du YAML ;
  # * clé TOUJOURS écrite en toutes lettres dans l'appel `I18n.t("…")`
  #   (jamais construite : la spec ne la retrouverait pas) ;
  # * paramètres `%{nom}`, les mêmes dans toutes les langues ;
  # * pluriels : sous-clés `one` / `other`, choisies par `count:`.
  #
  # Le français est la langue de RÉFÉRENCE : toute clé existe dans `fr.yml`,
  # c'est là qu'un nouveau texte s'écrit. Une autre langue n'est proposée
  # (`ACTIVE_LANGUAGES`) qu'une fois son fichier COMPLET : jamais d'affichage
  # mélangé (décision du 1er décembre 2026).
  #
  # Les dates suivent la locale de l'utilisateur dès maintenant (`date`).
  module I18n
    REFERENCE = "fr"

    # Langues proposées à l'utilisateur. `en` y entre quand `en.yml` est
    # complet (la spec des garde-fous exige alors les mêmes clés qu'en fr).
    ACTIVE_LANGUAGES = {"fr"}

    # Contenu des fichiers, lu à la compilation.
    SOURCES = {
      "en" => {{ read_file("#{__DIR__}/locales/en.yml") }},
      "fr" => {{ read_file("#{__DIR__}/locales/fr.yml") }},
    }

    @@catalogs = {} of String => Hash(String, String)

    # Catalogue d'une langue, à plat : `"dns.usage.line" => "…"`,
    # pluriels en `"….one"` / `"….other"`.
    def self.catalog(lang : String) : Hash(String, String)
      @@catalogs[lang] ||= flatten(YAML.parse(SOURCES[lang]))
    end

    # Aplatit un YAML de textes en clés à points. Pur.
    def self.flatten(node : YAML::Any, prefix : String = "", into = {} of String => String) : Hash(String, String)
      if h = node.as_h?
        h.each do |k, v|
          flatten(v, prefix.empty? ? k.as_s : "#{prefix}.#{k.as_s}", into)
        end
      elsif !node.raw.nil?
        into[prefix] = node.as_s
      end
      into
    end

    # Langue des messages : celle de l'utilisateur (`LC_ALL`, puis
    # `LC_MESSAGES`, puis `LANG`, la première définie) si elle est
    # proposée ; sinon l'anglais s'il est proposé ; sinon la référence.
    def self.message_language(tag : String = messages_locale) : String
      lang = tag[0, 2].downcase
      return lang if ACTIVE_LANGUAGES.includes?(lang)
      ACTIVE_LANGUAGES.includes?("en") ? "en" : REFERENCE
    end

    # Locale des messages de l'utilisateur, comme setlocale(3). Vide si aucune.
    def self.messages_locale : String
      {"LC_ALL", "LC_MESSAGES", "LANG"}.each do |var|
        v = ENV[var]?
        return v unless v.nil? || v.empty?
      end
      ""
    end

    # Texte de `key` dans la langue des messages, paramètres interpolés.
    # Clé absente de la langue : texte français. Absente partout (erreur de
    # programmation, que la spec des garde-fous attrape) : `[key]`, jamais
    # d'exception au milieu d'une commande.
    def self.t(key : String, **params) : String
      strings = {} of String => String
      params.each { |k, v| strings[k.to_s] = v.to_s }
      lang = message_language
      render(catalog(lang), key, lang, strings) ||
        render(catalog(REFERENCE), key, REFERENCE, strings) ||
        "[#{key}]"
    end

    # Texte de `key` dans un catalogue, ou nil s'il n'y est pas. Pur.
    def self.render(entries : Hash(String, String), key : String, lang : String,
                    params : Hash(String, String)) : String?
      template = entries[key]?
      if template.nil? && (count = params["count"]?.try(&.to_i64?))
        template = entries["#{key}.#{plural_form(lang, count)}"]? || entries["#{key}.other"]?
      end
      template.try { |tpl| interpolate(tpl, params) }
    end

    # Forme du pluriel : `one` ou `other`. Français : 0 et 1 au singulier ;
    # anglais (et défaut) : 1 seulement.
    def self.plural_form(lang : String, count : Int64) : String
      singular = lang == "fr" ? count.abs < 2 : count.abs == 1
      singular ? "one" : "other"
    end

    # Remplace les `%{nom}` connus ; un nom inconnu reste tel quel. Pur.
    def self.interpolate(template : String, params : Hash(String, String)) : String
      template.gsub(/%\{(\w+)\}/) { |whole| params[$1]? || whole }
    end

    # Formats de date par langue (préfixe de la locale, le plus long
    # d'abord). Locale inconnue, `C` ou `POSIX` : AAAA-MM-JJ (ISO 8601).
    DATE_FORMATS = {
      "en_US" => "%m/%d/%Y",
      "de"    => "%d.%m.%Y",
      "en"    => "%d/%m/%Y",
      "es"    => "%d/%m/%Y",
      "fr"    => "%d/%m/%Y",
      "it"    => "%d/%m/%Y",
      "pt"    => "%d/%m/%Y",
    }

    # Locale des dates de l'utilisateur : `LC_ALL`, puis `LC_TIME`, puis
    # `LANG` (la première définie), comme setlocale(3). Vide si aucune.
    def self.time_locale : String
      {"LC_ALL", "LC_TIME", "LANG"}.each do |var|
        v = ENV[var]?
        return v unless v.nil? || v.empty?
      end
      ""
    end

    # Date `AAAA-MM-JJ` (format des API, ex. OVH) écrite au format de la
    # langue de l'utilisateur (`fr_FR` → 18/12/2026, `en_US` →
    # 12/18/2026). `nil` → "?" ; texte qui n'est pas une date : rendu tel
    # quel. Les comparaisons de dates se font AVANT, sur le format ISO.
    def self.date(iso : String?, tag : String = time_locale) : String
      return "?" unless iso
      time = Time.parse(iso, "%F", Time::Location::UTC) rescue return iso
      prefix = DATE_FORMATS.keys.sort_by { |k| -k.size }.find { |k| tag.starts_with?(k) }
      time.to_s(prefix ? DATE_FORMATS[prefix] : "%F")
    end
  end
end
