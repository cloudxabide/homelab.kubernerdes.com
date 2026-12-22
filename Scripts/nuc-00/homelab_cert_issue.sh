#!/bin/bash
set -euo pipefail

# homelab_cert_issue.sh — Issue the Let's Encrypt wildcard for the homelab
# infrastructure (homelab.kubernerdes.com + *.homelab.kubernerdes.com) and push
# it to the homelab hosts that use it. Run on nuc-00 as mansible.
#
#   Scripts/nuc-00/homelab_cert_issue.sh
#   STAGING=1 Scripts/nuc-00/homelab_cert_issue.sh   # test run
#
# The homelab hosts (jarvis, and later mlm, librenms, ...) live on 10.10.12.0/22
# and outlast any one ENVIRONMENT, so they get their own lineage instead of
# borrowing an environment's wildcard (rebuilding prime never touches them).
#
# Same mechanism as harvester_cert_issue.sh: certbot with a DNS-01 challenge in
# Route 53 (the names only resolve inside the lab, so HTTP-01 can't work). Only
# the _acme-challenge TXT record goes to Route 53; the A records stay in BIND on
# nuc-00. No renew_hook is stored for this lineage: renewals run every script in
# /etc/letsencrypt/renewal-hooks/deploy/, and each homelab hook acts only on
# homelab.kubernerdes.com (cluster-cert-deploy finds no homelab-* kubeconfigs
# and does nothing). Those directory hooks don't run on a first issue, so this
# script runs them itself.
#
# Prerequisites (on nuc-00): /root/.aws/credentials with Route 53 rights for the
# kubernerdes.com hosted zone (same as harvester_cert_issue.sh).
#
# Optional:
#   ACME_EMAIL — Let's Encrypt account email for expiry notices (none by default)
#   STAGING=1  — Let's Encrypt staging CA (untrusted certs, generous rate limits)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CERT_NAME="homelab.kubernerdes.com"
HOOK_DIR="/etc/letsencrypt/renewal-hooks/deploy"
# deploy hooks for homelab hosts (each one ignores other lineages)
HOOKS=(jarvis-cert-deploy)

echo "==> Installing certbot and the Route 53 plugin"
sudo zypper --non-interactive install --no-recommends \
  python3-certbot python3-certbot-dns-route53 certbot-systemd-timer >/dev/null
sudo systemctl enable --now certbot-renew.timer 2>/dev/null \
  || echo "    WARN: certbot-renew.timer not found — check: systemctl list-timers | grep certbot"

sudo test -r /root/.aws/credentials \
  || { echo "ERROR: /root/.aws/credentials missing — see Prerequisites" >&2; exit 1; }

echo "==> Installing deploy hooks in ${HOOK_DIR}"
sudo install -d -m 0755 "${HOOK_DIR}"
for h in "${HOOKS[@]}"; do
  sudo install -m 0755 "${SCRIPT_DIR}/${h}" "${HOOK_DIR}/${h}"
  echo "    ${h}"
done

CERTBOT_ARGS=(certonly --non-interactive --agree-tos
  --dns-route53
  --cert-name "${CERT_NAME}"
  -d "${CERT_NAME}" -d "*.${CERT_NAME}")
if [[ -n "${ACME_EMAIL:-}" ]]; then
  CERTBOT_ARGS+=(--email "${ACME_EMAIL}")
else
  CERTBOT_ARGS+=(--register-unsafely-without-email)
fi
if [[ "${STAGING:-0}" == "1" ]]; then
  CERTBOT_ARGS+=(--staging --break-my-certs --force-renewal)
fi

echo "==> Requesting ${CERT_NAME} + *.${CERT_NAME}${STAGING:+ (staging)}"
sudo certbot "${CERTBOT_ARGS[@]}"
sudo openssl x509 -noout -subject -issuer -enddate -in "/etc/letsencrypt/live/${CERT_NAME}/cert.pem" | sed 's/^/    /'

echo "==> Pushing to the homelab hosts"
for h in "${HOOKS[@]}"; do
  sudo "${HOOK_DIR}/${h}" "${CERT_NAME}"
done

echo
echo "==> Done. Check: curl -sI https://jarvis.${CERT_NAME} | head -1"
