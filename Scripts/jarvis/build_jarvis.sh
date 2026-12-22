#!/bin/bash
set -euo pipefail

# build_jarvis.sh — Prepare a fresh, headless SLES 16 VM on nuc-00 to take
# over from the physical jarvis (gen10 NUC): users, nginx HTTPS front for
# Hermes, firewalld, guest agent. Hermes is then installed fresh, and its
# config/integrations copied over by Scripts/jarvis/migrate_hermes_config.sh.
#
# 1. Create the VM on nuc-00 with its fixed MAC 52:54:00:0a:0c:fa (bytes
#    0a:0c:fa = 10.12.250). Until cutover, dhcpd still reserves .250 for the
#    physical jarvis, so the VM gets a pool address; the cutover steps
#    printed by migrate_hermes_config.sh move it to .250:
#
#      sudo mkdir -p /var/lib/libvirt/images/jarvis
#      sudo virt-install --name jarvis --memory 8192 --vcpus 4 --cpu host-passthrough \
#        --disk path=/var/lib/libvirt/images/jarvis/jarvis.qcow2,size=80,format=qcow2,bus=virtio \
#        --cdrom /var/lib/libvirt/images/SLES-16.1-Full-x86_64-GM2.install.iso \
#        --network network=virbr0,model=virtio,mac=52:54:00:0a:0c:fa --osinfo detect=on,require=off \
#        --channel unix,target.type=virtio,target.name=org.qemu.guest_agent.0 \
#        --graphics vnc,listen=127.0.0.1 --noautoconsole
#      sudo virsh autostart jarvis
#
#    Install SLES 16.1: no desktop (minimal/server), register it (nginx comes
#    from the SLE repos), and create the user jradtke.
#
# 2. On the VM, as root, from the repo served by nuc-00:
#
#      curl -fsSO http://10.10.12.10/homelab.kubernerdes.com/Scripts/jarvis/build_jarvis.sh
#      sudo bash build_jarvis.sh
#
# 3. Install Hermes as jradtke, then run Scripts/jarvis/migrate_hermes_config.sh
#    on nuc-00 (see its header).
#
# Safe to re-run.

REPO_BASE="${REPO_BASE:-http://10.10.12.10/homelab.kubernerdes.com}"
HERMES_USER="${HERMES_USER:-jradtke}"
HERMES_UID="${HERMES_UID:-2025}"   # same UID as on the physical jarvis
CERT_DIR=/etc/nginx/ssl/homelab.kubernerdes.com

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }

echo "### Hostname"
hostnamectl set-hostname jarvis

echo "### Route to the AWS VPC via ts-onprem (Tailscale subnet router)"
# jarvis is statically addressed in NetworkManager, so it never gets dhcpd's
# option 121 route; add it to the connection that holds the default route.
AWS_VPC_ROUTE="${AWS_VPC_ROUTE:-172.18.0.0/16 10.10.12.14}"
NM_DEV="$(ip -4 route show default | awk '{print $5; exit}')"
NM_CONN="$(nmcli -g GENERAL.CONNECTION device show "$NM_DEV")"
nmcli -g ipv4.routes connection show "$NM_CONN" | grep -qF "${AWS_VPC_ROUTE}" \
  || { nmcli connection modify "$NM_CONN" +ipv4.routes "$AWS_VPC_ROUTE"; nmcli device reapply "$NM_DEV"; }

echo "### Packages"
zypper --non-interactive --quiet refresh
zypper --non-interactive --quiet install --no-recommends \
  nginx firewalld qemu-guest-agent tar rsync curl policycoreutils
systemctl enable --now qemu-guest-agent firewalld

echo "### mansible (nuc-00's admin user: cert pushes, migration)"
id mansible &>/dev/null || useradd -m -G wheel mansible
echo 'mansible ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/mansible-nopasswd-all
chmod 0440 /etc/sudoers.d/mansible-nopasswd-all
install -d -m 0700 -o mansible -g mansible /home/mansible/.ssh
# the public key of nuc-00's mansible, as used in the repo's cloud-init templates
curl -fsS "${REPO_BASE}/Files/CloudConfigurationTemplates/sl-micro-6-generic.yaml" \
  | grep -o 'ssh-rsa [^ ]* mansible@nuc-00' | head -1 > /tmp/mansible.pub
[ -s /tmp/mansible.pub ] || { echo "could not fetch mansible's public key"; exit 1; }
touch /home/mansible/.ssh/authorized_keys
grep -qxF "$(cat /tmp/mansible.pub)" /home/mansible/.ssh/authorized_keys \
  || cat /tmp/mansible.pub >> /home/mansible/.ssh/authorized_keys
rm -f /tmp/mansible.pub
chown mansible:mansible /home/mansible/.ssh/authorized_keys
chmod 0600 /home/mansible/.ssh/authorized_keys
restorecon -R /home/mansible/.ssh

echo "### ${HERMES_USER} (runs Hermes as a user service)"
if ! id "$HERMES_USER" &>/dev/null; then
  if getent passwd "$HERMES_UID" >/dev/null; then useradd -m -G wheel "$HERMES_USER"
  else useradd -m -u "$HERMES_UID" -G wheel "$HERMES_USER"; fi
fi
# keep the user manager (and hermes-gateway.service) running without a login
loginctl enable-linger "$HERMES_USER"

echo "### nginx (HTTPS front for Hermes on 127.0.0.1:9120)"
curl -fsS -o /etc/nginx/vhosts.d/hermes.conf \
  "${REPO_BASE}/Files/jarvis/etc/nginx/vhosts.d/hermes.conf"
install -d -m 0700 "$CERT_DIR"
if [ ! -s "${CERT_DIR}/fullchain.pem" ]; then
  # placeholder so nginx starts; nuc-00's jarvis-cert-deploy replaces it
  openssl req -x509 -nodes -newkey rsa:2048 -days 30 -subj "/CN=jarvis.homelab.kubernerdes.com" \
    -keyout "${CERT_DIR}/privkey.pem" -out "${CERT_DIR}/fullchain.pem" 2>/dev/null
  chmod 0600 "${CERT_DIR}/privkey.pem"
fi
setsebool -P httpd_can_network_connect 1
# SLES 16: nginx's first start fails on /run/nginx.pid (EACCES, no AVC)
# until the SELinux policy is rebuilt; even then the first start can still
# fail once (seen 2026-12-03), so retry after a second rebuild
semodule -B
nginx -t
systemctl enable --now nginx || { semodule -B; sleep 2; systemctl restart nginx; }
systemctl reload nginx

echo "### firewalld (same rules as the physical jarvis)"
for r in \
  'rule family="ipv4" source address="10.10.12.0/22" service name="http" accept' \
  'rule family="ipv4" source address="10.10.12.0/22" service name="https" accept' \
  'rule family="ipv4" source address="192.168.0.0/22" service name="http" accept' \
  'rule family="ipv4" source address="192.168.0.0/22" service name="https" accept' \
  'rule family="ipv4" source address="192.168.0.0/22" port port="9120" protocol="tcp" accept'
do
  firewall-cmd --permanent --query-rich-rule="$r" >/dev/null || firewall-cmd --permanent --add-rich-rule="$r"
done
firewall-cmd --reload

echo
echo "### Done. This VM's address: $(hostname -I)"
echo "Next: install Hermes as ${HERMES_USER}, then on nuc-00: Scripts/jarvis/migrate_hermes_config.sh <this VM's address>"
