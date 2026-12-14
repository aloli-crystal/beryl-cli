require "yaml"

module Beryl::Config
  # Range l'inventaire d'une fiche à l'ancien emplacement (`ovh.ipv4`,
  # `ovh.commercial_name`, `ovh.price_eur`…) dans le bloc neutre
  # `inventory:`. Travaille sur le TEXTE, ligne à ligne : les commentaires
  # de la fiche restent. Appelé par `Fmt.write` et `beryl fmt` pour toute
  # fiche d'hôte.
  #
  # Une valeur déjà présente dans `inventory:` prime : la ligne de
  # l'ancien emplacement est alors seulement retirée.
  module InventoryMigration
    # Blocs d'hébergeur qui ont pu porter l'inventaire.
    PROVIDER_BLOCKS = %w[cherry dedibox hetzner latitude leaseweb ovh phoenixnap scaleway vultr]

    # Nom à l'ancien emplacement → champ d'`inventory:`.
    LEGACY_FIELDS = {
      "commercial_name" => "commercial_range",
      "datacenter"      => "datacenter",
      "ipv4"            => "ipv4",
      "ipv6"            => "ipv6",
      "ipv6_block"      => "ipv6_block",
      "ipv6_gateway"    => "ipv6_gateway",
      "price_eur"       => "price",
      "rack"            => "rack",
    }

    LEGACY_LINE = /\A  (#{LEGACY_FIELDS.keys.join('|')}):[ \t]*(.*)\z/
    TOP_KEY     = /\A([A-Za-z_][\w-]*):/

    # Le texte migré ; inchangé s'il n'y a rien à ranger.
    def self.migrate(text : String) : String
      lines = text.split('\n')
      moved = [] of {String, String} # {champ d'inventory, valeur brute}
      kept = [] of String
      block = nil
      lines.each do |line|
        block = top_key(line) || (line.empty? || line.starts_with?(' ') || line.starts_with?('#') ? block : nil)
        if block && PROVIDER_BLOCKS.includes?(block) && (m = line.match(LEGACY_LINE))
          moved << {LEGACY_FIELDS[m[1]], m[2]}
        else
          kept << line
        end
      end
      return text if moved.empty?
      kept = drop_empty_blocks(kept)
      present = inventory_fields(kept)
      added = moved.reject { |field, _| present.includes?(field) }.flat_map { |field, raw| inventory_lines(field, raw) }
      insert_into_inventory(kept, added).join('\n')
    end

    # Vrai si la fiche porte encore de l'inventaire à l'ancien emplacement.
    def self.legacy?(text : String) : Bool
      migrate(text) != text
    end

    private def self.top_key(line : String) : String?
      line.match(TOP_KEY).try(&.[1])
    end

    # `price_eur: 89.99` → `price:` structuré (mensuel, en euros).
    private def self.inventory_lines(field : String, raw : String) : Array(String)
      return ["  #{field}: #{raw}"] unless field == "price"
      value = raw.sub(/\s+#.*\z/, "")
      amount = YAML.parse("v: #{value}\n")["v"].raw.to_s.to_f? rescue nil
      return [] of String unless amount
      ["  price:", "    amount: #{"%.2f" % amount}", "    currency: EUR", "    period_months: 1"]
    end

    # Champs déjà présents dans le bloc `inventory:`.
    private def self.inventory_fields(lines : Array(String)) : Array(String)
      fields = [] of String
      inside = false
      lines.each do |line|
        if key = top_key(line)
          inside = key == "inventory"
        elsif inside && (m = line.match(/\A  ([A-Za-z_]\w*):/))
          fields << m[1]
        end
      end
      fields
    end

    # Ajoute les lignes à la fin du bloc `inventory:`, ou crée le bloc en fin
    # de fiche.
    private def self.insert_into_inventory(lines : Array(String), added : Array(String)) : Array(String)
      return lines if added.empty?
      if start = lines.index { |l| top_key(l) == "inventory" }
        stop = start + 1
        while stop < lines.size && lines[stop].starts_with?(' ')
          stop += 1
        end
        return lines[0...stop] + added + lines[stop..]
      end
      out = lines.dup
      while !out.empty? && out.last.empty?
        out.pop
      end
      out << "" << "inventory:"
      out.concat(added)
      out << ""
    end

    # Retire l'en-tête d'un bloc d'hébergeur que la migration a vidé.
    private def self.drop_empty_blocks(lines : Array(String)) : Array(String)
      lines.each_with_index.reject do |line, i|
        key = top_key(line)
        next false unless key && PROVIDER_BLOCKS.includes?(key) && line.rstrip == "#{key}:"
        following = lines[(i + 1)..].find { |l| !l.empty? && !l.starts_with?('#') }
        following.nil? || !following.starts_with?(' ')
      end.map(&.[0]).to_a
    end
  end
end
