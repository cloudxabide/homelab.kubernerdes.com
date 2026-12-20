#!/bin/bash
set -euo pipefail

# build_snuc-01.sh — Turn a fresh SLES 15 SP7 install on snuc-01 into the host
# for SUSE Multi-Linux Manager (MLM) 5.2: SCC registration, the Containers
# module and the MLM Server extension, patches, and the MLM tools.
#
# 1. Install the OS with PXE + AutoYaST from nuc-00 (unattended, erases the
#    disk): see Files/nuc-00/srv/www/htdocs/ipxe/autoyast/README.md.
#
# 2. On snuc-01, as root, from the repo served by nuc-00:
#
#      curl -fsSO http://10.10.12.10/homelab.kubernerdes.com/Scripts/snuc-01/build_snuc-01.sh
#      sudo bash build_snuc-01.sh
#
#    It asks for the two registration codes (input hidden) unless they're set
#    in the environment. They never go into git or onto disk:
#      SLES_REGCODE   SUSE Linux Enterprise Server 15 SP7 (on SLES the OS has
#                     its own subscription; only on SL Micro is it bundled)
#      MLM_REGCODE    "SUSE Multi-Linux Manager Server Extension for SLE"
#      SNMP_COMMUNITY read-only community for LibreNMS (10.10.12.12 only;
#                     UDP 161 is opened in firewalld for that address alone)
#
# 3. Deploy MLM itself under its role name, not the node name. It asks for
#    the admin and database passwords, so it isn't run from here:
#
#      sudo mgradm install podman mlm.homelab.kubernerdes.com
#
#    That FQDN becomes MLM's permanent identity (web UI, Salt master, client
#    repo URLs). MLM's docs want it to resolve forward and in reverse.
#
# Safe to re-run: registered products are skipped. The install-ISO repos from
# nuc-00 are left enabled on purpose.

MLM_VERSION="${MLM_VERSION:-5.2}"
MLM_FQDN="${MLM_FQDN:-mlm.homelab.kubernerdes.com}"
LIBRENMS_IP="${LIBRENMS_IP:-10.10.12.12}"   # only SNMP client allowed
# LibreNMS map position, "[lat, lng]" at the end of syslocation. Not stored in
# git (it's a home address): set it when running, e.g. SNMP_LATLNG="[lat, lng]"
SNMP_LATLNG="${SNMP_LATLNG:-}"
ARCH=x86_64
SLES_VERSION=15.7

[ "$(id -u)" -eq 0 ] || { echo "Run as root"; exit 1; }
[ "$(hostname -s)" = "snuc-01" ] || echo "WARNING: this host is $(hostname -s), not snuc-01. Continuing anyway." >&2
grep -q 'VERSION_ID="15.7"' /etc/os-release || { echo "Expected SLES 15 SP7"; exit 1; }

# registered <identifier> <version>: true if SCC reports that product as Registered
registered() {
  SUSEConnect -s 2>/dev/null | python3 -c '
import json, sys
want_id, want_ver = sys.argv[1], sys.argv[2]
ok = any(p.get("identifier") == want_id and p.get("version") == want_ver
         and p.get("status") == "Registered" for p in json.load(sys.stdin))
sys.exit(0 if ok else 1)' "$1" "$2"
}

ask() {  # ask <var> <prompt>: read a secret unless already set
  local var=$1
  if [ -z "${!var:-}" ]; then read -r -s -p "$2: " "${var?}"; echo; fi
  [ -n "${!var}" ] || { echo "$var is required"; exit 1; }
}

echo "### SCC: SLES ${SLES_VERSION}"
if registered SLES "${SLES_VERSION}"; then
  echo "already registered"
else
  ask SLES_REGCODE "SLES 15 SP7 registration code"
  SUSEConnect -r "${SLES_REGCODE}"
fi

echo "### SCC: Containers module"
registered sle-module-containers "${SLES_VERSION}" \
  && echo "already active" \
  || SUSEConnect -p "sle-module-containers/${SLES_VERSION}/${ARCH}"

echo "### SCC: Multi-Linux Manager Server Extension for SLE ${MLM_VERSION}"
if registered Multi-Linux-Manager-Server-SLE "${MLM_VERSION}"; then
  echo "already registered"
else
  ask MLM_REGCODE "MLM Server Extension for SLE registration code"
  SUSEConnect -p "Multi-Linux-Manager-Server-SLE/${MLM_VERSION}/${ARCH}" -r "${MLM_REGCODE}"
fi
unset SLES_REGCODE MLM_REGCODE

echo "### Patches"
for _ in 1 2 3; do   # 103: zypper updated itself, run again
  rc=0; zypper --non-interactive patch --auto-agree-with-licenses --with-interactive || rc=$?
  [ "$rc" -ne 103 ] && break
done
case "$rc" in 0|102) ;; *) echo "zypper patch failed (rc=$rc)"; exit "$rc";; esac

echo "### MLM tools"
zypper --non-interactive install mgradm mgrctl

echo "### SNMP: read-only for LibreNMS (${LIBRENMS_IP}) only"
if grep -q "^rocommunity .* ${LIBRENMS_IP}\$" /etc/snmp/snmpd.conf 2>/dev/null; then
  echo "already configured"
else
  ask SNMP_COMMUNITY "SNMP read-only community for LibreNMS"
  zypper --non-interactive install net-snmp
  [ -f /etc/snmp/snmpd.conf.orig ] || cp -p /etc/snmp/snmpd.conf /etc/snmp/snmpd.conf.orig
  cat > /etc/snmp/snmpd.conf <<CONF
# snmpd on snuc-01 (SUSE Multi-Linux Manager): read-only for LibreNMS only.
# Written by Scripts/snuc-01/build_snuc-01.sh; stock config in snmpd.conf.orig.
syslocation homelab · snuc-01 (SNUC EES24e2Fr8) · SUSE Multi-Linux Manager${SNMP_LATLNG:+, ${SNMP_LATLNG}}
syscontact  homelab admin
rocommunity ${SNMP_COMMUNITY} ${LIBRENMS_IP}
rocommunity ${SNMP_COMMUNITY} 127.0.0.1
CONF
  chmod 0600 /etc/snmp/snmpd.conf
  unset SNMP_COMMUNITY
fi
systemctl enable --now snmpd
firewall-cmd -q --permanent --zone=public \
  --add-rich-rule="rule family=\"ipv4\" source address=\"${LIBRENMS_IP}/32\" port port=\"161\" protocol=\"udp\" accept" || true
firewall-cmd -q --reload

echo "### DNS check for ${MLM_FQDN}"
getent hosts "${MLM_FQDN}" || echo "WARNING: ${MLM_FQDN} does not resolve" >&2
ip=$(getent ahostsv4 "${MLM_FQDN}" | awk 'NR==1{print $1}')
[ -n "$ip" ] && echo "reverse of ${ip}: $(getent hosts "$ip" | awk '{print $2}')"

echo
if zypper needs-rebooting >/dev/null 2>&1; then
  echo "Done. No reboot needed."
else
  echo "Done. REBOOT before deploying MLM (kernel or core libraries updated)."
fi
echo "Next: sudo mgradm install podman ${MLM_FQDN}"
