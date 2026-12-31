#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
DISK="disks/intermediate-portside.qcow2"
OUT_DIR="dist"
OUT_IMAGE="$OUT_DIR/intermediate-portside-ctf.qcow2"
if [ ! -f "$DISK" ]; then echo "Missing $DISK. Build the VM first." >&2; exit 1; fi

SEED="seed/seed.img"
KEY="keys/ctfbuilder_ed25519"
HOST="ctfbuilder@127.0.0.1"

echo "== Stopping the VM =="
./scripts/stop-vm.sh
echo "== Snapshotting this verified, ready-to-play state =="
qemu-img snapshot -d clean-start "$DISK" 2>/dev/null || true
qemu-img snapshot -c clean-start "$DISK"
mkdir -p "$OUT_DIR"
echo "== Flattening =="
rm -f "$OUT_IMAGE"
qemu-img convert -l clean-start -O qcow2 -c "$DISK" "$OUT_IMAGE"

echo "== Revoking the ctfbuilder build/provisioning account on the export copy =="
# ctfbuilder (NOPASSWD sudo, key-based) is only ever needed by
# provision.sh/verify.sh during the build -- shipping it live on the
# exported artifact would hand root to anyone who ever obtains the
# matching private key, which (by shared template convenience) is the
# exact same key across every box and host in this whole series.
# Stripped here against a disposable boot of OUT_IMAGE specifically
# (not the dev disk $DISK above) so a later organizer can keep using
# provision.sh/verify.sh against the live dev VM for further work on
# this box without needing to re-create the account from scratch.
STRIP_PORT=2303
STRIP_PIDFILE="$OUT_DIR/.strip-vm.pid"
ACCEL="tcg"
[ -r /dev/kvm ] && [ -w /dev/kvm ] && ACCEL="kvm"
qemu-system-x86_64 \
  -name "${VM_NAME:-strip}-export" \
  -machine type=q35,accel=$ACCEL \
  -cpu max -m 1024 -smp 2 \
  -drive file="$OUT_IMAGE",if=virtio,format=qcow2 \
  -drive file="$SEED",if=virtio,format=raw \
  -netdev passt,id=net0,path=/usr/bin/passt,tcp-ports=$STRIP_PORT:22 \
  -device virtio-net-pci,netdev=net0 \
  -display none -serial file:"$OUT_DIR/.strip-vm-console.log" \
  -pidfile "$STRIP_PIDFILE" -daemonize
STRIP_PID=$(cat "$STRIP_PIDFILE")

STRIP_SSH_OPTS=(-i "$KEY" -p "$STRIP_PORT" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
abort_strip() {
  echo "$1" >&2
  kill "$STRIP_PID" 2>/dev/null || true
  rm -f "$STRIP_PIDFILE" "$OUT_DIR/.strip-vm-console.log"
  exit 1
}
for i in $(seq 1 60); do
  ssh "${STRIP_SSH_OPTS[@]}" "$HOST" 'echo ok' >/dev/null 2>&1 && break
  sleep 5
  [ "$i" -eq 60 ] && abort_strip "Export-copy VM never came up over SSH."
done

# Can't userdel ctfbuilder outright -- it's the account running this
# very SSH session, and the kernel refuses to remove a user with a
# live process (confirmed: "userdel: user ctfbuilder is currently
# used by process N", exit code 8, first time this ran). Revoke what
# actually matters instead: the sudoers rule first, verified gone from
# a fresh connection with no cached sudo ticket, then the SSH key
# itself as the last action over this connection.
ssh "${STRIP_SSH_OPTS[@]}" "$HOST" 'sudo rm -f /etc/sudoers.d/90-cloud-init-users' \
  || abort_strip "Failed to remove ctfbuilder's sudoers rule on the export copy."
if ssh "${STRIP_SSH_OPTS[@]}" "$HOST" 'sudo -n true' 2>/dev/null; then
  abort_strip "ctfbuilder still has working sudo after revocation -- aborting export."
fi
# Remove the SSH key and sync in the SAME connection: a new ssh call
# after authorized_keys is gone can never authenticate to run that
# sync. And sync itself still matters here -- ext4 doesn't journal a
# metadata change (an rm) to the virtual disk the instant the syscall
# returns. Confirmed the hard way on box 02: an earlier version of
# this script removed the key then killed the VM moments later, and
# the exported copy came back up with ctfbuilder's key intact, because
# the guest's own in-memory view (correctly showing it gone) had never
# actually been flushed through to the qcow2 before SIGTERM tore the
# VM down. sync is unprivileged (flushing is a syscall, not a
# permission), so no sudo needed, which matters since sudo is already
# gone by now.
ssh "${STRIP_SSH_OPTS[@]}" "$HOST" 'rm -f /home/ctfbuilder/.ssh/authorized_keys; sync' \
  || abort_strip "Failed to remove ctfbuilder's authorized_keys (or sync) on the export copy."
echo "Confirmed: ctfbuilder's sudo rights and SSH key are both gone on the export copy."

# Stop this disposable VM the same (SIGTERM, not a guest-cooperative
# poweroff -- ctfbuilder has no way left to run one) way stop-vm.sh
# already stops the real dev VM before every export. QEMU unlinks its
# own -pidfile on exit, so check liveness by PID (captured above), not
# by re-reading a file that may already be gone.
kill "$STRIP_PID" 2>/dev/null || true
for i in $(seq 1 20); do
  kill -0 "$STRIP_PID" 2>/dev/null || break
  sleep 1
  [ "$i" -eq 20 ] && kill -9 "$STRIP_PID" 2>/dev/null
done
rm -f "$STRIP_PIDFILE" "$OUT_DIR/.strip-vm-console.log"

echo "== Checksumming (after the account strip above, so this covers what actually ships) =="
(cd "$OUT_DIR" && sha256sum "$(basename "$OUT_IMAGE")" > SHA256SUMS)
echo "== Restarting the source VM =="
./scripts/boot-vm.sh
echo "Done. Next: ./scripts/export-ova.sh"
ls -lh "$OUT_DIR"
