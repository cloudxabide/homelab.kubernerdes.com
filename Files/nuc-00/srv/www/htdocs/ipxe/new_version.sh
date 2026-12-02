#!/bin/bash
#
# Clone an environment's node configs from one version to a new one and point
# iso_url at the new artifacts directory. Replaces the old per-file
# harvester/harvester/update_version.sh workflow.
#
# Usage: ./new_version.sh <env> <from-version> <to-version> <product> [prefix]
#   e.g. ./new_version.sh prime v1.9.1 v1.10.1 suse-virtualization
#
# Then add the version to <env>.ipxe (one item + one label; printed below).

set -euo pipefail

if [[ $# -lt 4 ]]; then
  sed -n '2,11p' "$0"; exit 1
fi

ENVIRONMENT=$1 FROM=$2 TO=$3 PRODUCT=$4 PREFIX=${5:-harvester}
IPXE_URL=http://10.10.12.10/ipxe
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="${DIR}/configs/${ENVIRONMENT}/${FROM}"
DST="${DIR}/configs/${ENVIRONMENT}/${TO}"

case "${ENVIRONMENT}" in community|prime|enclave) ;; *) echo "env must be community|prime|enclave" >&2; exit 1 ;; esac
case "${PRODUCT}" in harvester|suse-virtualization) ;; *) echo "product must be harvester|suse-virtualization" >&2; exit 1 ;; esac
[[ -d "${SRC}" ]] || { echo "no such configs dir: ${SRC}" >&2; exit 1; }
[[ -e "${DST}" ]] && { echo "already exists, not overwriting: ${DST}" >&2; exit 1; }

mkdir -p "${DST}"
for f in "${SRC}"/config-*.yaml; do
  sed -E "s#^(  iso_url: ).*#\1${IPXE_URL}/artifacts/${PRODUCT}/${TO}/${PREFIX}-${TO}-amd64.iso#" \
    "${f}" > "${DST}/$(basename "${f}")"
done
echo "Created ${DST}:"
ls -1 "${DST}"
grep -h 'iso_url' "${DST}"/*.yaml | sort -u

NAME="Harvester"; [[ ${PRODUCT} == suse-virtualization ]] && NAME="SUSE Virtualization"
cat <<EOF

Add to ${ENVIRONMENT}.ipxe (item in the version menu, label above :node):

item ${TO}         ${NAME} ${TO}

:${TO}
set product ${PRODUCT}
set version ${TO}
EOF
[[ ${PREFIX} != harvester ]] && echo "set prefix ${PREFIX}"
echo "goto node"
