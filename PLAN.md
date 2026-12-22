# PLAN.md


# Conventions, Constraints, Rules, etc...

Credentials NEVER go in this repo.  I will utilize the strategy I have documented [Workstation ENV Management](https://github.com/cloudxabide/devops/blob/main/Workstation_ENV_Management.md).  Essentially, there will be a $HOME/.bashrc.d/(CONCERN) with a matching folder $HOME/.config/(CONCERN) and, if necessary, a matching $HOME/.config/(CONCERN)/creds file that will be sourced by ~/.bashrc.d/creds


# Deployment Steps
## Day 0
- [x] decide on domain and IP scheme (already decided for this project)
- [ ]

## Day 1
- [ ] Build "admin node" (DHCP, DNS, PXE)
- [ ] Retrieve bits (ISO for Harvester and SL-Micro 6.2) and host from admin node
- [ ] Burn ISO to USB stick (alternate: setup PXE on admin node)
- [ ] Install Harvester
  - [ ] Harvester Post-Install (create VMnet, ssh-key, CloudConfigurationFiles, upload Images, create namespaces for each cluster)
- [ ] Install Rancher Manager
  - [ ] Deploy 3-nodes with name prefix: rancher, namespace: vms-rancher
  - [ ] Create IPPool: ippool-rancher=$IP_PREFIX.30
  - [ ] Create Load-Balancer
    - name: lb-rancher
    - backend-server-selector: Key=harvesterhci.io/vmNamePrefix,Value=rancher
    - ports: rancher-http:80,  rancher-https:443, rancher-k8s-api:6443, rancher-rke2:9345
    - health-check: port=6443, period=5s, timeout=3s, success-threshold=1, failure-threshold=3
  - [ ] Install RKE2 on 3 nodes, gather KUBECONFIG
  - [ ] Install Rancher Manager on rancher-manager K8s cluster
- [ ] Add Harvester to Rancher Manager
  - [ ] Enable Harvester Add-On
  - [ ] Add Harvester cluster, retrieve string
  - [ ] Add string to Harvester
- [ ] Install Observability
  - [ ] Create IPPool: ippool-o11y=$IP_PREFIX.40
  - [ ] Create Load-Balancer
    - name: lb-rancher
    - backend-server-selector: Key=guestcluster.harvesterhci.io/name,Value=observability
    - ports: observability-http:80,  observability-https:443, observability-k8s-api:6443, observability-rke2:9345
    - health-check: port=6443, period=5s, timeout=3s, success-threshold=1, failure-threshold=3
  - [ ] Create 3 x VMs using Rancher Manager and Harvester provider
    - cluster name: observability
    - pool name: control-plane
    - machine count: 3
    - CPUs: 8, Memory: 16
    - Image Volume: sl-micro.x86_64-6.2-base-qcow-gm.qcow2
    - Networks | Network: vmnet-vms
    - (Click "Show Advanced") User Data: User Data Template: sl-micro-6.2-generic
- [ ] Install Apps Cluster


## Day 2
- [ ] Configure Backups to utilize TrueNAS
- [ ] Run SUSE Security (NeuVector) demo walkthrough — see [Security_Demo.md](Security_Demo.md)

## Hybrid (AWS) — after the on-prem Day 1 baseline works
Controlled by `RANCHER_LOCATION` / `OBS_LOCATION` = `onprem|aws` (Scripts/env.sh). Hybrid cloud: the AWS-hosted Rancher manages downstream clusters on-prem (Harvester) and in AWS. Not valid for `enclave`. The AWS side is built and torn down on its own and links to on-prem only at connectivity, DNS, and cluster import. Infra code: [OpenTofu/aws](OpenTofu/aws/README.md).
- [x] Decide connectivity: Tailscale (VPC `AWS_VPC_CIDR` ↔ 10.10.12.0/22)
- [x] Decide DNS: AWS Rancher is `rancher-aws.${BASE_DOMAIN}` (Route 53 + static nuc-00 record); on-prem keeps `rancher.${BASE_DOMAIN}`
- [ ] OpenTofu remote state backend (S3) with OpenTofu state encryption, outside this repo
- [x] OpenTofu: single-AZ VPC, subnets, security groups, 1 x EC2 rancher-01 (SL Micro 6.1 BYOS; 6.2 not in AWS yet) + Elastic IP, Route 53 record, node-driver IAM user (written, not yet applied)
- [x] Find the AMI: SUSE owner 013907871322, `suse-sle-micro-6-1-byos-v*-hvm-ssd-x86_64` (6.2 not published yet)
- [ ] First `tofu apply`; on first boot confirm cloud-init ran (ssh sles@, hostname rancher-01) and os-release NAME=SL-Micro
- [ ] Register the BYOS instance: `transactional-update register -r <regcode>`
- [ ] nuc-00 DNS: uncomment `rancher-aws` in db.<env>.kubernerdes.com with the Elastic IP; switch it to <vpc>.0.30 once Tailscale is up
- [ ] Tailscale: subnet router in the VPC, nuc-00 advertises 10.10.12.0/22
- [ ] Reuse 09/10 scripts against EC2 nodes (resolve RANCHER_NODE_0x from `tofu output` instead of Harvester VMIs)
- [x] Let's Encrypt for Rancher in AWS: own cert for rancher-aws.<env>, issued/renewed in-cluster by cert-manager (Route 53 DNS-01, instance role); nuc-00 wildcard untouched (written, not yet run)
- [ ] Integration step (e.g. `Scripts/40_connect_hybrid.sh`): bring up the tunnel, add DNS records, import Harvester + on-prem downstream clusters into the AWS-hosted Rancher
- [ ] Cloud downstream cluster: provision an RKE2 cluster on EC2 from Rancher (Amazon EC2 node driver / cloud credential)
- [ ] Apply SUSE Security + Observability agents to both on-prem and AWS downstream clusters
- [ ] (Optional) Observability in AWS (`OBS_LOCATION=aws`); size EC2 for the SUSE Observability profile
- [ ] Cost estimate + teardown procedure (`tofu destroy`), document in docs site

## Open follow-ups (from the 2026-12-22 nuc-00 rebuild-readiness review)
- [ ] **VM backups, local:** never run. `backup_vm.sh` has never created `backups/nuc-00` on TrueNAS. Decide between a one-off run, a weekly systemd timer (Sun 03:00), or both. Backups are cold: each VM is down while its disk copies (about 43 GB in total). nuc-00-02 down = no SSH through the bastion.
- [ ] **VM backups, off-site (revisit later):** S3 Standard, about $1–2/month for current + previous copy. Bucket versioning plus a lifecycle rule keeping 1 noncurrent version. Push from TrueNAS Cloud Sync so nuc-00 needs no AWS credentials. Encrypt client-side, since the images hold Hermes/Slack tokens and host keys.
- [ ] **apps cluster (Rancher, Edit Config):** uncheck Worker on the `control-plane` pool, and set the `worker-nodes` pool image to `sl-micro-x86-64-6-2-base-qcow-gm-gen13-3r`. Today the worker disks are on gen10 (`harvester-storage-where` flags them). Both changes replace VMs.
- [ ] **kubectl version skew:** nuc-00 has kubectl 1.33, the clusters run 1.34 and 1.36. Set `KUBECTL_MINOR=v1.35` in `post_install_infra.sh` and re-run that section.
- [x] **~/.hauler on nuc-00:** RGS credentials, image lists and manifests removed from ~root and ~mansible (2026-12-22).
- [ ] **More homelab hosts on the *.homelab cert:** mlm (snuc-01) and librenms. Add a `<host>-cert-deploy` hook and list it in `homelab_cert_issue.sh`.
- [ ] **Cockpit on jarvis (:9090)** still uses its self-signed cert. Optionally have `jarvis-cert-deploy` copy the homelab cert to `/etc/cockpit/ws-certs.d/`.
- [ ] **Landing page (`index.html`):** "Hermes Dashboard" and "Hermes by Jarvis" open the same Hermes login. Several enclave links point at an environment that isn't built.
- [ ] **iPXE: split community vs prime** (community bits from GitHub, prime bits from SUSE SCC). Plan: one common iPXE tree, with the difference handled in the per-environment dhcpd includes (`dhcpd-<env>.conf` picks each node's entry point). `srv/www/htdocs/ipxe/` is the Dec 2 staging tree for that (`8c593aa`). It's left in place but **not served**: Harvester PXE boots from `harvester/harvester/`. Only `ipxe/homelab.ipxe` and `ipxe/autoyast/` are live (snuc-01). Known issues to fix when picking it up: `ipxe/configs/prime/v1.9.1/*` point at `ipxe/artifacts/suse-virtualization/…`, which doesn't exist, and the README's "per-environment files" paragraph names `ipxe/configs/` instead of `harvester/harvester/<env>/`.
- [ ] **NTP for enclave:** when an air-gapped enclave is built it needs a local time source. chrony on nuc-00 (or the enclave infra host) with `allow`, UDP 123 open, and dhcpd `ntp-servers` pointed at it.

## Futures/Unknowns
- [ ] CA for Homelab
- [ ] Harbor: its own VM (or snuc-01/mlm), not nuc-00 (Harbor and Docker were removed from nuc-00 2026-12-22). Pin the compose network to 172.19.0.0/16 and add `harbor.<env>` DNS.

