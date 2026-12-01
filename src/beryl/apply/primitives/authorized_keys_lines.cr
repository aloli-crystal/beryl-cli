require "../primitive"
require "../authorized_keys"

module Beryl::Apply
  # Primitive `authorized-keys-lines` : lignes d'une recette dans
  # `~<user>/.ssh/authorized_keys`, reconnues à leur préfixe d'options
  # (`from="…",restrict `). Les lignes de ce préfixe sont EXACTEMENT celles
  # de `keys` (une par clé) ; les autres lignes du fichier ne sont pas
  # touchées. `keys` vide : les lignes du préfixe sont retirées.
  #
  #     - authorized-keys-lines:
  #         user: deploy
  #         prefix: 'from="192.168.42.0/24",restrict '
  #         keys: "{{ pull_keys }}"     # une clé par ligne, ou une liste
  #
  # Dans `beryl sync`, la part est déposée et le fichier assemblé avec celle
  # de la phase `users` est installé une fois, en fin de passage (cf.
  # `AuthorizedKeysStage`) : jamais de fichier intermédiaire. Hors passage :
  # écriture immédiate.
  class AuthorizedKeysLines < Primitive
    def name : String
      "authorized-keys-lines"
    end

    # Portable : FreeBSD et Linux.
    def systems : Array(String)
      [FREEBSD, LINUX]
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      user = required_string(params, "user")
      prefix = required_string(params, "prefix")
      if prefix.strip.empty?
        return StepResult.failed("`prefix` vide : les lignes de la recette ne seraient pas reconnaissables")
      end
      keys = string_array(params, "keys").flat_map(&.lines).map(&.strip).reject(&.empty?)

      home = AuthorizedKeys.home_dir(shell, user)
      return StepResult.skipped("user #{user} absent (créez-le avec user-create)") if home.empty?

      if stage = context.staging
        stage.entry(user, home).managed << {prefix, keys}
        return StepResult.skipped("#{user} : #{keys.size} ligne(s) « #{prefix.strip} » préparée(s), installées en fin de passage")
      end

      entry = AuthorizedKeysStage::Entry.new(user, home)
      entry.managed << {prefix, keys}
      AuthorizedKeys.finalize_entry(shell, entry, dry_run, context)
    end
  end

  Primitive.register(AuthorizedKeysLines.new)
end
