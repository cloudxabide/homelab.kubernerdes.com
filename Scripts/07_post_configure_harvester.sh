#!/bin/bash
set -euo pipefail

# 07_post_configure_harvester.sh — Post-install Harvester configuration
#
# Prerequisites:
#   - Harvester cluster is up and accessible
#   - KUBECONFIG set to Harvester kubeconfig:
#       export KUBECONFIG=/path/to/harvester-kubeconfig.yaml
#   - Run from nuc-00
#
# What this does:
#   1. Labels nodes by hardware generation (homelab.kubernerdes.com/nuc-gen)
#      and gives Harvester worker nodes the node-role.kubernetes.io/worker label
#      Adds HARVESTER_STATIC_ROUTES to every node (CloudInit + live)
#      Applies the e1000e NIC workaround to gen10 nodes (CloudInit + live)
#   2. Creates the storage ClusterNetwork + one VlanConfig per hardware gen
#   3. Creates the untagged VM network on the built-in mgmt cluster network
#      Tags Longhorn nodes with their gen (storage domain)
#   4. Storage domains (STORAGE_DOMAIN_CLASSES): one StorageClass per domain
#      (<gen>-<replicas>r, nodeSelector = gen tag), the default class, and
#      Longhorn strict mode; without domains, the 1-replica local class.
#      rancher-monitoring's volumes are moved to the default domain class,
#      and every image carries its domain. See DeepDive/Storage_Domains.md;
#      check placement any time with Scripts/harvester-storage-where
#   5. Applies the storage-network setting (rancher-monitoring is disabled
#      first so no Longhorn volume is attached, as Harvester requires)
#   6. Enables the rancher-monitoring add-on
#   7. Imports .qcow2 VM images discovered from the admin node HTTP server,
#      plus a dedicated copy of the Rancher image on the local StorageClass
#      (after step 5, which restarts Longhorn's backing-image managers)
#   8. Imports cloud-init templates from this repo (served via Apache)
#   9. Installs a Let's Encrypt wildcard certificate for ${BASE_DOMAIN}
#      (HARVESTER_CERT=letsencrypt) — last, because it replaces the
#      self-signed certificate your kubeconfig may still trust
#
# Steps 2-5 are skipped when the environment does not define
# STORAGE_NETWORK_VLAN / VM_NETWORK_NAME / LOCAL_STORAGE_CLASS (see env.d/).
# Safe to re-run: existing objects are left alone, and the storage network
# is only re-applied when its value differs from the desired one.
#
# For Prime/Enclave: images and templates are served from local Harbor/Hauler
# rather than downloaded from the internet — controlled by REGISTRY_MIRROR and
# IMAGES_BASE_URL derived from env vars.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=env.sh
source "${SCRIPT_DIR}/env.sh"

IMAGES_BASE_URL="http://${ADMIN_IP}/images"
TEMPLATES_BASE_URL="${REPO_BASE}/Files/CloudConfigurationTemplates"

# Sanitize a string into a valid Kubernetes resource name
k8s_name() {
  echo "$1" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g' | sed 's/-\+/-/g' | sed 's/^-//;s/-$//'
}

# wait_for <description> <timeout-seconds> <command...>
# Re-runs the command every 5s until it succeeds or the timeout expires.
wait_for() {
  local desc="$1" timeout="$2"; shift 2
  local waited=0
  until "$@" >/dev/null 2>&1; do
    if (( waited >= timeout )); then
      echo "ERROR: timed out after ${timeout}s waiting for: ${desc}" >&2
      return 1
    fi
    sleep 5; waited=$((waited + 5))
  done
  echo "    ${desc} — ok"
}

# harvester_kubeconfig_use_le <kubeconfig>...
# Once Harvester serves the Let's Encrypt certificate, a kubeconfig that points
# at the VIP IP (no IP SANs in a public cert) or pins the old self-signed CA
# fails with x509 errors. Point it at ${HARVESTER_HOSTNAME} and drop the CA
# data so the system trust store is used (same as root's renewal kubeconfig).
# Does nothing until https://${HARVESTER_HOSTNAME} is trusted; backs up first.
harvester_kubeconfig_use_le() {
  [[ "${HARVESTER_CERT:-}" == "letsencrypt" ]] || return 0
  curl -sf -o /dev/null --max-time 10 "https://${HARVESTER_HOSTNAME}/ping" || return 0
  local f json fixed
  for f in "$@"; do
    [[ -f "${f}" ]] || continue
    json=$(kubectl config view --raw --kubeconfig "${f}" -o json)
    fixed=$(jq --arg host "https://${HARVESTER_HOSTNAME}" \
      '.clusters[].cluster |= (del(."certificate-authority-data", ."insecure-skip-tls-verify")
                               | .server |= sub("^https://[^/]+"; $host))' <<< "${json}")
    [[ "$(jq -S . <<< "${json}")" == "$(jq -S . <<< "${fixed}")" ]] && continue
    cp -p "${f}" "${f}.bak-$(date +%Y%m%d%H%M%S)"
    install -m 600 /dev/stdin "${f}" <<< "${fixed}"
    echo "    ${f}: server -> https://${HARVESTER_HOSTNAME}, system CA store (backup kept)"
  done
}

# Re-runs: if an earlier run already switched Harvester to Let's Encrypt, fix
# the kubeconfig before anything below uses it
harvester_kubeconfig_use_le "${KUBECONFIG:-}" "${KUBECONFIG_HARVESTER}"

# ---------------------------------------------------------------------------
# Node labels (hardware generation)
# ---------------------------------------------------------------------------
if [[ -n "${NODE_GENS:-}" ]]; then
  echo "==> Labeling nodes with homelab.kubernerdes.com/nuc-gen"
  for gen in ${NODE_GENS}; do
    nodes_var="NODES_${gen}"
    for node in ${!nodes_var}; do
      if kubectl get node "${node}" >/dev/null 2>&1; then
        kubectl label node "${node}" "homelab.kubernerdes.com/nuc-gen=${gen}" --overwrite >/dev/null
        echo "    ${node} -> ${gen}"
      else
        echo "    WARN: node ${node} not found (not joined yet?) — label it after it joins"
      fi
    done
  done
fi

# ---------------------------------------------------------------------------
# Storage domains, part 1: Longhorn node tags = hardware generation.
# A StorageClass with nodeSelector "<gen>" places replicas only on nodes
# tagged "<gen>" (see DeepDive/Storage_Domains.md). Every node gets exactly
# its gen tag, so strict mode (below) leaves untagged-class volumes nowhere.
# ---------------------------------------------------------------------------
if [[ -n "${STORAGE_DOMAIN_CLASSES:-}" && -n "${NODE_GENS:-}" ]]; then
  echo "==> Tagging Longhorn nodes with their storage domain (gen)"
  for gen in ${NODE_GENS}; do
    nodes_var="NODES_${gen}"
    for node in ${!nodes_var}; do
      if ! wait_for "Longhorn node ${node}" 300 kubectl -n longhorn-system get nodes.longhorn.io "${node}"; then
        echo "    WARN: no Longhorn node ${node} — tag it after it joins"; continue
      fi
      kubectl -n longhorn-system patch nodes.longhorn.io "${node}" --type merge \
        -p "$(jq -cn --arg g "${gen}" '{spec: {tags: [$g]}}')" >/dev/null
      echo "    ${node} -> tag ${gen}"
    done
  done
fi

# ---------------------------------------------------------------------------
# Worker role label
# Nodes installed with "role: worker" get node-role.harvesterhci.io/worker=true
# but no Kubernetes role label, so `kubectl get nodes` shows ROLES <none>.
# ---------------------------------------------------------------------------
echo "==> Labeling Harvester worker nodes with node-role.kubernetes.io/worker"
kubectl label node -l node-role.harvesterhci.io/worker=true \
  node-role.kubernetes.io/worker=true --overwrite

# ---------------------------------------------------------------------------
# node_exec — used by the e1000e workaround and the static routes below
# ---------------------------------------------------------------------------
# Image already on every node, so this needs no registry access
DEBUG_IMAGE=$(kubectl -n harvester-system get ds harvester-node-manager \
  -o jsonpath='{.spec.template.spec.containers[0].image}')

# Run a command on a node's host; print its output; fail if it didn't run.
# Not --attach: it misses the output of a command that exits in milliseconds,
# which made an empty "offloads on" check read as "already off" (2026-11-25:
# nuc-03 reported off with TSO/GSO/GRO on; nuc-01/02 then hung).
node_exec() {
  local node=$1 cmd=$2 pod phase=""
  pod=$(kubectl debug "node/${node}" --profile=sysadmin --image="${DEBUG_IMAGE}" -- \
    chroot /host sh -c "${cmd}" 2>&1 | grep -o 'node-debugger-[a-z0-9-]*' | head -1) || true
  [[ -n "${pod}" ]] || return 1
  for _ in $(seq 1 60); do
    phase=$(kubectl get pod "${pod}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [[ "${phase}" == Succeeded || "${phase}" == Failed ]] && break
    sleep 2
  done
  kubectl logs "${pod}" 2>/dev/null || true
  kubectl delete pod "${pod}" --wait=false >/dev/null 2>&1 || true
  [[ "${phase}" == Succeeded ]]
}

# ---------------------------------------------------------------------------
# Static routes (HARVESTER_STATIC_ROUTES="<cidr>=<gateway> ...")
# The nodes have static IPs, so they don't get the classless static routes
# (DHCP option 121) that DHCP hosts get — e.g. 172.18.0.0/16 via ts-onprem
# (Tailscale subnet router to the AWS VPC), needed to reach rancher-aws.
# Routing it via the default gateway (Sophos) instead does not work: replies
# from ts-onprem come straight back on the LAN, the Sophos sees only half of
# each TCP connection and drops it (ping works, TLS hangs).
# The Harvester install config has no field for extra routes, so:
#   - Persistent: a Harvester CloudInit writes /oem/99_static_routes.yaml to
#     every node (survives reboots and upgrades, covers nodes that join later)
#   - Now: the same routes on each Ready node (ip route replace — idempotent,
#     no disruption)
# ---------------------------------------------------------------------------
if [[ -n "${HARVESTER_STATIC_ROUTES:-}" ]]; then
  echo "==> Static routes on all nodes: ${HARVESTER_STATIC_ROUTES}"
  ROUTE_CMDS=()
  for r in ${HARVESTER_STATIC_ROUTES}; do
    [[ "${r}" == */*=* ]] || { echo "ERROR: HARVESTER_STATIC_ROUTES entry '${r}' is not <cidr>=<gateway>" >&2; exit 1; }
    ROUTE_CMDS+=("ip route replace ${r%%=*} via ${r#*=}")
  done

  kubectl apply -f - <<EOF
apiVersion: node.harvesterhci.io/v1beta1
kind: CloudInit
metadata:
  name: static-routes
spec:
  matchSelector:
    kubernetes.io/os: linux
  filename: 99_static_routes.yaml
  contents: |
    name: "Static routes (HARVESTER_STATIC_ROUTES)"
    stages:
      network.after:
        - name: "add static routes"
          commands:
$(printf '            - %s\n' "${ROUTE_CMDS[@]}")
EOF

  ROUTE_LIVE_CMD=$(printf '%s && ' "${ROUTE_CMDS[@]}")
  ROUTE_LIVE_CMD="${ROUTE_LIVE_CMD}ip route show"
  for node in $(kubectl get nodes -o jsonpath='{.items[*].metadata.name}'); do
    if [[ "$(kubectl get node "${node}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" != "True" ]]; then
      echo "    WARN: ${node} not Ready — skipped (the CloudInit file covers its next boot)"
      continue
    fi
    if routes=$(node_exec "${node}" "${ROUTE_LIVE_CMD}"); then
      missing=""
      for r in ${HARVESTER_STATIC_ROUTES}; do
        grep -q "^${r%%=*} via ${r#*=} " <<<"${routes}" || missing+=" ${r}"
      done
      if [[ -z "${missing}" ]]; then
        echo "    ${node}: routes present (verified)"
      else
        echo "    WARN: ${node}: missing after apply:${missing}"
      fi
    else
      echo "    WARN: ${node}: could not apply routes — fix by hand or reboot it"
    fi
  done
fi

# ---------------------------------------------------------------------------
# e1000e "Hardware Unit Hang" workaround (gen10 NUC onboard NIC, eno1)
# The NIC drops off the network under load until the node is power-cycled
# (see Foo/NIC_issue.md). Fix: turn off TSO/GSO/GRO and EEE.
#   - Persistent: a Harvester CloudInit writes /oem/99_e1000e_offload_fix.yaml
#     to every node with nuc-gen in E1000E_FIX_GENS; it runs at each boot.
#   - Now: TSO/GSO/GRO off on each running node, one node at a time, so no
#     reboot is needed. EEE is left to the boot file: turning it off resets
#     the adapter, which on a control-plane node can cost etcd quorum.
# ---------------------------------------------------------------------------
if [[ -n "${E1000E_FIX_GENS:-}" ]]; then
  echo "==> e1000e offload workaround on: ${E1000E_FIX_GENS}"
  NIC_FIX_CMD='[ "$(basename "$(readlink /sys/class/net/eno1/device/driver)")" = e1000e ] || { echo "eno1 is not e1000e — skipped"; exit 0; }; ethtool -K eno1 tso off gso off gro off; ethtool --set-eee eno1 eee off 2>/dev/null || true'
  NIC_FIX_LIVE_CMD='[ "$(basename "$(readlink /sys/class/net/eno1/device/driver)")" = e1000e ] || { echo "eno1 is not e1000e — skipped"; exit 0; }; ethtool -K eno1 tso off gso off gro off'
  for gen in ${E1000E_FIX_GENS}; do
    kubectl apply -f - <<EOF
apiVersion: node.harvesterhci.io/v1beta1
kind: CloudInit
metadata:
  name: e1000e-offload-fix-${gen}
spec:
  matchSelector:
    homelab.kubernerdes.com/nuc-gen: ${gen}
  filename: 99_e1000e_offload_fix.yaml
  contents: |
    name: "e1000e offload workaround (${gen} NUC onboard NIC)"
    stages:
      network:
        - name: "disable offloads and EEE on eno1 (e1000e Hardware Unit Hang)"
          commands:
            - sh -c '${NIC_FIX_CMD}'
EOF
  done

  # Prints NOT_E1000E, or the three offload lines for eno1
  NIC_STATE_CMD='[ "$(basename "$(readlink /sys/class/net/eno1/device/driver)")" = e1000e ] || { echo NOT_E1000E; exit 0; }; ethtool -k eno1 | grep -E "^(tcp-segmentation|generic-segmentation|generic-receive)-offload:"'
  offloads_off() { [[ $(grep -cE -- '-offload: off' <<<"$1") -eq 3 ]]; }

  NIC_FIX_PROBLEMS=0
  for gen in ${E1000E_FIX_GENS}; do
    nodes_var="NODES_${gen}"
    labeled=$(kubectl get nodes -l "homelab.kubernerdes.com/nuc-gen=${gen}" -o name | wc -l)
    [[ "${labeled}" -gt 0 ]] || { echo "    WARN: no node labeled nuc-gen=${gen}; the CloudInit file matches nothing"; NIC_FIX_PROBLEMS=1; }
    for node in ${!nodes_var}; do
      if [[ "$(kubectl get node "${node}" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" != "True" ]]; then
        echo "    WARN: ${node} not Ready — skipped (the CloudInit file covers its next boot)"
        NIC_FIX_PROBLEMS=1
        continue
      fi
      if ! state=$(node_exec "${node}" "${NIC_STATE_CMD}"); then
        echo "    WARN: ${node}: could not read NIC state — offloads NOT verified"
        NIC_FIX_PROBLEMS=1
        continue
      fi
      if [[ "${state}" == *NOT_E1000E* ]]; then
        echo "    ${node}: eno1 is not e1000e — skipped"
        continue
      fi
      if offloads_off "${state}"; then
        echo "    ${node}: offloads already off (verified)"
        continue
      fi
      if ! grep -q -- '-offload: on' <<<"${state}"; then
        echo "    WARN: ${node}: unexpected ethtool output — offloads NOT verified:"; sed 's/^/      /' <<<"${state}"
        NIC_FIX_PROBLEMS=1
        continue
      fi
      echo "    ${node}: offloads on — applying"
      node_exec "${node}" "${NIC_FIX_LIVE_CMD}" >/dev/null || true
      wait_for "${node} Ready after NIC change" 300 \
        sh -c "kubectl get node ${node} -o jsonpath='{.status.conditions[?(@.type==\"Ready\")].status}' | grep -qx True"
      if state=$(node_exec "${node}" "${NIC_STATE_CMD}") && offloads_off "${state}"; then
        echo "    ${node}: offloads off (verified)"
      else
        echo "    WARN: ${node}: offloads still NOT off after applying"
        NIC_FIX_PROBLEMS=1
      fi
      sleep 30   # let etcd settle before touching the next control-plane node
    done
  done
  if [[ "${NIC_FIX_PROBLEMS}" -ne 0 ]]; then
    echo "    !!! e1000e workaround NOT confirmed on every ${E1000E_FIX_GENS} node (see WARN above)."
    echo "    !!! Those nodes can hang under load until fixed or rebooted (Foo/NIC_issue.md)."
  fi
fi

# ---------------------------------------------------------------------------
# Storage ClusterNetwork + per-generation VlanConfigs
# The storage-network setting itself is applied further down, after
# rancher-monitoring has been disabled.
# ---------------------------------------------------------------------------
if [[ -n "${STORAGE_NETWORK_VLAN:-}" ]]; then
  echo "==> Creating ClusterNetwork ${STORAGE_CLUSTER_NETWORK} and VlanConfigs"
  kubectl apply -f - <<EOF
apiVersion: network.harvesterhci.io/v1beta1
kind: ClusterNetwork
metadata:
  name: ${STORAGE_CLUSTER_NETWORK}
EOF

  for gen in ${NODE_GENS}; do
    nic_var="STORAGE_NIC_${gen}"
    # Name pattern strg-<gen> matches the hand-built cluster (strg-gen10/strg-gen13)
    kubectl apply -f - <<EOF
apiVersion: network.harvesterhci.io/v1beta1
kind: VlanConfig
metadata:
  name: strg-${gen}
spec:
  clusterNetwork: ${STORAGE_CLUSTER_NETWORK}
  nodeSelector:
    homelab.kubernerdes.com/nuc-gen: ${gen}
  uplink:
    nics:
      - ${!nic_var}
    bondOptions:
      mode: active-backup
      miimon: -1
    linkAttributes:
      txQLen: -1
EOF
  done

  wait_for "ClusterNetwork ${STORAGE_CLUSTER_NETWORK} ready" 300 \
    sh -c "kubectl get clusternetwork ${STORAGE_CLUSTER_NETWORK} -o jsonpath='{.status.conditions[?(@.type==\"ready\")].status}' | grep -qx True"
fi

# ---------------------------------------------------------------------------
# VM network — untagged, on the built-in mgmt cluster network, so it exists
# on every node regardless of the onboard NIC name (eno1 vs enp86s0)
# ---------------------------------------------------------------------------
if [[ -n "${VM_NETWORK_NAME:-}" ]]; then
  echo "==> Creating VM network ${VM_NETWORK_NAME} (untagged, cluster network mgmt)"
  kubectl apply -f - <<EOF
apiVersion: k8s.cni.cncf.io/v1
kind: NetworkAttachmentDefinition
metadata:
  name: ${VM_NETWORK_NAME}
  namespace: default
  labels:
    network.harvesterhci.io/clusternetwork: mgmt
    network.harvesterhci.io/type: UntaggedNetwork
  annotations:
    network.harvesterhci.io/route: '{"mode":"auto","serverIPAddr":"","cidr":"","gateway":""}'
spec:
  config: '{"cniVersion":"0.3.1","name":"${VM_NETWORK_NAME}","type":"bridge","bridge":"mgmt-br","promiscMode":true,"ipam":{}}'
EOF
fi

# ---------------------------------------------------------------------------
# Storage domains, part 2: one StorageClass per domain, named for where its
# data lives (<gen>-<replicas>r), the default class, and strict mode.
# StorageClass parameters are immutable: an existing class is only checked.
# ---------------------------------------------------------------------------
# domain_class_field <class> <field: tag|replicas|locality>
domain_class_field() {
  local entry name tag replicas locality
  for entry in ${STORAGE_DOMAIN_CLASSES:-}; do
    IFS=: read -r name tag replicas locality <<< "${entry}"
    [[ "${name}" == "$1" ]] || continue
    case "$2" in tag) echo "${tag}";; replicas) echo "${replicas}";; locality) echo "${locality}";; esac
    return 0
  done
  return 1
}
# Parameters for an image's own lh-<uid> class (VM root disks use THAT class,
# not the one picked in the UI), so images carry the domain too.
domain_image_params() {
  jq -cn --arg tag "$(domain_class_field "$1" tag)" --arg r "$(domain_class_field "$1" replicas)" \
    --arg loc "$(domain_class_field "$1" locality)" \
    '{numberOfReplicas: $r, dataLocality: $loc, nodeSelector: $tag, staleReplicaTimeout: "30",
      migratable: "true", encrypted: "false"}'
}

if [[ -n "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo "==> Storage domain classes"
  for entry in ${STORAGE_DOMAIN_CLASSES}; do
    IFS=: read -r sc tag replicas locality <<< "${entry}"
    if kubectl get storageclass "${sc}" >/dev/null 2>&1; then
      have=$(kubectl get storageclass "${sc}" -o jsonpath='{.parameters.nodeSelector}/{.parameters.numberOfReplicas}')
      if [[ "${have}" == "${tag}/${replicas}" ]]; then
        echo "    ${sc}: exists (nodeSelector ${tag}, ${replicas} replicas)"
      else
        echo "    WARN: ${sc} exists with nodeSelector/replicas ${have}, expected ${tag}/${replicas} (immutable: delete and re-run)" >&2
      fi
      continue
    fi
    echo "    ${sc}: ${replicas} replica(s) on nodes tagged ${tag}, dataLocality ${locality}"
    kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${sc}
  annotations:
    homelab.kubernerdes.com/storage-domain: ${tag}
provisioner: driver.longhorn.io
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  numberOfReplicas: "${replicas}"
  dataLocality: "${locality}"
  nodeSelector: "${tag}"
  staleReplicaTimeout: "30"
  migratable: "true"
  encrypted: "false"
  dataEngine: "v1"
EOF
  done

  if [[ -n "${STORAGE_DOMAIN_DEFAULT_CLASS:-}" ]]; then
    echo "==> Default StorageClass -> ${STORAGE_DOMAIN_DEFAULT_CLASS}"
    # Harvester's webhook rejects a second default ("reset it first"), so
    # clear every other default before setting the new one.
    for sc in $(kubectl get storageclass -o name); do
      [[ "${sc}" == "storageclass.storage.k8s.io/${STORAGE_DOMAIN_DEFAULT_CLASS}" ]] && continue
      kubectl annotate "${sc}" storageclass.kubernetes.io/is-default-class=false --overwrite >/dev/null
    done
    kubectl annotate storageclass "${STORAGE_DOMAIN_DEFAULT_CLASS}" \
      storageclass.kubernetes.io/is-default-class=true --overwrite >/dev/null
    echo "    default: $(kubectl get storageclass -o jsonpath='{range .items[?(@.metadata.annotations.storageclass\.kubernetes\.io/is-default-class=="true")]}{.metadata.name} {end}')"
  fi

  if [[ "${LONGHORN_STRICT_SELECTORS:-false}" == "true" ]]; then
    echo "==> Longhorn strict mode: volumes without a domain (nodeSelector) can't place replicas"
    for s in allow-empty-node-selector-volume allow-empty-disk-selector-volume; do
      kubectl -n longhorn-system patch settings.longhorn.io "${s}" --type merge -p '{"value":"false"}' >/dev/null
      echo "    ${s}=false"
    done
  fi
fi

# ---------------------------------------------------------------------------
# Local StorageClass (no storage domains configured) — for workloads that
# replicate their own data (etcd). Immutable, so only created when missing.
# ---------------------------------------------------------------------------
if [[ -n "${LOCAL_STORAGE_CLASS:-}" && -z "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo "==> Creating StorageClass ${LOCAL_STORAGE_CLASS} (1 replica, best-effort locality)"
  if kubectl get storageclass "${LOCAL_STORAGE_CLASS}" >/dev/null 2>&1; then
    echo "    already exists — leaving as-is"
  else
    kubectl apply -f - <<EOF
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: ${LOCAL_STORAGE_CLASS}
provisioner: driver.longhorn.io
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  numberOfReplicas: "1"
  dataLocality: "best-effort"
  staleReplicaTimeout: "30"
  migratable: "true"
  encrypted: "false"
  dataEngine: "v1"
EOF
  fi
fi

# ---------------------------------------------------------------------------
# Storage network setting
# Harvester only applies it while no Longhorn volume is attached, and
# rancher-monitoring (enabled by default on v1.8) holds three. So: disable
# monitoring, wait for every volume to detach, apply, wait for "configured".
# Monitoring is re-enabled in the next section. Any VM that is running also
# keeps its volumes attached — stop all VMs before this step on a cluster
# that already has workloads.
# ---------------------------------------------------------------------------
if [[ -n "${STORAGE_NETWORK_VLAN:-}" ]]; then
  echo "==> Configuring storage-network (VLAN ${STORAGE_NETWORK_VLAN}, ${STORAGE_NETWORK_RANGE})"
  desired=$(jq -cn --argjson vlan "${STORAGE_NETWORK_VLAN}" \
    --arg cn "${STORAGE_CLUSTER_NETWORK}" --arg range "${STORAGE_NETWORK_RANGE}" \
    '{vlan: $vlan, clusterNetwork: $cn, range: $range}')
  current=$(kubectl get settings.harvesterhci.io storage-network -o jsonpath='{.value}')
  current_norm=$( [[ -n "${current}" ]] && jq -c '{vlan, clusterNetwork, range}' <<< "${current}" || echo "" )

  if [[ "${current_norm}" == "${desired}" ]]; then
    echo "    already set to ${desired} — skipping"
  else
    # The ClusterNetwork can report ready while a node's VlanStatus is still
    # settling, and Harvester rejects the setting ("vs <name> status is not
    # Ready"). Wait for one Ready VlanStatus per labelled node first, before
    # monitoring is touched.
    gen_list=$(tr ' ' ',' <<< "${NODE_GENS}")
    expected=$(kubectl get nodes -l "homelab.kubernerdes.com/nuc-gen in (${gen_list})" -o name | wc -l)
    vs_ready_count() {
      kubectl get vlanstatus -o json | jq --arg cn "${STORAGE_CLUSTER_NETWORK}" \
        '[.items[] | select(.status.clusterNetwork == $cn)
                   | select(any(.status.conditions[]?; .type == "ready" and .status == "True"))] | length'
    }
    export -f vs_ready_count; export STORAGE_CLUSTER_NETWORK
    if ! wait_for "${expected} VlanStatus Ready on ${STORAGE_CLUSTER_NETWORK}" 300 \
        bash -c "[ \"\$(vs_ready_count)\" -ge ${expected} ]"; then
      echo "    VlanStatus on ${STORAGE_CLUSTER_NETWORK} (expected ${expected} Ready):" >&2
      kubectl get vlanstatus -o json | jq -r --arg cn "${STORAGE_CLUSTER_NETWORK}" \
        '.items[] | select(.status.clusterNetwork == $cn)
         | [.status.node, .metadata.name,
            ((.status.conditions[]? | select(.type == "ready") | "\(.status) \(.message // "")") // "no ready condition")]
         | "      " + join("  ")' >&2
      echo "    Fix the node(s) above (NIC name, link), then re-run. Monitoring was not changed." >&2
      exit 1
    fi

    echo "    disabling rancher-monitoring so its volumes detach"
    kubectl patch addon rancher-monitoring -n cattle-monitoring-system \
      --type merge -p '{"spec":{"enabled":false}}'
    wait_for "all Longhorn volumes detached" 600 \
      sh -c "! kubectl -n longhorn-system get volumes.longhorn.io -o jsonpath='{range .items[*]}{.status.state}{\"\\n\"}{end}' | grep -qx attached"

    kubectl patch settings.harvesterhci.io storage-network --type merge \
      -p "$(jq -cn --arg v "${desired}" '{value: $v}')"
    sleep 15   # let the controller reset the previous value's "configured" condition
    wait_for "storage-network configured" 900 \
      sh -c "kubectl get settings.harvesterhci.io storage-network -o json | jq -e '.status.conditions[]? | select(.type==\"configured\" and .status==\"True\" and .reason==\"Completed\")'"
  fi
fi

# ---------------------------------------------------------------------------
# Storage domains, part 3: rancher-monitoring is platform infrastructure.
# Its values hard-code storageClassName: harvester-longhorn (no domain) and
# set no node selector. Point every storageClassName at
# MONITORING_STORAGE_CLASS (default: the default domain class) and pin the
# stateful parts to MONITORING_NODE_GEN (node-exporter stays everywhere).
# Volumes already made on another class are deleted while the add-on is off
# (on a fresh build that's minutes of metrics) and come back on the new one.
# Needs python3 + PyYAML (present on nuc-00).
# ---------------------------------------------------------------------------
MON_NS=cattle-monitoring-system
MON_SC="${MONITORING_STORAGE_CLASS:-${STORAGE_DOMAIN_DEFAULT_CLASS:-}}"
if [[ -n "${MON_SC}" ]]; then
  values=$(kubectl -n "${MON_NS}" get addon rancher-monitoring -o jsonpath='{.spec.valuesContent}')
  vdir=$(mktemp -d)
  printf '%s' "${values}" > "${vdir}/old.yaml"
  MON_SC="${MON_SC}" MON_GEN="${MONITORING_NODE_GEN:-}" python3 - "${vdir}" <<'PY'
import os, sys, yaml
d = sys.argv[1]
old = yaml.safe_load(open(f"{d}/old.yaml")) or {}
new = yaml.safe_load(open(f"{d}/old.yaml")) or {}
sc, gen = os.environ["MON_SC"], os.environ.get("MON_GEN", "")
def walk(o):
    if isinstance(o, dict):
        for k, v in o.items():
            if k == "storageClassName" and isinstance(v, str):
                o[k] = sc
            else:
                walk(v)
    elif isinstance(o, list):
        for i in o:
            walk(i)
walk(new)
if gen:
    sel = {"homelab.kubernerdes.com/nuc-gen": gen}
    for path in (("prometheus", "prometheusSpec"), ("alertmanager", "alertmanagerSpec"),
                 ("grafana",), ("kube-state-metrics",), ("prometheusOperator",),
                 ("prometheus-adapter",)):
        node = new
        for p in path:
            node = node.setdefault(p, {})
        node["nodeSelector"] = dict(sel)   # own copy: no YAML anchors in the values
open(f"{d}/new.yaml", "w").write(yaml.safe_dump(new, sort_keys=False, default_flow_style=False))
open(f"{d}/changed", "w").write("yes" if new != old else "no")
PY
  changed=$(cat "${vdir}/changed"); new_values=$(cat "${vdir}/new.yaml"); rm -rf "${vdir}"
  stray_pvcs=$(kubectl -n "${MON_NS}" get pvc -o json | jq -r --arg sc "${MON_SC}" \
    '.items[] | select(.spec.storageClassName != $sc) | .metadata.name')
  if [[ "${changed}" == "yes" || -n "${stray_pvcs}" ]]; then
    echo "==> rancher-monitoring: volumes on ${MON_SC}${MONITORING_NODE_GEN:+, pods on nuc-gen=${MONITORING_NODE_GEN}}"
    wait_for "rancher-monitoring add-on idle" 600 \
      sh -c "kubectl -n ${MON_NS} get addon rancher-monitoring -o jsonpath='{.status.conditions[?(@.type==\"InProgress\")].status}' | grep -qx False"
    if [[ -n "${stray_pvcs}" ]]; then
      if [[ "$(kubectl -n "${MON_NS}" get addon rancher-monitoring -o jsonpath='{.spec.enabled}')" == "true" ]]; then
        kubectl -n "${MON_NS}" patch addon rancher-monitoring --type merge -p '{"spec":{"enabled":false}}'
        wait_for "rancher-monitoring add-on idle (disabled)" 600 \
          sh -c "kubectl -n ${MON_NS} get addon rancher-monitoring -o jsonpath='{.status.conditions[?(@.type==\"InProgress\")].status}' | grep -qx False"
      fi
      wait_for "monitoring volumes detached" 600 \
        sh -c "! kubectl -n longhorn-system get volumes.longhorn.io -o json | jq -e '.items[] | select(.status.kubernetesStatus.namespace==\"${MON_NS}\" and .status.state==\"attached\")' >/dev/null"
      for pvc in ${stray_pvcs}; do
        kubectl -n "${MON_NS}" delete pvc "${pvc}" --wait=false && echo "    deleted PVC ${pvc} (not on ${MON_SC})"
      done
    fi
    if [[ "${changed}" == "yes" ]]; then
      kubectl -n "${MON_NS}" patch addon rancher-monitoring --type merge \
        -p "$(jq -cn --arg v "${new_values}" '{spec: {valuesContent: $v}}')"
      echo "    add-on values updated (storageClassName -> ${MON_SC}${MONITORING_NODE_GEN:+, nodeSelector nuc-gen=${MONITORING_NODE_GEN}})"
    fi
  fi
fi

# ---------------------------------------------------------------------------
# Rancher Monitoring add-on
# ---------------------------------------------------------------------------
echo "==> Enabling rancher-monitoring add-on"
# Harvester rejects any change while an add-on operation is still running
# (e.g. the disable above), so wait for it to settle first.
wait_for "rancher-monitoring add-on idle" 600 \
  sh -c "kubectl -n cattle-monitoring-system get addon rancher-monitoring -o jsonpath='{.status.conditions[?(@.type==\"InProgress\")].status}' | grep -qx False"
if [[ "$(kubectl -n cattle-monitoring-system get addon rancher-monitoring -o jsonpath='{.spec.enabled}')" == "true" ]]; then
  echo "    already enabled"
else
  kubectl patch addon rancher-monitoring \
    -n cattle-monitoring-system \
    --type merge \
    -p '{"spec":{"enabled":true}}'
  echo "    rancher-monitoring enabled — Prometheus/Grafana/Alertmanager deploying"
fi

# ---------------------------------------------------------------------------
# Images and templates come after the storage network: applying it restarts
# Longhorn's backing-image-manager pods, and an image still being imported
# at that moment gets stuck ("Backing image manager pod is not running").
# ---------------------------------------------------------------------------

# ---------------------------------------------------------------------------
# VM Images
# ---------------------------------------------------------------------------
echo "==> Discovering .qcow2 images at ${IMAGES_BASE_URL}/"
IMAGE_FILES=$(curl -fsSL "${IMAGES_BASE_URL}/" \
  | grep -oP '(?<=href=")[^"]+\.qcow2(?=")' | sort -u)

if [[ -z "${IMAGE_FILES}" ]]; then
  echo "    No .qcow2 images found — skipping image import."
  echo "    Place images under /srv/www/htdocs/images/ on nuc-00."
else
  while IFS= read -r filename; do
    basename_file=$(basename "${filename}")
    resource_name=$(k8s_name "${basename_file%.qcow2}")
    image_url="${IMAGES_BASE_URL}/${basename_file}"

    if [[ -n "${STORAGE_DOMAIN_DEFAULT_CLASS:-}" ]]; then
      # Image in the default domain: VMs built from it get disks there too.
      # Display name is copied into a label: only [A-Za-z0-9._-], max 63 chars.
      # Specs are largely immutable, so existing images are left alone.
      img_sc="${STORAGE_DOMAIN_DEFAULT_CLASS}"
      resource_name="${resource_name}-${img_sc}"
      if kubectl -n default get virtualmachineimage "${resource_name}" >/dev/null 2>&1; then
        echo "    Image ${resource_name}: exists — leaving as-is"; continue
      fi
      echo "    Importing image: ${basename_file} (resource: ${resource_name}, domain ${img_sc})"
      jq -n --arg name "${resource_name}" --arg sc "${img_sc}" --arg disp "${basename_file%.qcow2}-${img_sc}" \
        --arg url "${image_url}" --argjson params "$(domain_image_params "${img_sc}")" \
        '{apiVersion: "harvesterhci.io/v1beta1", kind: "VirtualMachineImage",
          metadata: {name: $name, namespace: "default", annotations: {"harvesterhci.io/storageClassName": $sc}},
          spec: {displayName: $disp, sourceType: "download", url: $url,
                 targetStorageClassName: $sc, storageClassParameters: $params}}' | kubectl apply -f -
      continue
    fi
    echo "    Importing image: ${basename_file} (resource: ${resource_name})"
    kubectl apply -f - <<EOF
apiVersion: harvesterhci.io/v1beta1
kind: VirtualMachineImage
metadata:
  name: ${resource_name}
  namespace: default
  annotations:
    harvesterhci.io/storageClassName: harvester-longhorn
spec:
  displayName: "${basename_file}"
  sourceType: download
  url: "${image_url}"
EOF
  done <<< "${IMAGE_FILES}"
fi

# ---------------------------------------------------------------------------
# Rancher Manager image on the local StorageClass
# A VM root disk created from an image uses the image's own lh-<uid>
# StorageClass, built from storageClassParameters below — NOT the target
# class's settings. Without these parameters the Rancher VMs land on 3 remote
# replicas, which is what starved etcd on the previous build.
# Image specs are largely immutable, so only create it when missing.
# ---------------------------------------------------------------------------
if [[ -n "${RANCHER_IMAGE_NAME:-}" && -n "${LOCAL_STORAGE_CLASS:-}" ]]; then
  echo "==> Importing Rancher image ${RANCHER_IMAGE_DISPLAY_NAME} on ${LOCAL_STORAGE_CLASS}"
  if kubectl -n default get virtualmachineimage "${RANCHER_IMAGE_NAME}" >/dev/null 2>&1; then
    echo "    already exists — leaving as-is"
  else
    if domain_class_field "${LOCAL_STORAGE_CLASS}" tag >/dev/null; then
      rancher_params=$(domain_image_params "${LOCAL_STORAGE_CLASS}")   # includes the gen10 nodeSelector
    else
      rancher_params='{"numberOfReplicas":"1","dataLocality":"best-effort","staleReplicaTimeout":"30","migratable":"true","encrypted":"false"}'
    fi
    jq -n --arg name "${RANCHER_IMAGE_NAME}" --arg sc "${LOCAL_STORAGE_CLASS}" \
      --arg disp "${RANCHER_IMAGE_DISPLAY_NAME}" --arg url "${IMAGES_BASE_URL}/${RANCHER_IMAGE_FILE}" \
      --argjson params "${rancher_params}" \
      '{apiVersion: "harvesterhci.io/v1beta1", kind: "VirtualMachineImage",
        metadata: {name: $name, namespace: "default", annotations: {"harvesterhci.io/storageClassName": $sc}},
        spec: {displayName: $disp, sourceType: "download", url: $url,
               targetStorageClassName: $sc, storageClassParameters: $params}}' | kubectl apply -f -
  fi
fi

# ---------------------------------------------------------------------------
# Storage domains, part 4: backing images. Harvester creates each image's
# Longhorn backing image (vmi-<uid>, matching the image's lh-<uid> class)
# WITHOUT the class's nodeSelector, so in strict mode it can't be placed
# anywhere ("unable to get a ready node disk") and the download never starts.
# Copy the domain onto every backing image whose class has one. Idempotent;
# also catches images added later in the UI, on the next run.
# ---------------------------------------------------------------------------
if [[ -n "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo "==> Backing images: give each its image's storage domain"
  for img in $(kubectl -n default get virtualmachineimages -o name); do
    if ! wait_for "${img#*/}: storage class assigned" 120 \
        sh -c "kubectl -n default get ${img} -o jsonpath='{.status.storageClassName}' | grep -q ."; then
      continue
    fi
    sc=$(kubectl -n default get "${img}" -o jsonpath='{.status.storageClassName}')
    tag=$(kubectl get storageclass "${sc}" -o jsonpath='{.parameters.nodeSelector}' 2>/dev/null || true)
    bi="vmi-${sc#lh-}"
    if [[ -z "${tag}" ]]; then
      echo "    WARN: ${img#*/}: class ${sc} has no domain (strict mode will block it) — re-import it with 07" >&2
      continue
    fi
    wait_for "backing image ${bi}" 120 kubectl -n longhorn-system get backingimages.longhorn.io "${bi}" || continue
    have=$(kubectl -n longhorn-system get backingimages.longhorn.io "${bi}" -o jsonpath='{.spec.nodeSelector}')
    if [[ "${have}" == "[\"${tag}\"]" ]]; then
      echo "    ${img#*/}: ${bi} already on ${tag}"
    else
      kubectl -n longhorn-system patch backingimages.longhorn.io "${bi}" --type merge \
        -p "$(jq -cn --arg t "${tag}" '{spec: {nodeSelector: [$t]}}')" >/dev/null
      echo "    ${img#*/}: ${bi} -> nodeSelector ${tag}"
    fi
  done
fi

# ---------------------------------------------------------------------------
# Cloud Configuration Templates
# ---------------------------------------------------------------------------
echo "==> Discovering cloud-init templates at ${TEMPLATES_BASE_URL}/"
TEMPLATE_FILES=$(curl -fsSL "${TEMPLATES_BASE_URL}/" \
  | grep -oP '(?<=href=")[^"]+\.yaml(?=")' | sort -u)

if [[ -z "${TEMPLATE_FILES}" ]]; then
  echo "    No .yaml templates found — skipping cloud config import."
else
  while IFS= read -r filename; do
    basename_file=$(basename "${filename}")
    resource_name=$(k8s_name "${basename_file%.yaml}")
    template_url="${TEMPLATES_BASE_URL}/${basename_file}"

    echo "    Importing template: ${basename_file} (resource: ${resource_name})"
    encoded_content=$(curl -fsSL "${template_url}" | base64 -w 0)

    kubectl apply -f - <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${resource_name}
  namespace: harvester-system
  labels:
    harvesterhci.io/cloud-init-template: "user"
type: Opaque
data:
  cloudInit: ${encoded_content}
EOF
  done <<< "${TEMPLATE_FILES}"
fi

# ---------------------------------------------------------------------------
# Let's Encrypt certificate (HARVESTER_CERT=letsencrypt)
# Last on purpose: once Harvester serves the new certificate, a kubeconfig
# with the old self-signed CA embedded stops working.
#
# Needs /root/.aws/credentials on nuc-00 (Route 53 IAM user, see
# Scripts/nuc-00/harvester_cert_issue.sh). Root gets its own copy of
# KUBECONFIG for renewals: server pointed at ${HARVESTER_HOSTNAME} (a
# Let's Encrypt cert can't cover an IP) and no certificate-authority-data,
# so it trusts the system CA store.
#
# Safe to re-run: certbot leaves a valid certificate alone, and the push only
# happens when Harvester isn't already serving the current one (e.g. after
# a rebuild, when nuc-00 still has the certificate).
# ---------------------------------------------------------------------------
if [[ "${HARVESTER_CERT:-}" == "letsencrypt" ]]; then
  echo "==> Let's Encrypt certificate for ${BASE_DOMAIN}"
  ROOT_KUBECONFIG="/root/.kube/${ENVIRONMENT}-harvester.kubeconfig"
  kubectl config view --raw --flatten -o json \
    | jq --arg host "https://${HARVESTER_HOSTNAME}" \
        'del(.clusters[].cluster."certificate-authority-data")
         | .clusters[].cluster.server |= sub("^https://[^/]+"; $host)' \
    | sudo install -D -m 600 /dev/stdin "${ROOT_KUBECONFIG}"
  echo "    root kubeconfig: ${ROOT_KUBECONFIG}"

  # Issues on the first run (and pushes via the deploy hook); no-op after that
  ENVIRONMENT="${ENVIRONMENT}" ACME_EMAIL="${ACME_EMAIL}" "${SCRIPT_DIR}/nuc-00/harvester_cert_issue.sh"

  live="/etc/letsencrypt/live/${BASE_DOMAIN}/fullchain.pem"
  # Root's kubeconfig works whichever certificate Harvester is serving
  served=$(sudo kubectl --kubeconfig "${ROOT_KUBECONFIG}" --insecure-skip-tls-verify \
      get settings.harvesterhci.io ssl-certificates -o jsonpath='{.value}' 2>/dev/null \
    | jq -r '.publicCertificate // empty' 2>/dev/null || true)
  if [[ "${served}" == "$(sudo cat "${live}")" ]]; then
    echo "    Harvester already has the current certificate"
  else
    sudo env INSECURE=1 /usr/local/sbin/harvester-cert-deploy "${BASE_DOMAIN}"
  fi

  wait_for "https://${HARVESTER_HOSTNAME} serving a trusted certificate" 300 \
    curl -sf -o /dev/null "https://${HARVESTER_HOSTNAME}/ping"
  # Your kubeconfig still has the VIP IP and the old self-signed CA: switch it.
  # The ingress rollout can still be flapping right after the wait above, and
  # harvester_kubeconfig_use_le silently does nothing while /ping fails, so
  # retry until every kubeconfig really works — and stop loudly if it doesn't
  # (otherwise 08 hangs on x509 errors its wait loops hide).
  kcs=("${KUBECONFIG_HARVESTER}")
  [[ -n "${KUBECONFIG:-}" && "${KUBECONFIG}" != "${KUBECONFIG_HARVESTER}" ]] && kcs+=("${KUBECONFIG}")
  kc_ok() { local f; for f in "${kcs[@]}"; do kubectl --kubeconfig "${f}" get nodes >/dev/null 2>&1 || return 1; done; }
  for _ in $(seq 1 36); do
    harvester_kubeconfig_use_le "${kcs[@]}"
    kc_ok && break
    sleep 5
  done
  if ! kc_ok; then
    echo "ERROR: a kubeconfig still fails after the certificate switch (x509?):" >&2
    for f in "${kcs[@]}"; do
      echo "    ${f}: $(kubectl --kubeconfig "${f}" get nodes 2>&1 >/dev/null | tail -1)" >&2
    done
    echo "    Point server: at https://${HARVESTER_HOSTNAME} and remove certificate-authority-data, or re-run 07." >&2
    exit 1
  fi
  echo "    ${kcs[*]} work with the new certificate"
fi

if [[ -n "${STORAGE_DOMAIN_CLASSES:-}" ]]; then
  echo
  echo "==> Storage placement (Scripts/harvester-storage-where; image downloads may still be running)"
  HARVESTER_KUBECONFIG="${KUBECONFIG_HARVESTER}" "${SCRIPT_DIR}/harvester-storage-where" || true
fi

echo
echo "==> Done. Next step: Scripts/08_create_rancher_vms.sh"
