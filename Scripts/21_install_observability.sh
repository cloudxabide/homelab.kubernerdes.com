#!/bin/bash
set -euo pipefail

# 21_install_observability.sh — Deploy SUSE Observability
#
# Run from nuc-00 with KUBECONFIG pointing to the observability cluster.
#
# Prerequisites:
#   - Rancher Manager up and the observability cluster provisioned from it
#   - KUBECONFIG_RANCHER at ~/.kube/${ENVIRONMENT}-rancher.kubeconfig
#     (Scripts/10_install_rancher_manager.sh saves this automatically)
#   - O11Y_LICENSE environment variable set (SUSE Observability license key)
#     export O11Y_LICENSE=<your-license-key>
#   - O11Y_AI (optional): assistant (default) | mcp | off. "assistant" needs
#     O11Y_ANTHROPIC_API_KEY (stored as a Secret; reused on later runs). See
#     the "AI Assistant + MCP server" section below.
#   - O11Y_ADMIN_PASSWORD (optional): password for the UI 'admin' user,
#     plaintext or a bcrypt hash. Unset = the chart generates a random one
#     (printed in baseConfig_values.yaml) and a NEW one on every re-run.
#
# Change the password after install (bcrypt hash, no values regeneration):
#   HASH=$(htpasswd -nbBC 10 "" '<new-password>' | tr -d ':\n')
#   helm upgrade suse-observability suse-observability/suse-observability \
#     -n suse-observability --reuse-values \
#     --set-literal stackstate.authentication.adminPassword="${HASH}"
#
# The observability cluster is provisioned by Rancher (Harvester node driver
# for onprem, Amazon EC2 node driver for aws) and its kubeconfig always comes
# through Rancher. With OBS_LOCATION=onprem this script also creates the
# Harvester IP pool + load balancer that answers on OBS_VIP (the address
# OBS_HOSTNAME resolves to); it needs KUBECONFIG_HARVESTER for that. Override
# OBS_VM_NAMESPACE / OBS_VM_LABEL_KEY / OBS_VM_LABEL_VALUE if the VMs live
# elsewhere or carry different labels.
#
# Storage domains (onprem): observability runs in OBS_NODE_GEN (gen13). Before
# the install the script checks that the VMs, their disks and the guest's
# default StorageClass are all in that domain, and stops if not (the
# Rancher machine pool needs Node Scheduling nuc-gen=gen13 and a -gen13-3r
# image). After the install it checks the chart's volumes landed there too.
#
# Reference:
#   https://docs.stackstate.com/

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=env.sh
source "${SCRIPT_DIR}/env.sh"

[ -z "${O11Y_LICENSE:-}" ] && { echo "ERROR: O11Y_LICENSE is not set."; exit 1; }

# ---------------------------------------------------------------------------
# Validate Rancher Manager kubeconfig
# Observability is provisioned by Rancher (not imported), so its kubeconfig
# is fetched via the Rancher v3 API — no SSH to obs nodes required.
# ---------------------------------------------------------------------------
if [[ ! -f "${KUBECONFIG_RANCHER}" ]]; then
  echo "ERROR: Rancher kubeconfig not found: ${KUBECONFIG_RANCHER}" >&2
  echo "       Run Scripts/10_install_rancher_manager.sh first." >&2
  exit 1
fi
if ! kubectl --kubeconfig "${KUBECONFIG_RANCHER}" get nodes &>/dev/null; then
  echo "ERROR: Cannot connect to Rancher management cluster using ${KUBECONFIG_RANCHER}" >&2
  echo "       Check that the kubeconfig is valid and the cluster is reachable." >&2
  exit 1
fi

# ---------------------------------------------------------------------------
# Retrieve kubeconfig via Rancher management cluster CRDs
# KUBECONFIG_RANCHER is the RKE2 admin cert-based kubeconfig (not a Rancher
# UI token), so we use kubectl against the management cluster directly rather
# than the Rancher v3 REST API.
# ---------------------------------------------------------------------------
echo "==> Fetching observability kubeconfig from Rancher Manager (cluster: ${OBS_RANCHER_CLUSTER_NAME})..."

MGMT_CLUSTER_ID=$(kubectl --kubeconfig "${KUBECONFIG_RANCHER}" \
  get clusters.provisioning.cattle.io "${OBS_RANCHER_CLUSTER_NAME}" \
  -n fleet-default \
  -o jsonpath='{.status.clusterName}' 2>/dev/null || true)

if [[ -z "${MGMT_CLUSTER_ID}" ]]; then
  echo "ERROR: Cluster '${OBS_RANCHER_CLUSTER_NAME}' not found in fleet-default namespace" >&2
  echo "       Check OBS_RANCHER_CLUSTER_NAME matches the cluster name in the Rancher UI." >&2
  exit 1
fi

mkdir -p "${HOME}/.kube"
kubectl --kubeconfig "${KUBECONFIG_RANCHER}" \
  get secret -n fleet-default "${OBS_RANCHER_CLUSTER_NAME}-kubeconfig" \
  -o jsonpath='{.data.value}' | base64 -d > "${KUBECONFIG_OBS}"

# The secret's kubeconfig points to Rancher's internal ClusterIP; rewrite
# the server URL to the external hostname so nuc-00 can reach it.
# Also replace certificate-authority-data with insecure-skip-tls-verify
# until a CA is integrated — Rancher's dynamiclistener-ca is self-signed.
sed -i \
  -e "s|server:.*|server: https://${RANCHER_HOSTNAME}/k8s/clusters/${MGMT_CLUSTER_ID}|" \
  -e "s|certificate-authority-data:.*|insecure-skip-tls-verify: true|" \
  "${KUBECONFIG_OBS}"
# 640: owner + group only. ~/.kube on nuc-00 is /srv/www/.kube, setgid group www
# (Apache's group), so htdocs/kubernerdes.php can read it and nobody else can.
chmod 0640 "${KUBECONFIG_OBS}"

export KUBECONFIG="${KUBECONFIG_OBS}"
echo "==> Observability cluster nodes:"
kubectl get nodes

# ---------------------------------------------------------------------------
# Harvester IP pool + load balancer for OBS_VIP (onprem only)
# OBS_HOSTNAME resolves to OBS_VIP; nothing in the guest cluster announces
# it, so Harvester's LB fronts the observability VMs (same pattern as
# lb-rancher in 08_create_rancher_vms.sh). Every node is
# control-plane+etcd+worker, so one LB carries ingress and API ports.
# ---------------------------------------------------------------------------
if [[ "${OBS_LOCATION}" == "onprem" ]]; then
  OBS_VM_NAMESPACE="${OBS_VM_NAMESPACE:-vms-observability}"
  OBS_VM_LABEL_KEY="${OBS_VM_LABEL_KEY:-guestcluster.harvesterhci.io/name}"
  OBS_VM_LABEL_VALUE="${OBS_VM_LABEL_VALUE:-${OBS_RANCHER_CLUSTER_NAME}}"
  OBS_IPPOOL_NAME="ippool-observability"
  OBS_LB_NAME="lb-observability"
  HK=(kubectl --kubeconfig "${KUBECONFIG_HARVESTER}" --context local)

  if ! "${HK[@]}" get namespace "${OBS_VM_NAMESPACE}" &>/dev/null; then
    echo "ERROR: can't reach Harvester via ${KUBECONFIG_HARVESTER}, or namespace" >&2
    echo "       ${OBS_VM_NAMESPACE} doesn't exist (set OBS_VM_NAMESPACE)." >&2
    exit 1
  fi

  # Reuse what's already there (e.g. made by hand in the UI): Harvester rejects
  # a second pool overlapping OBS_VIP, and a single-address pool's IP can only
  # be allocated to one load balancer.
  existing_pool=$("${HK[@]}" get ippools.loadbalancer.harvesterhci.io -o json | python3 -c '
import ipaddress, json, sys
vip = ipaddress.ip_address(sys.argv[1])
for p in json.load(sys.stdin)["items"]:
    for r in p["spec"].get("ranges", []):
        net = ipaddress.ip_network(r["subnet"], strict=False)
        lo = ipaddress.ip_address(r["rangeStart"]) if r.get("rangeStart") else net.network_address
        hi = ipaddress.ip_address(r["rangeEnd"]) if r.get("rangeEnd") else net.broadcast_address
        if lo <= vip <= hi:
            print(p["metadata"]["name"]); sys.exit(0)
' "${OBS_VIP}")
  if [[ -n "${existing_pool}" ]]; then
    OBS_IPPOOL_NAME="${existing_pool}"
    echo "==> Harvester IP pool ${OBS_IPPOOL_NAME} already covers ${OBS_VIP} — reusing it"
  fi
  existing_lb=$("${HK[@]}" get loadbalancers.loadbalancer.harvesterhci.io -n "${OBS_VM_NAMESPACE}" -o json \
    | jq -r --arg ip "${OBS_VIP}" --arg pool "${OBS_IPPOOL_NAME}" \
        '.items[] | select(.status.address == $ip or .spec.ipPool == $pool) | .metadata.name' | head -1)
  if [[ -n "${existing_lb}" ]]; then
    OBS_LB_NAME="${existing_lb}"
    ports=$("${HK[@]}" get loadbalancer "${OBS_LB_NAME}" -n "${OBS_VM_NAMESPACE}" -o jsonpath='{.spec.listeners[*].port}')
    echo "==> Harvester load balancer ${OBS_LB_NAME} already serves ${OBS_VIP} — reusing it as-is (listeners: ${ports:-none})"
    for p in 80 443; do
      [[ " ${ports} " == *" ${p} "* ]] || echo "WARN: ${OBS_LB_NAME} has no listener on ${p}; the UI at ${OBS_HOSTNAME} needs 80/443" >&2
    done
  fi

  if [[ -z "${existing_pool}" ]]; then
  echo "==> Harvester IP pool ${OBS_IPPOOL_NAME} (${OBS_VIP})"
  "${HK[@]}" apply -f - <<EOF
apiVersion: loadbalancer.harvesterhci.io/v1beta1
kind: IPPool
metadata:
  name: ${OBS_IPPOOL_NAME}
spec:
  ranges:
    - subnet: ${SUBNET_CIDR}
      gateway: ${GATEWAY}
      rangeStart: ${OBS_VIP}
      rangeEnd: ${OBS_VIP}
  selector: {}
EOF
  fi

  if [[ -z "${existing_lb}" ]]; then
  echo "==> Harvester load balancer ${OBS_LB_NAME} on pool ${OBS_IPPOOL_NAME}"
  "${HK[@]}" apply -f - <<EOF
apiVersion: loadbalancer.harvesterhci.io/v1beta1
kind: LoadBalancer
metadata:
  name: ${OBS_LB_NAME}
  namespace: ${OBS_VM_NAMESPACE}
spec:
  workloadType: vm
  ipam: pool
  ipPool: ${OBS_IPPOOL_NAME}
  backendServerSelector:
    ${OBS_VM_LABEL_KEY}:
      - ${OBS_VM_LABEL_VALUE}
  healthCheck:
    port: 9345
    periodSeconds: 5
    timeoutSeconds: 3
    successThreshold: 1
    failureThreshold: 3
  listeners:
    - name: http
      port: 80
      backendPort: 80
      protocol: TCP
    - name: https
      port: 443
      backendPort: 443
      protocol: TCP
    - name: k8s-api
      port: 6443
      backendPort: 6443
      protocol: TCP
    - name: rke2-services
      port: 9345
      backendPort: 9345
      protocol: TCP
EOF
  fi

  # An LB with no matching backends still gets an address, so check both.
  LB_ADDR="" LB_BACKENDS=""
  for _ in $(seq 1 24); do
    LB_ADDR=$("${HK[@]}" get loadbalancer "${OBS_LB_NAME}" -n "${OBS_VM_NAMESPACE}" -o jsonpath='{.status.address}' 2>/dev/null || true)
    LB_BACKENDS=$("${HK[@]}" get loadbalancer "${OBS_LB_NAME}" -n "${OBS_VM_NAMESPACE}" -o jsonpath='{.status.backendServers}' 2>/dev/null || true)
    [[ -n "${LB_ADDR}" && -n "${LB_BACKENDS}" && "${LB_BACKENDS}" != "[]" ]] && break
    sleep 5
  done
  echo "    address=${LB_ADDR:-<none>} backends=${LB_BACKENDS:-<none>}"
  if [[ -z "${LB_BACKENDS}" || "${LB_BACKENDS}" == "[]" ]]; then
    echo "WARN: ${OBS_LB_NAME} has no backends — no VM in ${OBS_VM_NAMESPACE} carries" >&2
    echo "      ${OBS_VM_LABEL_KEY}=${OBS_VM_LABEL_VALUE}. Set OBS_VM_LABEL_KEY/VALUE and re-run." >&2
  fi
fi

# ---------------------------------------------------------------------------
# Storage domains (onprem; see DeepDive/Storage_Domains.md)
# Observability is a workload, so VMs, root disks and data live in one
# domain, OBS_NODE_GEN (gen13). This script sets no storage itself, but:
#   - the VMs come from Rancher's machine pool: its Node Scheduling must
#     require homelab.kubernerdes.com/nuc-gen=OBS_NODE_GEN, and its image
#     must end in -<gen>-... (the image's class sets the root disk's domain)
#   - every chart PVC goes through the guest's default StorageClass (Harvester
#     CSI), backed by its hostStorageClass parameter or Harvester's default
#     class. In strict mode a class with no domain leaves every volume Pending.
# Stops on a mismatch unless OBS_IGNORE_STORAGE_DOMAINS=1.
# ---------------------------------------------------------------------------
OBS_NODE_GEN="${OBS_NODE_GEN:-gen13}"
# obs_domain_check: prints findings; returns 1 if anything is outside OBS_NODE_GEN
obs_domain_check() {
  local bad=0 vmi node g pvc sc tag gsc prov host htag
  while read -r vmi node; do
    [[ -z "${vmi}" ]] && continue
    g=$("${HK[@]}" get node "${node}" -o jsonpath='{.metadata.labels.homelab\.kubernerdes\.com/nuc-gen}' 2>/dev/null || true)
    if [[ "${g}" == "${OBS_NODE_GEN}" ]]; then echo "    VM ${vmi}: on ${node} (${g}) — ok"
    else echo "    VM ${vmi}: on ${node} (${g:-?}), not ${OBS_NODE_GEN}" >&2; bad=1; fi
  done < <("${HK[@]}" get vmi -n "${OBS_VM_NAMESPACE}" -l "${OBS_VM_LABEL_KEY}=${OBS_VM_LABEL_VALUE}" \
             -o jsonpath='{range .items[*]}{.metadata.name} {.status.nodeName}{"\n"}{end}')
  # every Harvester volume in the VM namespace: root disks and guest CSI volumes
  while read -r pvc sc; do
    [[ -z "${pvc}" ]] && continue
    tag=$("${HK[@]}" get storageclass "${sc}" -o jsonpath='{.parameters.nodeSelector}' 2>/dev/null || true)
    if [[ "${tag}" == "${OBS_NODE_GEN}" ]]; then echo "    volume ${pvc}: ${sc} (${tag}) — ok"
    else echo "    volume ${pvc}: ${sc} (domain ${tag:-none}), not ${OBS_NODE_GEN}" >&2; bad=1; fi
  done < <("${HK[@]}" get pvc -n "${OBS_VM_NAMESPACE}" \
             -o jsonpath='{range .items[*]}{.metadata.name} {.spec.storageClassName}{"\n"}{end}')
  # guest default class -> Harvester host class -> domain
  gsc=$(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | head -1)
  if [[ -z "${gsc}" ]]; then
    echo "    guest cluster has no default StorageClass: the chart's PVCs would stay Pending" >&2; bad=1
  else
    prov=$(kubectl get storageclass "${gsc}" -o jsonpath='{.provisioner}')
    host=$(kubectl get storageclass "${gsc}" -o jsonpath='{.parameters.hostStorageClass}')
    [[ -z "${host}" ]] && host=$("${HK[@]}" get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | head -1)
    htag=$("${HK[@]}" get storageclass "${host}" -o jsonpath='{.parameters.nodeSelector}' 2>/dev/null || true)
    if [[ "${prov}" == "driver.harvesterhci.io" && "${htag}" == "${OBS_NODE_GEN}" ]]; then
      echo "    guest default class ${gsc} -> Harvester ${host} (${htag}) — ok"
    else
      echo "    guest default class ${gsc} (${prov}) -> Harvester ${host:-?} (domain ${htag:-none}), not ${OBS_NODE_GEN}" >&2; bad=1
    fi
  fi
  return "${bad}"
}

if [[ "${OBS_LOCATION}" == "onprem" && -n "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo "==> Storage domain check (observability belongs in ${OBS_NODE_GEN})"
  if ! obs_domain_check; then
    cat >&2 <<EOF
ERROR: observability is (partly) outside storage domain ${OBS_NODE_GEN}. Fix it in Rancher
       (cluster ${OBS_RANCHER_CLUSTER_NAME} -> machine pool -> Harvester config), then re-provision:
         - Node Scheduling: required, homelab.kubernerdes.com/nuc-gen In ${OBS_NODE_GEN}
         - Image: one ending -${OBS_NODE_GEN}-3r (its class sets the root disk's domain)
       and keep the guest's default StorageClass on Harvester's default (${STORAGE_DOMAIN_DEFAULT_CLASS:-?})
       or set its hostStorageClass to a ${OBS_NODE_GEN} class.
       Override (not recommended): OBS_IGNORE_STORAGE_DOMAINS=1
EOF
    [[ "${OBS_IGNORE_STORAGE_DOMAINS:-0}" == "1" ]] || exit 1
    echo "    OBS_IGNORE_STORAGE_DOMAINS=1 — continuing anyway" >&2
  fi
fi

# ---------------------------------------------------------------------------
# cert-manager (required by Observability)
# ---------------------------------------------------------------------------
"${SCRIPT_DIR}/modules/common/install_cert_manager.sh"

# ---------------------------------------------------------------------------
# SUSE Observability
# ---------------------------------------------------------------------------
echo "==> Adding SUSE Observability helm repo (${OBS_CHART_REPO})..."
helm repo add suse-observability "${OBS_CHART_REPO}" 2>/dev/null || true
helm repo update

WORK_DIR=~/observability-install
mkdir -p "${WORK_DIR}" && cd "${WORK_DIR}"

echo "==> Generating Observability values files..."
export VALUES_DIR="${WORK_DIR}"
# --set-literal: passwords may contain commas/equals that --set would split
ADMIN_PW_ARGS=()
[[ -n "${O11Y_ADMIN_PASSWORD:-}" ]] && ADMIN_PW_ARGS=(--set-literal adminPassword="${O11Y_ADMIN_PASSWORD}")
helm template \
  "${ADMIN_PW_ARGS[@]}" \
  --set license="${O11Y_LICENSE}" \
  --set rancherUrl="https://${RANCHER_HOSTNAME}" \
  --set baseUrl="https://${OBS_HOSTNAME}" \
  --set sizing.profile='50-nonha' \
  suse-observability-values \
  suse-observability/suse-observability-values \
  --output-dir "${VALUES_DIR}"

# ---------------------------------------------------------------------------
# AI Assistant + MCP server (O11Y_AI, default "assistant")
#   assistant  AI Assistant + MCP server (the assistant needs an LLM provider)
#   mcp        MCP server only: no LLM, MCP clients (e.g. Claude Code) connect to
#              https://${OBS_HOSTNAME}/mcp with a SUSE Observability token
#   off        neither (set explicitly, so a re-run turns them off)
# Provider: Anthropic. Only Bedrock and Anthropic are supported, and Bedrock
# credentials are only documented via EKS IRSA, which RKE2 on Harvester lacks.
# Key: O11Y_ANTHROPIC_API_KEY, stored in the Secret anthropic-api-key (key
# ANTHROPIC_API_KEY) in the release namespace before helm runs; a re-run
# without the variable reuses the existing Secret. The assistant calls
# Anthropic's API from the cluster (needs internet egress) and costs money per
# investigation. /mcp is routed by the chart's own router behind the UI
# ingress, so no extra ingress. Docs:
# https://documentation.suse.com/cloudnative/suse-observability/latest/en/advanced/ai-assistant.html
# ---------------------------------------------------------------------------
O11Y_AI="${O11Y_AI:-assistant}"
O11Y_AI_SECRET="anthropic-api-key"
AI_VALUES="${VALUES_DIR}/ai_values.yaml"
case "${O11Y_AI}" in
  assistant)
    kubectl create namespace suse-observability --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    if [[ -n "${O11Y_ANTHROPIC_API_KEY:-}" ]]; then
      # key via stdin, never on a command line
      printf '%s' "${O11Y_ANTHROPIC_API_KEY}" | kubectl -n suse-observability create secret generic \
        "${O11Y_AI_SECRET}" --from-file=ANTHROPIC_API_KEY=/dev/stdin --dry-run=client -o yaml \
        | kubectl apply -f - >/dev/null
      echo "==> AI Assistant: Anthropic key stored in secret ${O11Y_AI_SECRET}"
    elif kubectl -n suse-observability get secret "${O11Y_AI_SECRET}" >/dev/null 2>&1; then
      echo "==> AI Assistant: reusing existing secret ${O11Y_AI_SECRET}"
    else
      cat >&2 <<EOF
ERROR: O11Y_AI=assistant (the default) needs an Anthropic API key. Either:
         export O11Y_ANTHROPIC_API_KEY=<key>     # stored as secret ${O11Y_AI_SECRET}
         O11Y_AI=mcp  ./21_install_observability.sh   # MCP server only, no LLM
         O11Y_AI=off  ./21_install_observability.sh   # no AI features
EOF
      exit 1
    fi
    cat > "${AI_VALUES}" <<EOF
ai:
  assistant:
    enabled: true
    provider: anthropic
    anthropic:
      fromExternalSecret:
        name: ${O11Y_AI_SECRET}
        key: ANTHROPIC_API_KEY
  mcp:
    enabled: true
EOF
    ;;
  mcp)
    printf 'ai:\n  assistant:\n    enabled: false\n  mcp:\n    enabled: true\n' > "${AI_VALUES}"
    echo "==> AI: MCP server only (no AI Assistant)"
    ;;
  off)
    printf 'ai:\n  assistant:\n    enabled: false\n  mcp:\n    enabled: false\n' > "${AI_VALUES}"
    echo "==> AI: off"
    ;;
  *) echo "ERROR: O11Y_AI must be assistant, mcp or off (got '${O11Y_AI}')" >&2; exit 1 ;;
esac

echo "==> Installing SUSE Observability..."
helm upgrade --install suse-observability \
  suse-observability/suse-observability \
  --namespace suse-observability \
  --create-namespace \
  --values "${VALUES_DIR}/suse-observability-values/templates/baseConfig_values.yaml" \
  --values "${VALUES_DIR}/suse-observability-values/templates/sizing_values.yaml" \
  --values "${VALUES_DIR}/suse-observability-values/templates/affinity_values.yaml" \
  --values "${AI_VALUES}"

# Storage domains: the chart's PVCs become Harvester volumes in the VM
# namespace; check they bound and landed in OBS_NODE_GEN. Not fatal.
if [[ "${OBS_LOCATION}" == "onprem" && -n "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo "==> Waiting for the chart's PVCs to bind (up to 10 min)..."
  for _ in $(seq 1 60); do
    pending=$(kubectl -n suse-observability get pvc --no-headers 2>/dev/null | awk '$2!="Bound"' | wc -l)
    total=$(kubectl -n suse-observability get pvc --no-headers 2>/dev/null | wc -l)
    [[ "${total}" -gt 0 && "${pending}" -eq 0 ]] && break
    sleep 10
  done
  echo "    ${total:-0} PVCs, ${pending:-?} not bound"
  if [[ "${pending:-1}" -gt 0 ]]; then
    echo "WARN: PVCs still Pending; in strict mode that usually means their Harvester class has" >&2
    echo "      no domain. kubectl -n suse-observability describe pvc; Scripts/harvester-storage-where" >&2
  fi
  echo "==> Storage domain check after install"
  obs_domain_check || echo "WARN: some observability storage is outside ${OBS_NODE_GEN} (see above)" >&2
fi

if REVISIT_TIME=$(date -d '+20 minutes' '+%H:%M %Z' 2>/dev/null) || REVISIT_TIME=$(date -v+20M '+%H:%M %Z' 2>/dev/null); then
  echo "NOTE: Observability takes 15-20 minutes to fully stabilize. Revisit around ${REVISIT_TIME}."
else
  echo "NOTE: Observability takes 15-20 minutes to fully stabilize."
fi

# ---------------------------------------------------------------------------
# Ingress
# With OBS_CERT=letsencrypt it serves the nuc-00 wildcard from
# ${OBS_TLS_SECRET}; otherwise the ingress controller's default (self-signed) cert.
#
# Ingress class: RKE2 up to v1.35 ships ingress-nginx ("nginx"); v1.36 ships
# Traefik ("traefik", the default class). Use OBS_INGRESS_CLASS if set, else
# the cluster's default class, else its only class. A class with no
# controller behind it gives a 404 from whichever controller answers.
# ---------------------------------------------------------------------------
if [[ -z "${OBS_INGRESS_CLASS:-}" ]]; then
  OBS_INGRESS_CLASS=$(kubectl get ingressclass -o jsonpath='{range .items[?(@.metadata.annotations.ingressclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name}{"\n"}{end}' | head -1)
fi
if [[ -z "${OBS_INGRESS_CLASS}" ]]; then
  mapfile -t _classes < <(kubectl get ingressclass -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  if [[ ${#_classes[@]} -eq 1 ]]; then
    OBS_INGRESS_CLASS="${_classes[0]}"
  else
    echo "ERROR: can't pick an ingress class (none default; found: ${_classes[*]:-none})." >&2
    echo "       Set OBS_INGRESS_CLASS and re-run." >&2
    exit 1
  fi
fi
echo "==> UI ingress class: ${OBS_INGRESS_CLASS}"

OBS_TLS_SECRET_LINE=""
if [[ "${OBS_CERT:-}" == "letsencrypt" ]]; then
  OBS_TLS_SECRET_LINE="    secretName: ${OBS_TLS_SECRET}"
fi

kubectl apply -f - <<EOF
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: suse-observability-ui
  namespace: suse-observability
spec:
  ingressClassName: ${OBS_INGRESS_CLASS}
  rules:
  - host: ${OBS_HOSTNAME}
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: suse-observability-router
            port:
              number: 8080
  tls:
  - hosts:
    - ${OBS_HOSTNAME}
${OBS_TLS_SECRET_LINE}
EOF

if [[ "${OBS_CERT:-}" == "letsencrypt" ]]; then
  "${SCRIPT_DIR}/modules/common/observability_le_cert.sh"
fi

# ---------------------------------------------------------------------------
# Access info
# ---------------------------------------------------------------------------
ADMIN_PASS=$(grep 'admin.*password' \
  "$(find ${VALUES_DIR} -name baseConfig_values.yaml 2>/dev/null | head -1)" \
  2>/dev/null || echo "(check values file in ${WORK_DIR})")

echo
echo "========================================"
echo " SUSE Observability deploying..."
echo " URL:      https://${OBS_HOSTNAME}"
echo " Password: ${ADMIN_PASS}"
echo "========================================"
if [[ "${O11Y_AI}" != "off" ]]; then
  echo " AI:       ${O11Y_AI}$([[ "${O11Y_AI}" == "assistant" ]] && echo " (Anthropic; in the UI for users with execute-ai)")"
  echo " MCP:      https://${OBS_HOSTNAME}/mcp"
  echo "           header X-API-Token: <token from the UI's CLI page>, or"
  echo "           header X-API-Key: <sts service-token create --name mcp --roles stackstate-k8s-troubleshooter>"
  echo "========================================"
fi
echo
echo "Next step: Scripts/30_deploy_apps.sh"
