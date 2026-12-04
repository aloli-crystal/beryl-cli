#!/bin/sh
# Pilote généré par beryl (primitive freebsd-vm-disk), exécuté en root sur
# l'hôte FreeBSD d'une machine virtuelle bhyve (recette bhyve-host).
#
#   1. Télécharge l'image mfsBSD et vérifie son empreinte SHA-256.
#   2. Crée un disque brut creux provisoire et démarre mfsBSD dans une VM
#      bhyve provisoire, branchée sur le pont des VM par une interface tap.
#      bhyve n'a pas de réseau « utilisateur » comme QEMU : l'adresse fixe
#      de mfsBSD (celle de la VM définitive), sa passerelle et ses serveurs
#      DNS passent par les variables `mfsbsd.*` du chargeur (bhyveload -e),
#      lues au démarrage par le script rc `mfsbsd`.
#   3. Lance l'installation pkgbase dans mfsBSD, par SSH (mot de passe root
#      de mfsBSD fourni par SSH_ASKPASS : ni sshpass ni clé à poser).
#   4. Arrête la VM, attend la fin de bhyve, puis met le disque en place.
#
# Tout se passe dans un dossier de travail voisin du disque, effacé en fin
# de course, succès ou échec : un disque n'apparaît à son chemin définitif
# qu'une fois l'installation finie.
set -eu

DISK="__DISK__"
SIZE="__SIZE__"
OWNER="__OWNER__"
ISO_URL="__ISO_URL__"
ISO_SHA256="__ISO_SHA256__"
INSTALL_SCRIPT="__INSTALL_SCRIPT__"
MEMORY="__MEMORY__"
CPUS="__CPUS__"
PASSWORD="__PASSWORD__"
BRIDGE="__BRIDGE__"
ADDRESS="__ADDRESS__"
GATEWAY="__GATEWAY__"
NAMESERVERS="__NAMESERVERS__"
VM="__VM__"
BOOT_SEC="__BOOT_SEC__"
INSTALL_SEC="__INSTALL_SEC__"
STOP_SEC="__STOP_SEC__"

WORK="${DISK}.install"
SERIAL="${WORK}/serial.log"
IP="${ADDRESS%/*}"
TAP=""
BHYVE_PID=""

bhyve_alive() {
  [ -n "$BHYVE_PID" ] && kill -0 "$BHYVE_PID" 2>/dev/null
}

cleanup() {
  if bhyve_alive; then
    kill "$BHYVE_PID" 2>/dev/null || true
    sleep 2
  fi
  bhyvectl --destroy --vm="$VM" >/dev/null 2>&1 || true
  [ -n "$TAP" ] && ifconfig "$TAP" destroy 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

vm() {
  limit=$1
  shift
  SSH_ASKPASS="${WORK}/askpass" SSH_ASKPASS_REQUIRE=force DISPLAY=none \
    timeout "$limit" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
    -o PreferredAuthentications=keyboard-interactive,password -o PubkeyAuthentication=no \
    -o NumberOfPasswordPrompts=1 -o ConnectTimeout=5 -o LogLevel=ERROR \
    "root@${IP}" "$@"
}

if [ -e "/dev/vmm/${VM}" ]; then
  echo "[freebsd-vm-disk] une VM ${VM} tourne déjà : installation refusée" >&2
  exit 1
fi
if ping -c 1 -t 2 "$IP" >/dev/null 2>&1; then
  echo "[freebsd-vm-disk] ${IP} répond déjà au ping : adresse prise, installation refusée" >&2
  exit 1
fi

echo "[freebsd-vm-disk] dossier de travail ${WORK}"
rm -rf "$WORK"
mkdir -m 0700 "$WORK"
printf '#!/bin/sh\necho %s\n' "$PASSWORD" > "${WORK}/askpass"
chmod 0700 "${WORK}/askpass"

echo "[freebsd-vm-disk] téléchargement de ${ISO_URL}"
fetch -q -o "${WORK}/mfsbsd.iso" "$ISO_URL"
if [ "$(sha256 -q "${WORK}/mfsbsd.iso")" != "$ISO_SHA256" ]; then
  echo "[freebsd-vm-disk] empreinte SHA-256 de l'image différente de mfsbsd_sha256" >&2
  exit 1
fi
echo "[freebsd-vm-disk] empreinte SHA-256 vérifiée"

truncate -s "$SIZE" "${WORK}/disk.img"

TAP=$(ifconfig tap create)
ifconfig "$BRIDGE" addm "$TAP"
ifconfig "$TAP" up

echo "[freebsd-vm-disk] démarrage de mfsBSD (${IP} sur ${BRIDGE})"
bhyveload -m "$MEMORY" -d "${WORK}/mfsbsd.iso" \
  -e autoboot_delay=1 \
  -e mfsbsd.interfaces=vtnet0 \
  -e "mfsbsd.ifconfig_vtnet0=inet ${ADDRESS}" \
  -e "mfsbsd.defaultrouter=${GATEWAY}" \
  -e "mfsbsd.nameservers=${NAMESERVERS}" \
  "$VM" </dev/null >"${WORK}/bhyveload.log" 2>&1 || {
  echo "[freebsd-vm-disk] bhyveload n'a pas chargé mfsBSD" >&2
  tail -n 20 "${WORK}/bhyveload.log" >&2 || true
  exit 1
}
bhyve -c "$CPUS" -m "$MEMORY" -H -A -P \
  -s 0,hostbridge -s 1,lpc \
  -s 2,virtio-net,"$TAP" \
  -s 3,virtio-blk,"${WORK}/disk.img" \
  -s 4,ahci-cd,"${WORK}/mfsbsd.iso" \
  -l com1,stdio \
  "$VM" </dev/null >"$SERIAL" 2>&1 &
BHYVE_PID=$!

start=$(date +%s)
until vm 20 uname -s 2>/dev/null | grep -qx FreeBSD; do
  if ! bhyve_alive; then
    echo "[freebsd-vm-disk] bhyve s'est arrêté pendant le démarrage de mfsBSD" >&2
    tail -n 20 "$SERIAL" >&2 || true
    exit 1
  fi
  if [ $(($(date +%s) - start)) -ge "$BOOT_SEC" ]; then
    echo "[freebsd-vm-disk] mfsBSD ne répond pas en SSH après ${BOOT_SEC} s" >&2
    tail -n 20 "$SERIAL" >&2 || true
    exit 1
  fi
  sleep 5
done
echo "[freebsd-vm-disk] mfsBSD répond après $(($(date +%s) - start)) s"

vm 60 'cat > /tmp/install-pkgbase.sh' < "$INSTALL_SCRIPT"
echo "[freebsd-vm-disk] installation pkgbase"
vm "$INSTALL_SEC" 'sh /tmp/install-pkgbase.sh'

echo "[freebsd-vm-disk] arrêt de la VM d'installation"
vm 20 poweroff >/dev/null 2>&1 || true
start=$(date +%s)
while bhyve_alive; do
  if [ $(($(date +%s) - start)) -ge "$STOP_SEC" ]; then
    echo "[freebsd-vm-disk] bhyve toujours actif ${STOP_SEC} s après poweroff : disque NON mis en place" >&2
    exit 1
  fi
  sleep 2
done
BHYVE_PID=""

chown "$OWNER" "${WORK}/disk.img"
chmod 0640 "${WORK}/disk.img"
mv "${WORK}/disk.img" "$DISK"
echo "[freebsd-vm-disk] disque en place : ${DISK}"
