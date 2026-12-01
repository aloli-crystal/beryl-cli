require "base64"
require "ssh"

module Beryl::Apply
  # Abstraction de l'exécution de commandes distantes pour les
  # primitives. Découple la logique d'idempotence du transport SSH
  # réel, ce qui permet de tester les primitives sans serveur via un
  # `FakeShell` (même esprit que `FakeOvhTransport` côté providers).
  #
  # Les primitives ne connaissent que cette interface : `exec` (lecture
  # d'état + action) et `write_file`. La signature de retour est
  # `SSH::Result` pour rester homogène avec le shard `ssh`.
  abstract class Shell
    abstract def exec(command : String, raise_on_error : Bool = true) : SSH::Result
    abstract def write_file(remote_path : String, content : String, mode : String? = nil) : Nil

    # Libère la session (shell persistant) ; sans effet sinon.
    def close : Nil
    end
  end

  # Ligne `sh -c …` qui exécute `script` (sh POSIX) quel que soit le shell de
  # connexion distant. Un script d'UNE ligne est simplement cité ; un script
  # multi-ligne voyage en base64 : csh (shell de connexion d'`admin` et des
  # anciens root FreeBSD) refuse un retour à la ligne entre apostrophes
  # (« Unmatched ' », « Illegal variable name », « esac: Command not found »,
  # qwerty, 14 oct. 2026). Le script décodé est passé en ARGUMENT de `sh -c`,
  # pas par un pipe : une commande du script qui lit stdin avalerait la suite.
  # Décodage impossible (ni `b64decode`, base FreeBSD, ni `base64`) → code
  # `DECODE_FAILED` + message, jamais un script vide joué en silence.
  def self.sh_line(script : String) : String
    return "sh -c #{Process.quote(script)}" unless multi_line?(script)
    decoder = "p=#{Base64.strict_encode(script)}; " \
              "s=$(printf %s \"$p\" | b64decode -r 2>/dev/null || printf %s \"$p\" | base64 -d 2>/dev/null); " \
              "[ -n \"$s\" ] || { echo \"beryl : decodage du script impossible (b64decode/base64)\" >&2; exit #{DECODE_FAILED}; }; " \
              "exec sh -c \"$s\""
    "sh -c #{Process.quote(decoder)}"
  end

  # Code de sortie de `sh_line` quand le script n'a pas pu être décodé.
  DECODE_FAILED = 125

  # Écriture ATOMIQUE d'un fichier distant : le contenu va dans un fichier
  # voisin `<chemin>.beryl-new` (même dossier, donc même système de
  # fichiers), mis en place par `mv` (rename(2)) — un lecteur voit l'ancien
  # fichier ou le nouveau, jamais un fichier à moitié écrit ; une écriture
  # qui échoue laisse l'ancien intact. Un lien symbolique est suivi : sa
  # cible est remplacée, pas le lien.
  ATOMIC_SUFFIX = ".beryl-new"

  # Script sh : `install -m <mode>` de `tmp` vers le fichier voisin, puis
  # `mv`. Propriétaire : celui qui l'exécute (root), comme `install`.
  def self.atomic_install_script(tmp : String, path : String, mode : String) : String
    "d=#{Process.quote(path)}; [ -L \"$d\" ] && d=$(realpath \"$d\"); n=\"$d#{ATOMIC_SUFFIX}\"; " \
    "install -m #{Process.quote(mode)} #{Process.quote(tmp)} \"$n\" && mv -f \"$n\" \"$d\" || { rm -f \"$n\"; exit 1; }"
  end

  def self.multi_line?(text : String) : Bool
    text.includes?('\n') || text.includes?('\r')
  end

  # Implémentation réelle : délègue à une `SSH::Connection`. La ligne envoyée
  # est d'abord lue par le shell de CONNEXION du compte distant (csh, sh, bash,
  # zsh… : choix libre, AUCUN n'est un prérequis). Toute commande, même d'une
  # ligne, passe donc par `Apply.sh_line` : elle est toujours interprétée par
  # sh POSIX (`2>/dev/null`, `$(…)`, `case`…), jamais avec la syntaxe du shell
  # de connexion (sous csh, `2>&1` créerait un fichier `1`).
  class SshShell < Shell
    def initialize(@conn : SSH::Connection)
    end

    def exec(command : String, raise_on_error : Bool = true) : SSH::Result
      @conn.exec(Apply.sh_line(command), raise_on_error: raise_on_error)
    end

    # Atomique (cf. `ATOMIC_SUFFIX`) : le fichier voisin part d'une copie de
    # l'existant (`cp -p` : propriétaire et droits gardés, comme l'ancien
    # `cat >` sur place), reçoit le contenu, puis remplace l'original.
    def write_file(remote_path : String, content : String, mode : String? = nil) : Nil
      q = Process.quote(remote_path)
      target = exec("[ -L #{q} ] && realpath #{q} || printf '%s' #{q}").stdout.strip
      target = remote_path if target.empty?
      fresh = "#{target}#{Apply::ATOMIC_SUFFIX}"
      exec("[ ! -e #{Process.quote(target)} ] || cp -p #{Process.quote(target)} #{Process.quote(fresh)}")
      begin
        @conn.write_file(fresh, content, mode: mode)
        exec("mv -f #{Process.quote(fresh)} #{Process.quote(target)}")
      rescue ex
        exec("rm -f #{Process.quote(fresh)}", raise_on_error: false)
        raise ex
      end
    end
  end

  # Décorateur d'escalade : enrobe un `Shell` pour exécuter chaque commande
  # via `sudo` (NOPASSWD attendu). Utilisé quand beryl se connecte comme un
  # user sudo-capable plutôt que root (root SSH coupé sur les hôtes durcis).
  # Les écritures passent par un temp possédé par le user puis un `sudo
  # install` (root) dans un fichier voisin mis en place par `mv` (atomique,
  # cf. `ATOMIC_SUFFIX`) — l'écriture SFTP directe ne pouvant pas escalader.
  class SudoShell < Shell
    def initialize(@inner : Shell)
    end

    def exec(command : String, raise_on_error : Bool = true) : SSH::Result
      @inner.exec("sudo #{Apply.sh_line(command)}", raise_on_error: raise_on_error)
    end

    def write_file(remote_path : String, content : String, mode : String? = nil) : Nil
      tmp = @inner.exec("mktemp").stdout.strip
      begin
        @inner.write_file(tmp, content)
        exec(Apply.atomic_install_script(tmp, remote_path, mode || "0644"))
      ensure
        @inner.exec("rm -f #{Process.quote(tmp)}", raise_on_error: false)
      end
    end
  end
end
