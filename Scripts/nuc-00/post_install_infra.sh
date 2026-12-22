#!/bin/bash
set -euo pipefail

# post_install_infra.sh — Install and configure nuc-00's infra services:
# DNS (BIND), DHCP (ISC dhcpd), and TFTP/PXE-HTTP (Apache).
#
# Run as the admin-node user (mansible) on nuc-00 after Apache is already up
# (see the general nuc-00 bootstrap for SSH key / sudo / Apache / KVM setup).
# Intended for cut-and-paste or direct execution from within a checkout of
# this repo on nuc-00 — it copies config from Files/nuc-00/ in THIS repo
# using paths relative to this script, so no network fetch is required.
#
# Historically these services ran split across two infra VMs hosted on
# nuc-00 via libvirt: nuc-00-01 (DNS primary + DHCP + TFTP) and nuc-00-02
# (DNS secondary). nuc-00-01 was deleted 2026-12-03 — nuc-00 now runs
# everything directly on the admin host itself. See PLAN.md.
#
# What this script does NOT do:
#   - Render/deploy Files/nuc-00/srv/www/htdocs/harvester/harvester/ipxe-menu.tmpl
#     or the Harvester node config-*.yaml.tmpl files. Those are per-ENVIRONMENT
#     (envsubst against Scripts/env.sh + env.d/${ENVIRONMENT}.sh) and belong to
#     the Day 1 Harvester build, not this infra bootstrap.
#   - Create libvirt VMs — there are none left to create.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
FILES_DIR="${REPO_ROOT}/Files/nuc-00"

if [[ "$(hostname -s)" != "nuc-00" ]]; then
  echo "WARNING: this host is $(hostname -s), not nuc-00. Continuing anyway." >&2
fi

MYUSER=$(whoami)
# nuc-00 is the admin host: every build script runs as ${MYUSER} through sudo,
# so it keeps NOPASSWD ALL (unlike nuc-00-02's allow-list). Validate before
# installing: a broken sudoers.d file locks sudo out entirely.
_SUDOERS_TMP=$(mktemp)
echo "${MYUSER} ALL=(ALL) NOPASSWD: ALL" > "${_SUDOERS_TMP}"
sudo visudo -cqf "${_SUDOERS_TMP}"
sudo install -m 0440 -o root -g root "${_SUDOERS_TMP}" "/etc/sudoers.d/${MYUSER}-sudo"
rm -f "${_SUDOERS_TMP}"

# ---------------------------------------------------------------------------
# DNS + DHCP pattern (BIND + ISC dhcpd) + TFTP + Apache (PXE-HTTP)
# Apache may already be installed as part of the general nuc-00 bootstrap —
# these installs are idempotent.
# ---------------------------------------------------------------------------
sudo zypper --non-interactive install -t pattern dhcp_dns_server
sudo zypper --non-interactive install bind-utils tftp apache2 apache2-mod_php8

sudo systemctl enable apache2 --now

# ---------------------------------------------------------------------------
# TFTP — serves ipxe.efi for the initial UEFI PXE handoff
#
# Do NOT fetch this from https://boot.netboot.xyz/ipxe/netboot.xyz.efi — that
# build does not re-DHCP with User-Class "iPXE" after loading, so it never
# picks up the HTTP filename from the dhcpd host-block conditional. It falls
# back to looking for autoexec.ipxe over TFTP instead, which silently breaks
# the PXE menu handoff (see git history for the incident this came from).
#
# Files/nuc-00/srv/tftpboot/ipxe.efi is a known-good build (verified against
# this repo's dhcpd.conf host-block iPXE re-chain) with unknown upstream
# provenance — treat replacing it as high-risk and re-verify PXE end-to-end
# if it's ever swapped.
# ---------------------------------------------------------------------------
sudo mkdir -p /srv/tftpboot
sudo cp "${FILES_DIR}/srv/tftpboot/ipxe.efi" /srv/tftpboot/ipxe.efi

# ---------------------------------------------------------------------------
# BIND configuration — copied from this repo's Files/nuc-00/ tree
# ---------------------------------------------------------------------------
sudo cp /etc/named.conf "/etc/named.conf.$(date +%F)" 2>/dev/null || true
sudo cp "${FILES_DIR}/etc/named.conf" /etc/named.conf

sudo mkdir -p /var/lib/named/master /var/lib/named/slave /var/lib/named/dyn
for ZONE_FILE in "${FILES_DIR}"/var/lib/named/master/*; do
  sudo cp "${ZONE_FILE}" "/var/lib/named/master/$(basename "${ZONE_FILE}")"
done
sudo chown -R root:named /var/lib/named/master

sudo named-checkconf /etc/named.conf
for ZONE_FILE in /var/lib/named/master/db.*.kubernerdes.com /var/lib/named/master/db-*.in-addr.arpa; do
  ZONE_NAME=$(basename "${ZONE_FILE}" | sed -e 's/^db\.//' -e 's/^db-//')
  sudo named-checkzone "${ZONE_NAME}" "${ZONE_FILE}"
done

sudo systemctl enable named --now
sudo systemctl status named --no-pager
host -l homelab.kubernerdes.com localhost || true

# ---------------------------------------------------------------------------
# DHCP configuration — copied from this repo's Files/nuc-00/ tree
# ---------------------------------------------------------------------------
sudo cp /etc/dhcpd.conf "/etc/dhcpd.conf.$(date +%F)" 2>/dev/null || true
sudo cp "${FILES_DIR}/etc/dhcpd.conf" /etc/dhcpd.conf
sudo mkdir -p /etc/dhcpd.d/
sudo cp "${FILES_DIR}"/etc/dhcpd.d/*.conf /etc/dhcpd.d/

sudo dhcpd -t -cf /etc/dhcpd.conf

PRIMARY_IFACE=$(ip route | grep default | awk '{print $5}' | head -n1)
sudo sed -i -e "s/DHCPD_INTERFACE=\"ANY\"/DHCPD_INTERFACE=\"${PRIMARY_IFACE}\"/g" /etc/sysconfig/dhcpd

sudo mkdir -p /etc/systemd/system/dhcpd.service.d
printf '[Unit]\nRequires=network-online.target\nAfter=network-online.target\n' \
  | sudo tee /etc/systemd/system/dhcpd.service.d/override.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable dhcpd --now
sudo systemctl status dhcpd --no-pager

# ---------------------------------------------------------------------------
# Firewall
# ---------------------------------------------------------------------------
for PORT in 53 80 443; do sudo firewall-cmd --permanent --zone=public --add-port=${PORT}/tcp; done
for PORT in 53 67 68 69 4011; do sudo firewall-cmd --permanent --zone=public --add-port=${PORT}/udp; done
for SVC in http https dns dhcp tftp; do sudo firewall-cmd --permanent --zone=public --add-service=${SVC}; done
sudo firewall-cmd --reload
sudo firewall-cmd --list-all

# ---------------------------------------------------------------------------
# Time: chrony as a plain client of the SUSE pool (chrony-pool-suse). The
# stock config steps the clock at startup if it's off by more than 1 s
# (makestep 1.0 3). nuc-00 is not the lab's time server on purpose (fewer
# things depend on it); dhcpd hands out Cloudflare's anycast NTP instead
# (option ntp-servers in Files/nuc-00/etc/dhcpd.conf). Until 2026-12-22 nuc-00
# had no time sync and drifted about 4 minutes fast.
# ---------------------------------------------------------------------------
sudo zypper --non-interactive install chrony chrony-pool-suse
sudo systemctl enable --now chronyd
sudo chronyc -n waitsync 6 1 0 5 >/dev/null || echo "WARN: chrony not synced yet; check: chronyc sources" >&2

# ---------------------------------------------------------------------------
# Admin CLI tools used by Scripts/ (and OpenTofu/aws). Pinned to the versions
# on nuc-00 as of 2026-12-22; bump here, re-run, and only what changed is
# reinstalled. No airgap tools (hauler, cosign, crane) on nuc-00, and no
# Docker/Harbor (removed 2026-12-22; Harbor gets its own host).
#   zypper:   kubectl (pkgs.k8s.io), tofu (OpenTofu repo), jq, unzip
#   upstream: aws CLI v2, helm, yq -> /usr/local/bin
# kubectl supports +/-1 minor of the cluster: clusters run 1.34 (apps,
# observability) and 1.36 (Harvester, Rancher), so v1.35 would cover both.
# ---------------------------------------------------------------------------
KUBECTL_MINOR="${KUBECTL_MINOR:-v1.33}"
AWSCLI_VERSION="${AWSCLI_VERSION:-2.38.4}"
HELM_VERSION="${HELM_VERSION:-v3.20.1}"
YQ_VERSION="${YQ_VERSION:-v4.30.1}"

sudo tee /etc/zypp/repos.d/kubernetes.repo >/dev/null <<EOF
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/${KUBECTL_MINOR}/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/${KUBECTL_MINOR}/rpm/repodata/repomd.xml.key
EOF
sudo tee /etc/zypp/repos.d/opentofu.repo >/dev/null <<'EOF'
[opentofu]
name=opentofu
baseurl=https://packages.opentofu.org/opentofu/tofu/rpm_any/rpm_any/$basearch
repo_gpgcheck=1
gpgcheck=1
enabled=1
gpgkey=https://get.opentofu.org/opentofu.gpg
       https://packages.opentofu.org/opentofu/tofu/gpgkey
sslverify=1
sslcacert=/etc/pki/tls/certs/ca-bundle.crt
metadata_expire=300
EOF
# zypper imports both repos' keys (OpenTofu also signs its metadata: repo_gpgcheck=1).
# rpm may still print NOKEY for tofu packages: opentofu.gpg is a binary key that
# rpm --import can't read. The signed repo metadata covers it.
sudo zypper --non-interactive --gpg-auto-import-keys refresh kubernetes opentofu
sudo zypper --non-interactive install kubectl tofu jq unzip

_TOOLS_TMP=$(mktemp -d)
if [[ "$(aws --version 2>/dev/null)" != aws-cli/${AWSCLI_VERSION}\ * ]]; then
  echo "==> aws CLI ${AWSCLI_VERSION}"
  curl -fsSL -o "${_TOOLS_TMP}/awscli.zip" \
    "https://awscli.amazonaws.com/awscli-exe-linux-x86_64-${AWSCLI_VERSION}.zip"
  unzip -q "${_TOOLS_TMP}/awscli.zip" -d "${_TOOLS_TMP}"
  sudo "${_TOOLS_TMP}/aws/install" --update --bin-dir /usr/local/bin --install-dir /usr/local/aws-cli
fi
if ! helm version --template '{{.Version}}' 2>/dev/null | grep -qx "${HELM_VERSION}"; then
  echo "==> helm ${HELM_VERSION}"
  curl -fsSL "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" \
    | tar -xz -C "${_TOOLS_TMP}" linux-amd64/helm
  sudo install -m 0755 "${_TOOLS_TMP}/linux-amd64/helm" /usr/local/bin/helm
fi
if [[ "$(yq --version 2>/dev/null)" != *"version ${YQ_VERSION#v}" ]]; then
  echo "==> yq ${YQ_VERSION}"
  curl -fsSL -o "${_TOOLS_TMP}/yq" \
    "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64"
  sudo install -m 0755 "${_TOOLS_TMP}/yq" /usr/local/bin/yq
fi
rm -rf "${_TOOLS_TMP}"
for t in kubectl tofu jq yq aws helm; do
  printf '    %-8s %s\n' "${t}" "$(command -v "${t}" || echo MISSING)"
done

# ---------------------------------------------------------------------------
# Kubeconfigs: ~/.kube -> /srv/www/.kube, shared with htdocs/kubernerdes.php
# The page runs kubectl as Apache (user wwwrun, group www) against every
# *.kubeconfig there. Owner ${MYUSER}, group www, setgid so new files get
# group www; the scripts write kubeconfigs 640, so only the owner and Apache
# can read them. /srv/www/.kube is outside the DocumentRoot (/srv/www/htdocs).
# ---------------------------------------------------------------------------
sudo install -d -m 2750 -o "${MYUSER}" -g www /srv/www/.kube
if [[ -L "${HOME}/.kube" || ! -e "${HOME}/.kube" ]]; then
  ln -sfn /srv/www/.kube "${HOME}/.kube"
else
  echo "NOTE: ${HOME}/.kube is a real directory; move its kubeconfigs to /srv/www/.kube and link it" >&2
fi

echo
echo "==> nuc-00 infra services (DNS/DHCP/TFTP/PXE-HTTP) installed."
echo "    Next: render and deploy Files/nuc-00/srv/www/htdocs/harvester/harvester/ipxe-menu.tmpl"
echo "    per environment as part of the Day 1 Harvester build."
echo

exit 0
