# Storage domains: gen10 vs gen13

The prime (and community) Harvester cluster has two hardware generations:

| Domain | Nodes | Role | Holds |
|:--|:--|:--|:--|
| `gen13` | nuc-04, nuc-05, nuc-06 | workers | **everything by default**: VMs, their disks, images |
| `gen10` | nuc-01, nuc-02, nuc-03 | control plane | only what is placed there on purpose: platform services (Harvester's monitoring) and Rancher Manager etcd VMs |

**Rule:** a volume's replicas, and the VM using it, stay inside one domain. Nothing spans both generations.

## How it's enforced

1. **Longhorn node tags = generation.** `07_post_configure_harvester.sh` tags every Longhorn node with its gen (`gen10` / `gen13`), from `NODES_<gen>` in `env.d/<env>.sh`.
2. **The class name says where the data lives.** One StorageClass per domain, `<gen>-<replicas>r`, with Longhorn `nodeSelector: "<gen>"`:
   - `gen13-3r` — 3 replicas, one on each gen13 node. **The default class.**
   - `gen10-3r` — 3 replicas, one on each gen10 node, for platform services (monitoring).
   - `gen10-1r` — 1 replica, best-effort locality, for etcd VMs (etcd replicates itself).

   Defined in one line, `STORAGE_DOMAIN_CLASSES` in `env.d/<env>.sh` (`<class>:<tag>:<replicas>:<dataLocality>`).
3. **Strict mode** (`LONGHORN_STRICT_SELECTORS=true`): Longhorn's `allow-empty-node-selector-volume` and `allow-empty-disk-selector-volume` are set to `false`. Every node is tagged, so a volume **without** a domain (e.g. the stock `harvester-longhorn` class) can't place replicas anywhere. It fails loudly instead of spreading across generations.
4. **Images carry their domain.** A VM root disk is created on the *image's* own hidden `lh-<uid>` class, built from the image's `storageClassParameters`, not on the class picked in the UI. So `07` imports every image with its domain's parameters (including `nodeSelector`), and names it after the class: `<image>-gen13-3r`, `sl-micro-x86-64-6-2-gen10-1r`. **Pick the image with the suffix of the domain you want.**
5. **Monitoring is platform infrastructure, so it lives on gen10.** Harvester's rancher-monitoring add-on hard-codes `storageClassName: harvester-longhorn` and sets no node selector. `07` rewrites every `storageClassName` to `MONITORING_STORAGE_CLASS` (`gen10-3r`) and pins Prometheus, Alertmanager, Grafana, kube-state-metrics and the operator to `nuc-gen=MONITORING_NODE_GEN` (`gen10`); node-exporter still runs on every node. Volumes on another class are recreated on the new one.

## VMs: put them in the same domain

Storage is enforced by Longhorn; VM placement is not (Harvester has no cluster-wide default node affinity, and tainting gen10 would fight Harvester's own pods). Give every VM a required node affinity for its domain:

- **Key** `homelab.kubernerdes.com/nuc-gen`, **operator** `In`, **value** `gen13` (or `gen10`).
- **Harvester UI:** VM → *Node Scheduling* → "Run VM on node(s) matching scheduling rules" → required. Save it in a VM template.
- **Rancher-provisioned clusters** (observability, apps; Harvester node driver): in each machine pool's Harvester config, *Node Scheduling* → required rule as above, *and* an image ending `-gen13-3r` (or `-gen13-1r` if one is added) for the root disk.
- **SUSE Observability** (`OBS_NODE_GEN=gen13`): `21_install_observability.sh` checks, before installing, that its VMs run on gen13, that their disks and the Harvester volumes behind the guest cluster's default class are all in gen13, and stops if not. After installing it checks the chart's volumes landed in gen13 too. (Harvester's own monitoring is different: platform infrastructure, so it's on gen10.)
- **apps cluster** (`CLUSTER_NAME=apps`): split across the domains by machine pool, never within one. Pool `control-plane` (3 × control-plane + etcd) runs on gen10 next to the other platform services (`APPS_CP_NODE_GEN`); pool `worker-nodes` (3 × worker) runs on gen13 (`APPS_WORKER_NODE_GEN`). Each pool needs the node affinity *and* a root-disk image from its own domain: the workers need an image ending `-gen13-3r`. Leave **Worker** unchecked on the control-plane pool. Rancher sets roles from the pool, so `kubectl label ... worker-` is reverted within seconds, and changing the pool replaces its VMs.
- **Rancher Manager VMs:** `08_create_rancher_vms.sh` pins each to its node (`RANCHER_VM_PLACEMENT`) and refuses to run unless the image's class is in the gen10 domain.

A VM that ends up on the wrong generation still keeps its disk in the right domain (strict mode). Only its CPU and memory are on the wrong side, reading its disk over the storage network.

## Check where things are

    Scripts/harvester-storage-where              # everything
    Scripts/harvester-storage-where --problems   # only what's wrong (exit 1 if any)

Volumes: `OK` / `WRONG-DOMAIN` (a replica outside its domain) / `NO-DOMAIN` (no nodeSelector). VMs: `OK` / `CPU-ELSEWHERE`. `07` runs it at the end.

## Trade-offs

- **Three gen13 nodes, three replicas:** there is no fourth gen13 node to rebuild onto. While one is down or in maintenance, its volumes run degraded until it returns. That's the cost of the boundary.
- `vmstate-persistence` (Harvester's class for persistent EFI/TPM state) has no nodeSelector, so **in strict mode a VM with persistent EFI/TPM state can't get that volume**. No VM uses it today.
- StorageClass parameters are immutable. To change a domain class, delete it (no volumes on it) and re-run `07`.
