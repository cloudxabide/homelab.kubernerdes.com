#!/bin/bash
set -euo pipefail

# configure_sudo_mansible.sh: replace mansible's "NOPASSWD: ALL" on nuc-00-02
# with Files/nuc-00-02/etc/sudoers.d/mansible: a short list of NOPASSWD
# commands for the Ansible host, and a password for everything else.
#
# Run on nuc-00-02, as mansible, from a checkout of this repo (or copy the
# script and the sudoers file over side by side and pass the file's path):
#   Scripts/nuc-00-02/configure_sudo_mansible.sh [path/to/sudoers-file]
#
# It runs while the old NOPASSWD: ALL rule is still in place, so it needs no
# password itself. Keep a second root session open until the last check passes.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC="${1:-${REPO_ROOT}/Files/nuc-00-02/etc/sudoers.d/mansible}"
DEST=/etc/sudoers.d/mansible
OLD=/etc/sudoers.d/mansible-nopasswd-all
USER_NAME=mansible

if [[ "$(hostname -s)" != "nuc-00-02" ]]; then
  echo "WARNING: this host is $(hostname -s), not nuc-00-02. Continuing anyway." >&2
fi
[[ -f "${SRC}" ]] || { echo "sudoers source not found: ${SRC}" >&2; exit 1; }

# Without a usable password, "requires a password" means "cannot sudo at all".
PW_STATUS=$(sudo passwd -S "${USER_NAME}" | awk '{print $2}')
if [[ "${PW_STATUS}" != "P" && "${PW_STATUS}" != "PS" ]]; then
  echo "ERROR: ${USER_NAME} has no usable password (passwd -S: ${PW_STATUS})." >&2
  echo "       Set one first (sudo passwd ${USER_NAME}), or you lose root access." >&2
  exit 1
fi

# Every command in the file must exist at the path written there.
for BIN in $(grep -oE '/usr/s?bin/[a-z-]+' "${SRC}" | sort -u); do
  [[ -x "${BIN}" ]] || { echo "ERROR: ${BIN} not found on this host; fix ${SRC}" >&2; exit 1; }
done

# Validate before installing: a broken file in sudoers.d breaks sudo for everyone.
sudo visudo -c -f "${SRC}"
sudo install -m 0440 -o root -g root "${SRC}" "${DEST}"
sudo visudo -c

# Anything besides ${OLD} still granting NOPASSWD: ALL (cloud-init, older hand
# edits)? Checked now, because once ${OLD} is gone every sudo here needs a password.
LEFTOVER=$(sudo grep -lE "^[^#]*(${USER_NAME}|%wheel|%users)[^#]*NOPASSWD:[[:space:]]*ALL" \
  /etc/sudoers /etc/sudoers.d/* /usr/etc/sudoers /usr/etc/sudoers.d/* 2>/dev/null \
  | grep -vxF "${OLD}" || true)
if [[ -n "${LEFTOVER}" ]]; then
  echo "WARNING: these files also grant NOPASSWD: ALL and would override the new rules:" >&2
  echo "${LEFTOVER}" >&2
fi

# Last step that relies on the old rule.
if [[ -f "${OLD}" ]]; then
  sudo sh -c "cp -p '${OLD}' '/root/$(basename "${OLD}").$(date +%F)' && rm -f '${OLD}'"
  echo "Removed ${OLD} (copy kept in /root/)"
fi

echo
echo "### Check (as ${USER_NAME}): the first must succeed, the second must fail"
sudo -k
sudo -n /usr/bin/zypper --non-interactive list-patches >/dev/null && echo "OK: allowed command ran without a password"
if sudo -n /usr/bin/id >/dev/null 2>&1; then
  echo "FAIL: 'sudo -n id' ran without a password; see the warnings above" >&2
  exit 1
fi
echo "OK: other commands now need ${USER_NAME}'s password"
