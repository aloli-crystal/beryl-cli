require "../i18n"

module Beryl::Bootstrap
  # Ce que le rescue offre à l'installation, MESURÉ sur place : mémoire
  # disponible, place libre du disque, virtualisation matérielle. Décide où
  # va le dossier de travail (image mfsBSD, scripts, journaux).
  #
  # En mémoire (tmpfs) par défaut : le disque d'un rescue peut être très
  # petit (3 Go sur un VPS OVH, rempli avant la fin du téléchargement de
  # l'image le 15 déc. 2026). Sur le disque si la mémoire ne suffit pas.
  record RescueResources,
    mem_available_mb : Int64?,
    disk_free_mb : Int64?,
    kvm : Bool,
    ram_disk : Bool do
    # Mémoire donnée à la VM d'installation.
    QEMU_RAM_MB = 4096
    # Place du dossier de travail : l'image mfsBSD (340 à 390 Mo) et sa
    # marge. Le tmpfs n'occupe que ce qu'on y écrit ; c'est son plafond.
    WORK_MB = 1024

    enum Placement
      Disk
      None
      Ram
    end

    # Commande de mesure (rescue Linux, lecture seule) : lignes `clé=valeur`.
    def self.command(work_dir : String) : String
      <<-SH
        sed -n 's/ kB$//; s/^MemAvailable: */mem_available_kb=/p' /proc/meminfo
        df -k --output=avail /root | sed -n 's/^ *//; 2s/^/disk_free_kb=/p'
        test -e /dev/kvm && echo kvm=1
        mountpoint -q #{Process.quote(work_dir)} && echo ram_disk=1
        true
        SH
    end

    def self.parse(output : String) : self
      values = output.each_line.compact_map { |l| (p = l.strip.split('=', 2)).size == 2 ? {p[0], p[1]} : nil }.to_h
      new(
        mem_available_mb: values["mem_available_kb"]?.try(&.to_i64?).try(&.//(1024)),
        disk_free_mb: values["disk_free_kb"]?.try(&.to_i64?).try(&.//(1024)),
        kvm: values["kvm"]? == "1",
        ram_disk: values["ram_disk"]? == "1",
      )
    end

    # Mémoire qu'il faut pour la VM ET le dossier de travail.
    def self.needed_ram_mb(qemu_ram_mb : Int32) : Int32
      qemu_ram_mb + WORK_MB
    end

    # En mémoire s'il y en a assez (ou si un essai précédent l'y a déjà
    # mis), sinon sur le disque, sinon nulle part. Place du disque non
    # mesurée : on tente le disque.
    def placement(qemu_ram_mb : Int32 = QEMU_RAM_MB) : Placement
      return Placement::Ram if ram_disk || (mem_available_mb || 0) >= RescueResources.needed_ram_mb(qemu_ram_mb)
      (disk_free_mb || WORK_MB) >= WORK_MB ? Placement::Disk : Placement::None
    end

    # Efface ce qu'un essai précédent a laissé sur le DISQUE du rescue. Un
    # dossier déjà en mémoire est gardé : son image sert de cache.
    def self.clean_command(work_dir : String) : String
      dir = Process.quote(work_dir)
      "mountpoint -q #{dir} || rm -rf #{dir}"
    end

    # Monte le dossier de travail en mémoire, une seule fois.
    def self.mount_command(work_dir : String) : String
      dir = Process.quote(work_dir)
      "mountpoint -q #{dir} || { mkdir -p #{dir} && " \
      "mount -t tmpfs -o size=#{WORK_MB}m,mode=0700 tmpfs #{dir}; }"
    end

    # Mesure, en une ligne.
    def summary : String
      I18n.t("bootstrap.rescue.summary",
        mem: RescueResources.size(mem_available_mb),
        disk: RescueResources.size(disk_free_mb),
        kvm: kvm ? I18n.t("bootstrap.rescue.kvm_yes") : I18n.t("bootstrap.rescue.kvm_no"))
    end

    # Où ira le dossier de travail, en une ligne.
    def placement_text(qemu_ram_mb : Int32 = QEMU_RAM_MB) : String
      needed = RescueResources.size(RescueResources.needed_ram_mb(qemu_ram_mb).to_i64)
      case placement(qemu_ram_mb)
      in .ram?  then I18n.t("bootstrap.rescue.in_ram")
      in .disk? then I18n.t("bootstrap.rescue.on_disk", needed: needed)
      in .none? then I18n.t("bootstrap.rescue.no_room", needed: needed, disk: RescueResources.size(WORK_MB.to_i64))
      end
    end

    def self.size(mb : Int64?) : String
      mb ? I18n.t("bootstrap.rescue.size", size: (mb / 1024).round(1)) : I18n.t("bootstrap.rescue.unknown")
    end
  end
end
