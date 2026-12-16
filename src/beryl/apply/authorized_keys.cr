require "./shell"
require "../unlock_gate"

module Beryl::Apply
  # `~<user>/.ssh/authorized_keys` RASSEMBLÉ le temps d'un passage : plusieurs
  # auteurs écrivent dans le même fichier (la phase `users` par
  # `user-update-keys`, des recettes par `authorized-keys-lines` : clés des
  # serveurs de sauvegarde, de la CI…). Chacun dépose sa part ici ; le
  # fichier voulu est assemblé, comparé au fichier réel et installé UNE fois,
  # en fin de passage (`AuthorizedKeys.finalize`). Un passage interrompu
  # n'installe rien : jamais de fichier intermédiaire (clés d'une recette
  # retirées par `users` avant d'être remises par la recette).
  class AuthorizedKeysStage
    # Part d'un compte : `exact` = union des ensembles exacts de
    # `user-update-keys` (nil : aucun dans ce passage, les lignes réelles
    # sont gardées) ; `managed` = lignes à préfixe des recettes.
    class Entry
      getter user : String
      getter home : String
      property exact : Array(String)? = nil
      getter managed = [] of Tuple(String, Array(String))

      def initialize(@user : String, @home : String)
      end
    end

    getter entries = {} of String => Entry

    def entry(user : String, home : String) : Entry
      @entries[user] ||= Entry.new(user, home)
    end

    def empty? : Bool
      @entries.empty?
    end
  end

  module AuthorizedKeys
    extend self

    # Type de clé reconnu dans une ligne (après d'éventuelles options).
    KEY_TYPE = /\A(ssh-(rsa|dss|ed25519|mldsa44-ed25519)|ecdsa-sha2-[\w-]+|sk-(ssh-ed25519|ecdsa-sha2-[\w-]+)@openssh\.com)\z/

    # Identité d'une clé = "type blob", options et commentaire ignorés. nil
    # si la ligne n'est pas une clé.
    def key_id(line : String) : String?
      tokens = line.strip.split(/\s+/)
      idx = tokens.index { |t| t.matches?(KEY_TYPE) }
      return unless idx
      blob = tokens[idx + 1]?
      return unless blob
      "#{tokens[idx]} #{blob}"
    end

    # Contenu voulu. Base : l'ensemble exact (dédoublonné par clé, première
    # ligne gardée) s'il y en a un, sinon les lignes réelles. Puis, pour
    # chaque part à préfixe, dans l'ordre : lignes commençant par ce préfixe
    # retirées, `<préfixe><clé>` ajoutées. Pur.
    def assemble(current : String, exact : Array(String)?, managed : Array(Tuple(String, Array(String)))) : String
      lines =
        if exact
          seen = Set(String).new
          exact.compact_map do |l|
            id = key_id(l)
            next unless id && seen.add?(id)
            l.strip
          end
        else
          current.lines.map(&.rstrip).reject(&.strip.empty?)
        end
      managed.each do |prefix, keys|
        lines.reject!(&.starts_with?(prefix))
        keys.each { |k| lines << "#{prefix}#{k.strip}" unless k.strip.empty? }
      end
      lines = lines.uniq
      lines.empty? ? "" : lines.join("\n") + "\n"
    end

    # Libellé d'une ligne pour le journal : commentaire, sinon fin du blob ;
    # « (avec options) » si la ligne en porte.
    def label(line : String) : String
      tokens = line.strip.split(/\s+/)
      idx = tokens.index { |t| t.matches?(KEY_TYPE) } || 0
      comment = tokens[(idx + 2)..]?.try(&.join(" ")).presence
      id = key_id(line) || line
      text = comment || "…#{id[-12..]? || id}"
      idx > 0 ? "#{text} (avec options)" : text
    end

    # Installe (ou, en dry-run, décrit) le fichier assemblé d'un compte.
    # Refus si une clé de connexion de beryl présente disparaîtrait.
    def finalize_entry(shell : Shell, entry : AuthorizedKeysStage::Entry, dry_run : Bool, context : Context) : StepResult
      path = "#{entry.home}/.ssh/authorized_keys"
      current = shell.exec("cat #{Process.quote(path)} 2>/dev/null", raise_on_error: false).stdout
      wanted = assemble(current, entry.exact, entry.managed)

      current_ids = current.lines.compact_map { |l| key_id(l) }.to_set
      wanted_ids = wanted.lines.compact_map { |l| key_id(l) }.to_set
      endangered = context.protected_keys.compact_map { |k| key_id(k) }.select { |id| current_ids.includes?(id) && !wanted_ids.includes?(id) }
      unless endangered.empty?
        return StepResult.failed("#{entry.user} : refus de retirer la clé SSH que beryl utilise pour se connecter — " \
                                 "gardez-la dans `ssh_keys` ou changez `identity_file` avant de la retirer. Rien n'est installé.")
      end

      mirror = "#{Beryl::UnlockGate::KEYS_DIR}/#{entry.user}"
      mirror_stale = context.mirror &&
                     shell.exec("test -d #{Beryl::UnlockGate::KEYS_DIR}", raise_on_error: false).success? &&
                     shell.exec("cat #{Process.quote(mirror)} 2>/dev/null", raise_on_error: false).stdout != wanted

      old_lines = current.lines.map(&.strip).reject(&.empty?)
      new_lines = wanted.lines.map(&.strip)
      added = new_lines - old_lines
      removed = old_lines - new_lines
      if added.empty? && removed.empty?
        return StepResult.skipped("#{entry.user} : #{new_lines.size} ligne(s), déjà à jour") unless mirror_stale
        return StepResult.applied("#{mirror} à resynchroniser (dry-run)") if dry_run
        write_mirror(shell, mirror, wanted)
        return StepResult.applied("#{mirror} resynchronisé")
      end

      msg = "#{entry.user} : +#{added.size} / -#{removed.size} ligne(s)"
      msg += " (ajoutées : #{added.map { |l| label(l) }.join(", ")})" unless added.empty?
      msg += " (retirées : #{removed.map { |l| label(l) }.join(", ")})" unless removed.empty?
      return StepResult.applied("#{msg} (dry-run)") if dry_run

      ssh_dir = Process.quote("#{entry.home}/.ssh")
      shell.exec("mkdir -p #{ssh_dir} && chmod 700 #{ssh_dir} && chown #{Process.quote(entry.user)} #{ssh_dir}")
      shell.write_file(path, wanted, mode: "0600")
      shell.exec("chown #{Process.quote(entry.user)} #{Process.quote(path)}")
      write_mirror(shell, mirror, wanted) if mirror_stale
      StepResult.applied(msg)
    end

    # Copie lisible par sshd avant le déverrouillage (/home chiffré) : root,
    # 0644 (sshd refuse un fichier modifiable par un autre compte).
    def write_mirror(shell : Shell, path : String, content : String) : Nil
      shell.write_file(path, content, mode: "0644")
      shell.exec("chown root:wheel #{Process.quote(path)}")
    end

    # Dossier personnel du compte ; vide s'il n'existe pas.
    def home_dir(shell : Shell, user : String) : String
      shell.exec("getent passwd #{Process.quote(user)} | cut -d: -f6", raise_on_error: false).stdout.strip
    end
  end
end
