#!/bin/bash
# Pilote généré par beryl (primitive freebsd-vm-disk), exécuté en root sur
# l'hôte Linux d'une machine virtuelle FreeBSD.
#
#   1. Télécharge l'image mfsBSD et vérifie son empreinte SHA-256.
#   2. Crée un disque qcow2 provisoire et démarre QEMU sur mfsBSD.
#   3. Lance l'installation pkgbase dans mfsBSD, par SSH (mot de passe root
#      de mfsBSD fourni par SSH_ASKPASS : ni sshpass ni clé à poser).
#   4. Arrête la VM, attend la fin de QEMU, puis met le disque en place.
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
PORT="__PORT__"
PASSWORD="__PASSWORD__"
BOOT_SEC="__BOOT_SEC__"
INSTALL_SEC="__INSTALL_SEC__"
STOP_SEC="__STOP_SEC__"

WORK="${DISK}.install"
PIDFILE="${WORK}/qemu.pid"
SERIAL="${WORK}/serial.log"

qemu_alive() {
  [ -s "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null
}

cleanup() {
  if qemu_alive; then
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    sleep 2
  fi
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
    -p "$PORT" root@127.0.0.1 "$@"
}

echo "[freebsd-vm-disk] dossier de travail ${WORK}"
rm -rf "$WORK"
mkdir -m 0700 "$WORK"
printf '#!/bin/sh\necho %s\n' "$PASSWORD" > "${WORK}/askpass"
chmod 0700 "${WORK}/askpass"

echo "[freebsd-vm-disk] téléchargement de ${ISO_URL}"
curl -fsSL -o "${WORK}/mfsbsd.iso" "$ISO_URL"
echo "${ISO_SHA256}  ${WORK}/mfsbsd.iso" | sha256sum -c --quiet -
echo "[freebsd-vm-disk] empreinte SHA-256 vérifiée"

qemu-img create -q -f qcow2 "${WORK}/disk.qcow2" "$SIZE"

echo "[freebsd-vm-disk] démarrage de mfsBSD (port SSH 127.0.0.1:${PORT})"
qemu-system-x86_64 -name freebsd-vm-install \
  -machine q35,accel=kvm -cpu host -smp "$CPUS" -m "$MEMORY" \
  -drive "file=${WORK}/disk.qcow2,if=virtio,format=qcow2,cache=none" \
  -cdrom "${WORK}/mfsbsd.iso" -boot d \
  -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:${PORT}-:22" \
  -device virtio-net-pci,netdev=net0,romfile= \
  -display none -vga none -serial "file:${SERIAL}" -no-reboot \
  -daemonize -pidfile "$PIDFILE"

start=$(date +%s)
until vm 20 uname -s 2>/dev/null | grep -qx FreeBSD; do
  if ! qemu_alive; then
    echo "[freebsd-vm-disk] QEMU s'est arrêté pendant le démarrage de mfsBSD" >&2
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
while qemu_alive; do
  if [ $(($(date +%s) - start)) -ge "$STOP_SEC" ]; then
    echo "[freebsd-vm-disk] QEMU toujours actif ${STOP_SEC} s après poweroff : disque NON mis en place" >&2
    exit 1
  fi
  sleep 2
done

chown "$OWNER" "${WORK}/disk.qcow2"
chmod 0640 "${WORK}/disk.qcow2"
mv "${WORK}/disk.qcow2" "$DISK"
echo "[freebsd-vm-disk] disque en place : ${DISK}"
