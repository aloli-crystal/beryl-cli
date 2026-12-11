require "../primitive"
require "../../dns_zone"
require "../../i18n"

module Beryl::Apply
  # Primitive `dns-record` : pose les valeurs d'UN rrset (nom, type) chez le
  # fournisseur de la zone (`dns_provider` du domaine), avec les identifiants
  # du coffre de la société — comme `beryl dns record`, mais depuis une
  # recette : le nom d'un service vit avec la recette qui le sert.
  #
  #     - dns-record:
  #         name: connect.example.net     # nom complet, dans une zone de la société
  #         type: A                       # A, AAAA, CAA, CNAME, MX, NS, SRV, TXT
  #         target: "{{ public_ip }}"     # vide → étape sautée (ex. pas d'IPv6)
  #
  #     - dns-record:
  #         name: example.net
  #         type: MX
  #         target: ["10 mx1.example.net", "20 mx2.example.net"]
  #         keep_others: true             # ajoute sans retirer les autres valeurs
  #
  #     - dns-record: { name: old.example.net, type: A, target: 192.0.2.7, state: absent }
  #
  # `target` : une valeur ou une liste. Par défaut, le rrset prend EXACTEMENT
  # ces valeurs ; `keep_others: true` les ajoute aux valeurs en place ;
  # `state: absent` les retire. Exécutée sur le POSTE (appel d'API), pas sur
  # l'hôte. Idempotente (rien n'est écrit si le rrset est déjà juste) ; la
  # zone est rafraîchie. Une erreur de l'API (zone absente du compte,
  # identifiants refusés, réseau) fait échouer l'étape, pas tout le sync.
  class DnsRecord < Primitive
    TYPES = Beryl::DnsZone::TYPES

    def name : String
      "dns-record"
    end

    def apply(shell : Shell, params : Hash(String, YAML::Any), dry_run : Bool, context : Context) : StepResult
      fqdn = required_string(params, "name").strip.downcase.rchop('.')
      type = required_string(params, "type").strip.upcase
      values = string_array(params, "target").map(&.strip).reject(&.empty?)
      return StepResult.skipped(I18n.t("apply.dns_record.empty_target", type: type, fqdn: fqdn)) if values.empty?
      raise PrimitiveError.new(I18n.t("apply.dns_record.unsupported_type", type: type, types: TYPES.join(", "))) unless TYPES.includes?(type)
      mode = self.class.mode(string(params, "state"), bool(params, "keep_others"))
      hook = context.dns || raise PrimitiveError.new(I18n.t("apply.dns_record.no_hook"))
      changed, message = begin
        hook.call(fqdn, type, values, mode, dry_run)
      rescue ex : PrimitiveError
        raise ex
      rescue ex
        # Erreur de l'API du fournisseur (OvhApi::NotFound sur une zone
        # absente du compte…) : l'étape échoue, le sync continue ses étapes
        # reportées au lieu de s'interrompre en « erreur inattendue ».
        raise PrimitiveError.new(I18n.t("apply.dns_record.api_error", type: type, fqdn: fqdn, class: ex.class, message: ex.message))
      end
      changed ? StepResult.applied(message) : StepResult.skipped(message)
    end

    # Mode du rrset selon `state` (`present` par défaut, `absent`) et
    # `keep_others`. Lève `PrimitiveError` sur un `state` inconnu. Pur.
    def self.mode(state : String?, keep_others : Bool) : Beryl::DnsZone::Mode
      case state.try(&.strip) || "present"
      when "present" then keep_others ? Beryl::DnsZone::Mode::Add : Beryl::DnsZone::Mode::Set
      when "absent"  then Beryl::DnsZone::Mode::Delete
      else
        raise PrimitiveError.new(I18n.t("apply.dns_record.bad_state", state: state))
      end
    end
  end

  Primitive.register(DnsRecord.new)
end
