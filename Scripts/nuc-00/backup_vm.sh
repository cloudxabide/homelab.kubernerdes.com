#!/bin/bash
set -uo pipefail   # no -e: one VM failing must not stop the rest (or leave it shut down)

# backup_vm.sh — Back up libvirt VMs on nuc-00 to TrueNAS over NFS.
#
# Usage (on nuc-00, as root):
#   sudo Scripts/nuc-00/backup_vm.sh <vm> [<vm> ...]
#   sudo Scripts/nuc-00/backup_vm.sh $(virsh list --all --name)   # every VM
#
# Result, per VM (overwritten on each run):
#   ${BACKUP_NFS_SERVER}:${BACKUP_NFS_PATH}/<vm>/<vm>.xml       (virsh dumpxml --inactive)
#   ${BACKUP_NFS_SERVER}:${BACKUP_NFS_PATH}/<vm>/<disk>.qcow2   (one per file-backed disk)
#
# Cold backup: a running VM is shut down cleanly (ACPI, up to SHUTDOWN_TIMEOUT
# seconds; never forced), its disks are copied, and it is started again. A VM
# that was already off stays off. Disks are copied with qemu-img convert, which
# also flattens any backing chain into a standalone image. CD-ROMs and
# non-file disks are skipped. Copies land as *.partial and are renamed only
# when complete, so a failed run never replaces a good backup.
#
# Restore:
#   cp <disk>.qcow2 to the path in <vm>.xml (or edit the XML), then
#   virsh define <vm>.xml && virsh start <vm>

BACKUP_NFS_SERVER="${BACKUP_NFS_SERVER:-10.10.12.7}"
BACKUP_NFS_PATH="${BACKUP_NFS_PATH:-/mnt/hdd-3x4tb/backups/nuc-00}"
BACKUP_MOUNT="${BACKUP_MOUNT:-/mnt/vm-backups}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-180}"

log() { echo "[$(date +%T)] $*"; }
err() { echo "[$(date +%T)] ERROR: $*" >&2; }
usage() { sed -n '4,8p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-1}"; }

[[ $# -ge 1 ]] || usage 1
[[ "$1" == "-h" || "$1" == "--help" ]] && usage 0
[[ $EUID -eq 0 ]] || { err "run as root (sudo)"; exit 1; }

# --- NFS mount -------------------------------------------------------------
# Mount the parent (…/backups); create the nuc-00 subdirectory if it is missing.
NFS_PARENT="$(dirname "$BACKUP_NFS_PATH")"
NFS_SUB="$(basename "$BACKUP_NFS_PATH")"
WE_MOUNTED=0
if ! mountpoint -q "$BACKUP_MOUNT"; then
  mkdir -p "$BACKUP_MOUNT"
  log "mounting ${BACKUP_NFS_SERVER}:${NFS_PARENT} on ${BACKUP_MOUNT}"
  mount -t nfs -o vers=4,hard "${BACKUP_NFS_SERVER}:${NFS_PARENT}" "$BACKUP_MOUNT" \
    || { err "NFS mount failed"; exit 1; }
  WE_MOUNTED=1
fi
cleanup_mount() { [[ $WE_MOUNTED -eq 1 ]] && { sync; umount "$BACKUP_MOUNT" && log "unmounted ${BACKUP_MOUNT}"; }; }
trap cleanup_mount EXIT

DEST_ROOT="${BACKUP_MOUNT}/${NFS_SUB}"
mkdir -p "$DEST_ROOT" 2>/dev/null
probe="${DEST_ROOT}/.write-test.$$"
if ! touch "$probe" 2>/dev/null; then
  err "cannot write to ${BACKUP_NFS_SERVER}:${BACKUP_NFS_PATH} as root."
  err "On TrueNAS, set the NFS share's 'Maproot User' to root (or chown the dataset) and retry."
  exit 1
fi
rm -f "$probe"

# --- helpers ---------------------------------------------------------------
# Source paths of every file-backed disk (not cdrom) of a VM.
vm_disks() {
  virsh domblklist "$1" --details | awk 'NR>2 && $1=="file" && $2=="disk" && $4!="-" {print $4}'
}

vm_state() { virsh domstate "$1" 2>/dev/null | head -1; }

shutdown_vm() {
  local vm="$1" waited=0
  log "  shutting down (timeout ${SHUTDOWN_TIMEOUT}s)"
  virsh shutdown "$vm" >/dev/null || return 1
  while [[ "$(vm_state "$vm")" != "shut off" ]]; do
    (( waited >= SHUTDOWN_TIMEOUT )) && return 1
    sleep 5; (( waited += 5 ))
  done
  log "  shut off after ${waited}s"
}

copy_disk() {   # copy_disk <src> <dest_dir>
  local src="$1" out="$2/$(basename "$1")"
  log "  copying ${src} -> ${out}"
  if qemu-img convert -p -O qcow2 "$src" "${out}.partial"; then
    mv -f "${out}.partial" "$out"
  else
    rm -f "${out}.partial"; return 1
  fi
}

# --- per-VM backup ---------------------------------------------------------
backup_vm() {
  local vm="$1" state dest src rc=0 was_running=0
  local -a sources=()

  virsh dominfo "$vm" &>/dev/null || { err "no such VM: ${vm}"; return 1; }
  mapfile -t sources < <(vm_disks "$vm")
  [[ ${#sources[@]} -gt 0 ]] || { err "${vm}: no file-backed disks found"; return 1; }

  dest="${DEST_ROOT}/${vm}"
  mkdir -p "$dest" || { err "${vm}: cannot create ${dest}"; return 1; }

  state="$(vm_state "$vm")"
  log "=== ${vm} (${state}): ${#sources[@]} disk(s) -> ${BACKUP_NFS_SERVER}:${BACKUP_NFS_PATH}/${vm}/"

  case "$state" in
    "shut off") ;;
    running|paused)
      was_running=1
      if ! shutdown_vm "$vm"; then
        err "${vm}: did not shut down within ${SHUTDOWN_TIMEOUT}s (no guest ACPI?). Skipped; VM left as is."
        return 1
      fi ;;
    *) err "${vm}: state '${state}' not handled. Skipped."; return 1 ;;
  esac

  virsh dumpxml --inactive "$vm" > "${dest}/${vm}.xml" || { err "${vm}: dumpxml failed"; rc=1; }
  for src in "${sources[@]}"; do copy_disk "$src" "$dest" || rc=1; done

  # Always bring a previously running VM back, even when a copy failed.
  if [[ $was_running -eq 1 ]]; then
    log "  starting ${vm}"
    virsh start "$vm" >/dev/null || { err "${vm}: FAILED TO START. Check it now: virsh start ${vm}"; rc=1; }
  fi

  [[ $rc -eq 0 ]] && log "=== ${vm}: done" || err "${vm}: backup incomplete"
  return $rc
}

FAILED=()
for vm in "$@"; do
  backup_vm "$vm" || FAILED+=("$vm")
done

if [[ ${#FAILED[@]} -gt 0 ]]; then
  err "failed: ${FAILED[*]}"
  exit 1
fi
log "all done: $*"
