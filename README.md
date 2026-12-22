# homelab.kubernerdes.com

Free, as-in beer, software to run container and virtualization infrastructure by SUSE. (*)

(*) StackState (aka SUSE Observability) does require a license key.

> [!NOTE]
> This repo and associated environment was the last infrastructure project that I built before using AI assistants.  The DNS, PXE, etc.. leveraged my own experience - but... I brought Claude in to amplify the breadth of what is covered.

<table style="background-color: white;">
<tr>
<td style="background-color: white;">
<img src="Images/harvester_logo_horizontal.svg" width=150>
<img src="Images/rancher-suse-logo-horizontal-color.svg" width=150>
<img src="Images/SUSE_Linux_ES16_pos-green-stacked-1202x450-6f6d51d-1.webp" width=150>
</td>
</tr>
<tr>
<td style="background-color: white;">
<img src="Images/neuvectorlogo.svg" width=150>
<img src="Images/StackState-Color-padding.png" width=150>
<img src="Images/hauler-logo.png" width=150>
</td>
</tr>
</table>

**Associated Documentation Site:** The Narrative form guide for this repo is located at https://docs.homelab.kubernerdes.com/

What we are working with:
- vanilla installation of all the projects using "community bits"
- additionally we focus on doing the same but using SUSE Prime which involves some slight modifications
- and eventually... using the established connection/relationship to the SUSE Prime source, we will create an "air-gapped" installation

> A single-codebase deployment framework for building a Kubernetes homelab using SUSE Rancher, Harvester, and related tooling — across Community, Prime, and Enclave environments.

This repository contains the scripts, configuration files, and documentation for deploying the full SUSE stack on small form-factor hardware (Intel NUCs). It is designed to be run against three distinct deployment environments using a shared codebase, with environment-specific behavior driven entirely by configuration.

> [!TIP] 
> This is not an official SUSE repository. It is a personal lab environment designed to explore and demonstrate the platform using straightforward, repeatable methods.

---

## Quick start: Rancher in AWS (hybrid, prime)

Builds `rancher-01` in AWS with OpenTofu. Needs `tofu`, the AWS CLI with credentials, and the S3 state
bucket already created (one-time; see [OpenTofu/aws/README.md](OpenTofu/aws/README.md)).

```bash
mkdir -p ~/Developer/Projects; cd $_
# Archive an existing checkout instead of clobbering it
[ -d "homelab.kubernerdes.com" ] && { i=1; while [ -d "homelab.kubernerdes.com-$(date +%F)-$(printf '%02d' $i)" ]; do ((i++)); done; mv homelab.kubernerdes.com "homelab.kubernerdes.com-$(date +%F)-$(printf '%02d' $i)"; }
git clone https://github.com/cloudxabide/homelab.kubernerdes.com.git; cd homelab.kubernerdes.com/OpenTofu/aws

# Copy in pre-populated ("hydrated") files kept one level above the checkout, outside the repo, with
# real values already filled in. If you don't have them yet, start from the repo's own
# example.tfvars and backend.hcl.example instead (both copies are gitignored).
cp ../../../prime.tfvars-homelab prime.tfvars
cp ../../../backend.hcl-homelab  backend.hcl
cat prime.tfvars

# State passphrase: awsctl reads TF_VAR_state_passphrase from ~/.config/homelab/creds if not exported
# build = tofu init + apply + write the outputs file + countdown until rancher-01 accepts SSH as sles.
# NUC00_HOST also copies the outputs file to nuc-00, where Scripts/env.sh reads it.
ENVIRONMENT=prime NUC00_HOST=nuc-00 ../../Scripts/awsctl build
```

`build` finishes by printing the next steps: register the BYOS image, point nuc-00's `rancher-aws` record at
the Elastic IP, and run 09 + 10 from nuc-00 (details: "First deploy, before Tailscale" in
[OpenTofu/aws/README.md](OpenTofu/aws/README.md)). Day-to-day: `Scripts/awsctl status|stop|start|ssh|destroy`
(`stop` when idle keeps the Elastic IP and disk and stops the compute charge).

---

## Goals

- Single codebase that can build out a complete environment end-to-end
- Environment selection via a single config variable — no forking, no duplicating scripts
- Deploy: 
  - Harvester (SUSE Virtualization) 
  - RKE2 
  - Rancher Manager 
  - StackState (SUSE Observability)
  - NeuVector (SUSE Security) running on an RKE2 "Apps" Cluster
- Human-readable documentation that explains not just *what* to run, but *why*

---

## Environments

| Environment | Description | Subnet | Domain | Nodes |
|:-----------:|:------------|:------:|:-------|:------|
| **Homelab** | Common infrastructure utilized by any of the other Environments | 10.10.12.0/24 | homelab.kubernerdes.com | nuc-00 (+ VMs: nuc-00-02, librenms, litellm, ts-onprem, jarvis), snuc-01 (SUSE Multi-Linux Manager) |
| **Enclave** | SUSE software synced via Hauler, served from a local Harbor registry (air-gapped) | 10.10.13.0/24 | enclave.kubernerdes.com | nuc-01 … nuc-06 |
| **Community** | SUSE/upstream bits pulled from public registries | 10.10.14.0/24 | community.kubernerdes.com | nuc-01 … nuc-06 |
| **Prime** | SUSE software pulled from the Prime registry over the internet | 10.10.15.0/24 | prime.kubernerdes.com | nuc-01 … nuc-06 |

All three environments share the `10.10.12.0/22` supernet and the same six NUCs, so only one environment runs at a time. Switching environments means rebuilding the Harvester cluster with a different ENVIRONMENT (its /24 and software source).

NUC nodes are `nuc-01` … `nuc-06` in every environment; the ENVIRONMENT variable (and DNS domain) differentiates them.

Cluster roles (rancher, observability, apps) use fixed last octets (see [IP Assignments](#ip-assignments)):
- rancher = $IP_PREFIX.30
- observability = $IP_PREFIX.40
- apps = $IP_PREFIX.50 (K8s endpoints)
- apps = $IP_PREFIX.51 (Application endpoints)

![Environment Overview](Images/Environment_Overview.png)

Network and hardware diagram (source and how to update it: [Diagram/](Diagram/README.md)):

![Homelab diagram](Diagram/homelab.png)


**Milestones:** Prime MVP → Enclave → Community

---

## Repository Structure

```
.
├── Scripts/
│   ├── env.sh                    # Master config: sets ENVIRONMENT, IP_PREFIX, VIPs; sources env.d/
│   ├── env.d/
│   │   ├── community.sh          # Community-specific vars (public registry sources)
│   │   ├── prime.sh              # Prime-specific vars (SUSE registry, token)
│   │   └── enclave.sh            # Enclave-specific vars (Harbor URL, Hauler paths)
│   │
│   ├── 07_post_configure_harvester.sh       # Cloud images, StorageClass, VM network, cloud-init templates
│   ├── 08_create_rancher_vms.sh             # Rancher Manager VMs + Harvester load balancer
│   ├── 09_install_RKE2_for_rancher_manager.sh  # RKE2 on the Rancher node(s); fetch kubeconfig (onprem|aws)
│   ├── 10_install_rancher_manager.sh        # cert-manager + Rancher Manager
│   ├── 20_install_security.sh               # NeuVector on the apps cluster
│   ├── 21_install_observability.sh          # SUSE Observability
│   ├── 30_deploy_apps.sh                    # Sample workloads (HexGL, chell-test)
│   │
│   ├── install_RKE2.sh           # Install RKE2 on a cluster node; run on each node as root
│   ├── install_RKE2_postboot.sh  # Post-reboot kubeconfig setup (SL-Micro path)
│   ├── awsctl                    # AWS side: build|status|stop|start|ssh|destroy (wraps OpenTofu/aws)
│   ├── wake_host                 # Wake-on-LAN helper
│   │
│   ├── modules/common/           # Shared steps: cert-manager install, Let's Encrypt certs
│   │                             #   (rancher, rancher-aws, observability)
│   ├── nuc-00/                   # Admin host: infra services, cert deploy hooks, backups
│   ├── jarvis/                   # Hermes Agent VM build + config migration
│   └── librenms/                 # LibreNMS (SNMP monitoring) VM install
│
├── Files/
│   ├── nuc-00/                   # Admin host configs: BIND zones, dhcpd (+ dhcpd.d/ per env),
│   │                             #   TFTP/iPXE + Harvester PXE configs
│   ├── jarvis/                   # nginx vhost for Hermes
│   └── CloudConfigurationTemplates/  # cloud-init YAML templates for VMs
│
├── OpenTofu/aws/                 # AWS VPC, rancher-01, Tailscale, Route 53 (hybrid placement)
├── Diagram/                      # Network/hardware diagram: inventory.yaml → homelab.png
├── DeepDive/                     # Topic write-ups (air-gap, GitOps/Fleet, security demos, upgrades)
├── Foo/                          # Scratch notes and test scripts
├── Images/                       # Logos and architecture images
├── Hardware.md                   # Hardware inventory, power, and cost
├── Network_Devices.md            # Switch/firewall port maps and cabling
├── Product_Overview.md           # What each SUSE product does here
└── PLAN.md                       # Working plan / roadmap
```

---

## How Environment Switching Works

Environment differences live in a few places:

1. **`Scripts/env.d/${ENVIRONMENT}.sh`**: variables that differ between environments (registry URLs, credentials, chart sources). The common `env.sh` sources this file automatically based on the `ENVIRONMENT` variable, and sets `IP_PREFIX`, the VIPs, and the kubeconfig paths.

2. **Per-environment files under `Files/nuc-00/`**: one BIND zone per environment (`db.<env>.kubernerdes.com`), one dhcpd include per environment (`etc/dhcpd.d/dhcpd-<env>.conf`), and one Harvester PXE config set per environment and version (`srv/www/htdocs/ipxe/configs/<env>/<version>/`).

The numbered scripts (`07_`, `10_`, `20_`, etc.) contain **no environment conditionals**. They read from `env.sh` and behave correctly for whichever environment is active. This keeps the main scripts readable and avoids branching logic scattered throughout the codebase.

Product placement (`RANCHER_LOCATION` / `OBS_LOCATION` = `onprem|aws`) is a separate axis from ENVIRONMENT; see the AWS quick start above and [OpenTofu/aws/README.md](OpenTofu/aws/README.md).

Shared, reusable steps live in `Scripts/modules/common/`. Environment-specific *steps* (e.g. Enclave's Hauler sync and Harbor setup, Prime registry auth) are planned for `Scripts/modules/<env>/` and are not in the repo yet.

### Setting the environment

```bash
export ENVIRONMENT=community   # or prime, enclave
source Scripts/env.sh
```

---

## IP Assignments

All IPs are derived from `${IP_PREFIX}` defined in `env.sh`.

| Last Octet | Hostname | Purpose |
|:----------:|:---------|:--------|
| .30 | rancher | Rancher Manager VIP (Harvester load balancer) |
| .31-.33 | rancher-01/02/03 | Rancher Manager nodes |
| .40 | observability | Observability cluster VIP |
| .41-.43 | observability-01/02/03 | Observability nodes |
| .50 | apps | Applications cluster VIP (Kubernetes API) |
| .51 | *.apps | Applications ingress (80/443) |
| .100 | harvester | Harvester cluster VIP |
| .101-.106 | nuc-01 … nuc-06 | Harvester nodes |
| .128-.254 | dhcp-N | DHCP pool (e.g. `apps-*` nodes) |

Wildcard DNS: `*.apps.${ENVIRONMENT}.kubernerdes.com` → `${IP_PREFIX}.51`

Homelab (`10.10.12.0/24`) infra hosts: nuc-00-02 (.9, DNS secondary + SSH bastion with Fail2Ban), nuc-00 (.10, admin host: BIND, dhcpd, PXE, Apache, libvirt; no Docker), snuc-01 (.11, alias mlm: SUSE Multi-Linux Manager on SLES 15 SP7), librenms (.12), litellm (.13), ts-onprem (.14), NanoKVMs nuc-0[1-6]-kvm (.111-.116), jarvis (.250).

### Other reserved ranges (keep these from overlapping)

| Range | Use |
|:------|:----|
| 172.16.0.0/23 | Home IoT VLAN |
| 172.17.0.0/16 | Docker's default `docker0` bridge (every Docker host) — never use for a VPC |
| 172.18.0.0/16 | prime AWS VPC |
| 172.19.0.0/16 | Reserved for Harbor's Docker network (pin it on the future Harbor host; Docker would otherwise auto-pick 172.18, the prime VPC) |
| 172.24.0.0/16 | community AWS VPC |
| 192.168.128.0/24 | Harvester storage network |

nuc-00 reaches the AWS VPCs through ts-onprem (10.10.12.14, Tailscale), so no Docker network on nuc-00 may
use a VPC range: a local bridge on the same range wins and the traffic never leaves nuc-00.

---

## Day 0 — Design and Plan

**Prerequisites**

- 6 x NUCs (or similar hardware) for Harvester nodes (3 control-plane + 3 workers; 3 is the minimum)
- 1 x admin workstation (I use a fourth NUC as `nuc-00`)
- Internet connectivity (Community and Prime) or pre-synced Hauler store (Enclave)
- [Hardware Overview](./Hardware.md)

For Prime and Enclave: SUSE Prime portal access — request a license from your SUSE Account Team.

---

## Day 1 — Build

1. Build the **Admin Host** (`nuc-00`)
2. Configure **infra services** on `nuc-00` (DNS, DHCP, TFTP: `Scripts/nuc-00/post_install_infra.sh`) and the `nuc-00-02` DNS secondary VM
3. *(Enclave only, planned)* Hauler sync of all artifacts and a local Harbor registry
4. Build the **Harvester Cluster** (`nuc-01` … `nuc-06`) via PXE (iPXE menu on `nuc-00`) or USB
5. Run `07_post_configure_harvester.sh`: cloud images, StorageClass, VM network, cloud-init templates, rancher-monitoring add-on
6. Run `08_create_rancher_vms.sh`: Rancher Manager VMs and their Harvester load balancer (`.30`)
7. Run `09_install_RKE2_for_rancher_manager.sh`: RKE2 on the Rancher nodes (wraps `install_RKE2.sh` + postboot) and fetches the kubeconfig
8. Run `10_install_rancher_manager.sh`: cert-manager + Rancher Manager (Let's Encrypt cert via `modules/common/`; Vault ClusterIssuer when Vault is present on `nuc-00`)
9. Create the observability and apps clusters from Rancher Manager
10. Run `20_install_security.sh`: NeuVector on the applications cluster
11. Run `21_install_observability.sh`: SUSE Observability stack
12. Run `30_deploy_apps.sh`: sample workloads (HexGL, chell-test)

For Rancher in AWS (`RANCHER_LOCATION=aws`), steps 6–7 are replaced by `Scripts/awsctl build`; see the quick start above.

---

## Day 2 — Operate

- Backups: `Scripts/nuc-00/backup_from_admin.sh`, `backup_vm.sh`
- Certificate renewal hooks on `nuc-00`: `cluster-cert-deploy`, `harvester-cert-deploy`, `jarvis-cert-deploy`
- Upgrades: [DeepDive/Infrastructre_Upgrade_Procedures.md](DeepDive/Infrastructre_Upgrade_Procedures.md)
- Security demo: [DeepDive/Security_Demo.md](DeepDive/Security_Demo.md) (Monitor → Protect against `chell-test`)
- RBAC: TBD

---

## Reference

- [Harvester Releases](https://github.com/harvester/harvester/releases)
- [Rancher Manager — Helm CLI Quick Start](https://ranchermanager.docs.rancher.com/getting-started/quick-start-guides/deploy-rancher-manager/helm-cli)
- [Hauler Documentation](https://docs.hauler.dev/docs/intro)
- [HashiCorp Vault PKI Secrets Engine](https://developer.hashicorp.com/vault/docs/secrets/pki)
- [cert-manager Vault Issuer](https://cert-manager.io/docs/configuration/vault/)
