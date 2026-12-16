require "./vm_add"
require "./vm_resize"
require "../i18n"

# `beryl vm <action>` : actions propres aux machines virtuelles. Le reste
# (bootstrap, sync, ssh-config…) vaut pour une VM comme pour tout serveur.
module Beryl::CLI::Vm
  EXIT_OK    = 0
  EXIT_USAGE = 1

  def self.run(config_root : String, args : Array(String)) : Int32
    case action = args.first?
    when "add"    then Beryl::CLI::VmAdd.run(config_root, args[1..])
    when "resize" then Beryl::CLI::VmResize.run(config_root, args[1..])
    when "-h", "--help", "help"
      puts I18n.t("vm.usage")
      EXIT_OK
    else
      STDERR.puts I18n.t("vm.unknown_action", action: action) if action
      STDERR.puts I18n.t("vm.usage")
      EXIT_USAGE
    end
  end
end
