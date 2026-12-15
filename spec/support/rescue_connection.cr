require "ssh"
require "../../src/beryl/cli/scan"

# Rescue simulé, sans ssh. `system` : réponse à SYSTEM_DISKS_COMMAND ;
# `disks` : sortie de `lsblk -b -d` (NAME SIZE MODEL ROTA TRAN).
class RescueConnection < SSH::Connection
  PARENTS = {
    "/dev/disk/by-id/rescue" => "sdb disk\n",
    "/dev/sda"               => "sda disk\n",
    "/dev/sdb"               => "sdb disk\n",
    "/dev/sdb1"              => "sdb1 part\nsdb disk\n",
  }

  def initialize(@system : String, @disks : String = "")
    super("192.0.2.1")
  end

  def exec(command : String, stdin : String? = nil, raise_on_error : Bool = true) : SSH::Result
    answer = case command
             when Beryl::CLI::Scan::SYSTEM_DISKS_COMMAND then @system
             when "uname -s"                             then "Linux\n"
             when .starts_with?("lsblk -b -d")           then @disks
             when .starts_with?("lsblk -nrso")           then PARENTS[command.split[3]]
             else                                             ""
             end
    SSH::Result.new(answer, "", 0)
  end
end
