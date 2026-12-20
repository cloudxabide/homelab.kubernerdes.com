#!/bin/bash
set -uo pipefail   # no -e: one failed path must not stop the rest; failures are reported at the end

# backup_from_admin.sh — Pull config that's been edited live on nuc-00 back
# into this repo's Files/nuc-00/ mirror tree.
#
# Files/nuc-00/ mirrors nuc-00's filesystem 1:1 (Files/nuc-00/etc/named.conf
# -> /etc/named.conf on nuc-00, etc). post_install_infra.sh only pushes that
# tree OUT to nuc-00 — nothing pulls edits back. Run this from your local
# checkout after editing files directly on nuc-00.
#
# Usage:
#   Scripts/nuc-00/backup_from_admin.sh [relative/path/under/Files/nuc-00 ...]
#
# Only essential config is pulled — never whole directories:
#   1. Every file already tracked in git under Files/nuc-00/ (refreshed in place).
#   2. NEW files, but only in the config directories in NEW_FILE_RULES below and
#      only if they match that directory's config patterns (zone files, dhcpd
#      includes, iPXE scripts, Harvester configs). Anything else that appears on
#      nuc-00 (installers, tarballs, certs/keys, secrets, backups) is ignored.
#      To start tracking something else, pass its path explicitly (once), or
#      add a rule.
#
# With arguments, pulls exactly those paths (files, or a directory's files
# one level deep) instead, with the same junk/size filters — e.g.:
#   Scripts/nuc-00/backup_from_admin.sh etc/some-new-thing.conf
#
# Never deletes local files (no --delete); review `git status` / `git diff`.
# SSH: uses $RSYNC_RSH if set, else ~/.ssh/id_rsa-kubernerdes if present.

ADMIN_USER="${ADMIN_USER:-mansible}"
# "nuc-00" only resolves via the nuc-00-hosted DNS itself; default to the
# admin IP (see Scripts/env.sh ADMIN_IP), override with ADMIN_HOST.
ADMIN_HOST="${ADMIN_HOST:-10.10.12.10}"
REMOTE="${ADMIN_USER}@${ADMIN_HOST}"

if [[ -z "${RSYNC_RSH:-}" && -f "${HOME}/.ssh/id_rsa-kubernerdes" ]]; then
  export RSYNC_RSH="ssh -i ${HOME}/.ssh/id_rsa-kubernerdes"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
FILES_DIR="${REPO_ROOT}/Files/nuc-00"

# Never pulled, anywhere: editor/backup/journal junk, and anything big.
JUNK=(--exclude='.*.swp' --exclude='*~' --exclude='*.bak*' --exclude='*.orig'
      --exclude='*.rpmnew' --exclude='*.rpmsave' --exclude='*.jnl' --exclude='*.old')
MAX_SIZE="--max-size=2m"   # tracked iPXE .efi binaries are ~1.1 MB

# "dir|pattern pattern ..." — where NEW files are picked up (non-recursive,
# except the sub-paths named in the patterns).
NEW_FILE_RULES=(
  "etc/dhcpd.d|*.conf"
  "var/lib/named/master|db.* db-*"
  "srv/www/htdocs/harvester/harvester|*.ipxe ipxe-menu ipxe-menu.tmpl community/ community/*.yaml enclave/ enclave/*.yaml prime/ prime/*.yaml"
  "srv/www/htdocs/ipxe|*.ipxe README new_version.sh configs/ configs/*/ configs/*/*/ configs/*/*/*.yaml autoyast/ autoyast/*.xml"
)

FAILED=()
pull() {  # pull <label> <rsync args...>
  local label="$1"; shift
  echo "==> ${label}"
  if ! rsync -rlptz "${JUNK[@]}" "${MAX_SIZE}" "$@"; then
    FAILED+=("${label}")
  fi
}

if [[ $# -gt 0 ]]; then
  for REL in "$@"; do
    REL="${REL#/}"; REL="${REL%/}"
    if ssh_out=$(${RSYNC_RSH:-ssh} "${REMOTE}" "test -d '/${REL}' && echo dir"); [[ "${ssh_out}" == dir ]]; then
      mkdir -p "${FILES_DIR}/${REL}"
      pull "/${REL}/ (files only)" --exclude='*/' "${REMOTE}:/${REL}/" "${FILES_DIR}/${REL}/"
    else
      mkdir -p "$(dirname "${FILES_DIR}/${REL}")"
      pull "/${REL}" "${REMOTE}:/${REL}" "${FILES_DIR}/${REL}"
    fi
  done
else
  # 1. tracked files, one rsync
  LIST="$(mktemp)"; trap 'rm -f "${LIST}"' EXIT
  (cd "${REPO_ROOT}" && git ls-files -- Files/nuc-00 | sed 's#^Files/nuc-00/##') > "${LIST}"
  # Tracked in git but absent on nuc-00 (never deployed, or removed live):
  # report them, don't treat as a failure.
  MISSING="$(${RSYNC_RSH:-ssh} "${REMOTE}" 'while IFS= read -r f; do [ -e "/$f" ] || echo "$f"; done' < "${LIST}")" \
    || FAILED+=("check for missing tracked files")
  if [[ -n "${MISSING}" ]]; then
    grep -vxF -f <(printf '%s\n' "${MISSING}") "${LIST}" > "${LIST}.present"; mv "${LIST}.present" "${LIST}"
  fi
  pull "$(wc -l < "${LIST}" | tr -d ' ') tracked files" --files-from="${LIST}" "${REMOTE}:/" "${FILES_DIR}/"

  # 2. new files in the allowlisted config dirs
  for RULE in "${NEW_FILE_RULES[@]}"; do
    DIR="${RULE%%|*}"
    INCLUDES=()
    for PAT in ${RULE#*|}; do INCLUDES+=(--include="/${PAT}"); done
    mkdir -p "${FILES_DIR}/${DIR}"
    pull "new config in /${DIR}/" "${INCLUDES[@]}" --exclude='*' "${REMOTE}:/${DIR}/" "${FILES_DIR}/${DIR}/"
  done
fi

echo
if [[ -n "${MISSING:-}" ]]; then
  echo "==> Tracked in git but not on nuc-00 (left as-is locally):"; printf '    %s\n' ${MISSING}
fi
if [[ ${#FAILED[@]} -gt 0 ]]; then
  echo "==> FAILED (others completed):"; printf '    %s\n' "${FAILED[@]}"
fi
echo "==> Review changes with:"
echo "    git -C \"${REPO_ROOT}\" status Files/nuc-00"
echo "    git -C \"${REPO_ROOT}\" diff Files/nuc-00"
[[ ${#FAILED[@]} -eq 0 ]]
