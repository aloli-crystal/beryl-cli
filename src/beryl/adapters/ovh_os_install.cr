require "json"
require "../config"
require "../i18n"

# Installation d'un système par l'API d'OVH (`POST
# /dedicated/server/{sn}/reinstall`) : traduction d'une demande neutre
# (`Adapter::OsInstall`) en corps de requête, et lecture des réponses.
# Tout est pur : les appels sont faits par `Adapter::Ovh`.
module Beryl::Adapter::OvhOsInstall
  # Taille de /boot (Mio).
  BOOT_MIB = 1024
  # Niveaux de RAID ZFS acceptés par OVH.
  ZFS_RAID_LEVELS = [0, 1, 5, 6, 7]

  # Réponse de `install/compatibleTemplates` → modèles du catalogue OVH
  # (clé `ovh`), triés.
  def self.templates(json : JSON::Any?) : Array(String)
    json.try(&.["ovh"]?).try(&.as_a?).try(&.compact_map(&.as_s?)).try(&.sort) || [] of String
  end

  # Corps de `POST …/reinstall` : modèle, nom d'hôte et clé SSH, plus les
  # disques s'ils sont décrits ; sinon le partitionnement par défaut du
  # modèle. Lève `Refused` si les disques sont impossibles chez OVH.
  def self.body(request : OsInstall) : Hash(String, JSON::Any)
    body = {
      "customizations" => JSON::Any.new({
        "hostname" => JSON::Any.new(request.hostname),
        "sshKey"   => JSON::Any.new(request.ssh_key),
      }),
      "operatingSystem" => JSON::Any.new(request.image),
    }
    unless request.pools.empty?
      body["storage"] = storage(request.pools, request.swap_gb)
    end
    body
  end

  # Lignes du plan : une par partition demandée, ou le partitionnement par
  # défaut du modèle. Lève `Refused` comme `body`.
  def self.plan(request : OsInstall) : Array(String)
    return [I18n.t("adapter.ovh.os_install.default_storage")] if request.pools.empty?
    storage_lines(storage(request.pools, request.swap_gb))
  end

  # Disques de la fiche (`linux.zfs`, syntaxe de `freebsd.zfs`) → champ
  # `storage` de l'API OVH. Un seul pool, celui de démarrage (`boot:
  # true`), monté sur `mountpoint` (défaut `/`) ; `/boot` en ext4 sur RAID
  # logiciel (`boot_raid`) et `swap_gb` de swap sur chaque disque, devant
  # lui. Niveaux de RAID d'OVH pour ZFS : 0 (bandes), 1 (miroir), 5/6/7
  # (raidz1/2/3) ; pas de 10. OVH choisit les disques du groupe : les noms
  # de la fiche n'en donnent que le nombre. Lève `Refused`.
  def self.storage(pools : Array(Beryl::Config::Pool), swap_gb : Int32) : JSON::Any
    raise Refused.new(I18n.t("adapter.ovh.os_install.refusal.pools", count: pools.size)) unless pools.size == 1
    pool = pools.first
    raise Refused.new(I18n.t("adapter.ovh.os_install.refusal.boot", pool: pool.name)) unless pool.boot
    raise Refused.new(I18n.t("adapter.ovh.os_install.refusal.no_disks", pool: pool.name)) if pool.disks.empty?
    unless ZFS_RAID_LEVELS.includes?(pool.raid)
      raise Refused.new(I18n.t("adapter.ovh.os_install.refusal.raid", pool: pool.name, raid: pool.raid))
    end
    n = pool.disks.size
    json = JSON.build do |j|
      j.array do
        j.object do
          j.field "partitioning" do
            j.object do
              j.field "disks", n
              j.field "layout" do
                j.array do
                  j.object do
                    j.field "fileSystem", "ext4"
                    j.field "mountPoint", "/boot"
                    j.field "raidLevel", boot_raid(pool.raid, n)
                    j.field "size", BOOT_MIB
                  end
                  if swap_gb > 0
                    j.object do
                      j.field "fileSystem", "swap"
                      j.field "mountPoint", "swap"
                      j.field "size", swap_gb * 1024
                    end
                  end
                  j.object do
                    j.field "extras" { j.object { j.field "zp" { j.object { j.field "name", pool.name } } } }
                    j.field "fileSystem", "zfs"
                    j.field "mountPoint", pool.mountpoint || "/"
                    j.field "raidLevel", pool.raid
                    j.field "size", 0
                  end
                end
              end
            end
          end
        end
      end
    end
    JSON.parse(json)
  end

  # RAID logiciel de `/boot` (ext4) : celui de la fiche, sauf raidz3 (7),
  # que l'ext4 ne connaît pas (raidz2 → 6 au plus) ; aucun sur un seul
  # disque.
  def self.boot_raid(raid : Int32, disks : Int32) : Int32
    return 0 if disks < 2
    raid == 7 ? 6 : raid
  end

  # Résumé lisible des disques demandés : une ligne par partition (point de
  # montage, système de fichiers, taille, RAID).
  def self.storage_lines(storage : JSON::Any) : Array(String)
    (storage.as_a? || [] of JSON::Any).flat_map do |group|
      parts = group["partitioning"]?.try(&.["layout"]?).try(&.as_a?) || [] of JSON::Any
      disks = group["partitioning"]?.try(&.["disks"]?).try(&.as_i?)
      parts.map do |p|
        size = p["size"]?.try(&.as_i?) || 0
        fs = p["fileSystem"]?.try(&.as_s?) || "?"
        # Swap jamais en RAID chez OVH : une partition sur chaque disque.
        next I18n.t("adapter.ovh.os_install.swap", size: "#{size} Mio") if fs == "swap"
        if zp = p["extras"]?.try(&.["zp"]?).try(&.["name"]?).try(&.as_s?)
          fs = "#{fs} #{zp}"
        end
        I18n.t("adapter.ovh.os_install.partition",
          mount: p["mountPoint"]?.try(&.as_s?) || "?",
          fs: fs,
          size: size == 0 ? I18n.t("adapter.ovh.os_install.rest") : "#{size} Mio",
          raid: p["raidLevel"]?.try { |r| r.as_i?.try(&.to_s) || r.as_s? } || "1",
          disks: disks.try(&.to_s) || I18n.t("adapter.ovh.os_install.all_disks"))
      end
    end
  end

  # Étapes de `install/status` (`progress`) → {libellé, état}.
  def self.steps(json : JSON::Any?) : Array({String, String})
    (json.try(&.["progress"]?).try(&.as_a?) || [] of JSON::Any).map do |s|
      {s["comment"]?.try(&.as_s?) || "?", s["status"]?.try(&.as_s?) || "?"}
    end
  end
end
