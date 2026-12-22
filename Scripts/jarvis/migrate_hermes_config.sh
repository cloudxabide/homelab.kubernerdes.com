#!/bin/bash
set -euo pipefail

# migrate_hermes_config.sh — Move Hermes's configuration and integrations from
# the physical jarvis to the new jarvis VM, then cut Hermes over.
# Content (sessions, cron output, caches, kanban, logs) is not moved: Hermes on
# jarvis is treated as ephemeral; a fresh install is the base.
#
# What carries over (Hermes home, ~jradtke/.hermes):
#   config.yaml               model: custom endpoint on spark-e
#                             (http://10.10.12.251:8000/v1, nemotron), fallback
#                             Gemini, webapp on 0.0.0.0:9120 + dashboard auth
#   .env                      Slack bot/app tokens + home channel, GEMINI_API_KEY
#   auth.json                 provider logins (Nous) and credential pool
#   gateway-connections.json  gateway client connections
# Optional: MIGRATE_MEMORIES=1 also copies memories/MEMORY.md.
# Secrets stream jarvis -> nuc-00 (memory only) -> VM; never via the repo.
#
# Prerequisites:
#   1. VM built with Scripts/jarvis/build_jarvis.sh (on a pool address for now).
#   2. Hermes installed on the VM as jradtke (exit the setup wizard early; the
#      config copied here replaces whatever it wrote):
#        ssh <vm>; sudo -iu jradtke
#        curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash
#
# Usage (on nuc-00, as mansible):
#   Scripts/jarvis/migrate_hermes_config.sh <vm-pool-ip> [<old-jarvis-ip>]
#
# Slack: the gateway connects out with the app token (Socket Mode), so two
# running gateways would both answer. The old one is stopped and disabled
# right before the new one starts.

NEW="${1:?usage: $0 <vm-pool-ip> [<old-jarvis-ip>]}"
OLD="${2:-10.10.12.250}"
HUSER="${HERMES_USER:-jradtke}"
SSH_KEY="${SSH_KEY:-${HOME}/.ssh/id_rsa-kubernerdes}"
FILES=(config.yaml .env auth.json gateway-connections.json)
[[ "${MIGRATE_MEMORIES:-0}" == 1 ]] && FILES+=(memories/MEMORY.md)

SSH=(ssh -i "$SSH_KEY" -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new)
old() { "${SSH[@]}" "mansible@${OLD}" "$@"; }
new() { "${SSH[@]}" "mansible@${NEW}" "$@"; }
new_tty() { "${SSH[@]}" -t "mansible@${NEW}" "$@"; }   # for steps that may prompt
# run a command as the Hermes user, with its systemd --user manager reachable
as_user() { echo "sudo -n -u ${HUSER} env XDG_RUNTIME_DIR=/run/user/\$(id -u ${HUSER}) bash -lc '$1'"; }

echo "### Checking both hosts"
old "sudo -n true" || { echo "cannot sudo on old jarvis ${OLD}"; exit 1; }
new "sudo -n true" || { echo "cannot sudo on VM ${NEW} (run build_jarvis.sh first)"; exit 1; }
[[ "$(new hostname)" == "jarvis" ]] || { echo "${NEW} is not the jarvis VM"; exit 1; }
new "$(as_user 'command -v hermes')" >/dev/null \
  || { echo "Hermes is not installed for ${HUSER} on ${NEW} (see Prerequisites)"; exit 1; }

echo "### Stopping Hermes on the old jarvis (${OLD})"
old "$(as_user 'systemctl --user disable --now hermes-gateway.service')" || true

echo "### Copying config: ${FILES[*]}"
H="/home/${HUSER}/.hermes"
new "$(as_user 'systemctl --user stop hermes-gateway.service 2>/dev/null; true')"
new "sudo -n bash -c 'cd ${H} && for f in ${FILES[*]}; do [ -e \"\$f\" ] && cp -p \"\$f\" \"\$f.pre-migrate\"; done; true'"
old "sudo -n tar -C ${H} -cf - ${FILES[*]}" \
  | new "sudo -n tar -C ${H} --no-same-owner -xf - \
         && sudo -n chown -R ${HUSER}:${HUSER} ${H} \
         && sudo -n chmod 600 ${H}/.env ${H}/auth.json ${H}/config.yaml ${H}/gateway-connections.json \
         && sudo -n restorecon -R ${H}"

echo "### Installing and starting the gateway service on the VM"
# a newer Hermes may migrate the copied config.yaml (_config_version) on start
new_tty "$(as_user 'hermes gateway install && hermes gateway restart')"
sleep 5
new "$(as_user 'hermes gateway status')" || true
code="$(new "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9120/" || true)"
echo "    webapp on VM :9120 -> HTTP ${code}"

cat <<EOF

### Hermes now runs on the VM (${NEW}). Cutover to 10.10.12.250:
  1. Power off the physical jarvis:   ssh mansible@${OLD} sudo poweroff
  2. On nuc-00, deploy DHCP (jarvis -> VM MAC 52:54:00:0a:0c:fa; NUC MAC -> nuc-07):
       sudo cp Files/nuc-00/etc/dhcpd.d/dhcpd-hosts.conf Files/nuc-00/etc/dhcpd.d/dhcpd-prime.conf /etc/dhcpd.d/
       sudo dhcpd -t -cf /etc/dhcpd.conf && sudo systemctl restart dhcpd
  3. Move the VM onto .250:           sudo virsh reboot jarvis
  4. Forget the old host key, then push the cert (the hook uses accept-new):
       ssh-keygen -R 10.10.12.250; ssh-keygen -R jarvis.homelab.kubernerdes.com
       sudo /etc/letsencrypt/renewal-hooks/deploy/jarvis-cert-deploy homelab.kubernerdes.com
  5. Check:  curl -sI https://hermes.homelab.kubernerdes.com | head -1   and a Slack message.
EOF
