# Ansible: patching the homelab

`patch.yml` patches every host in `inventory/hosts.yml`, in this order:

1. **infra_vms** (nuc-00-02, librenms, litellm, ts-onprem, jarvis) and **servers** (snuc-01), one at a time
2. **rancher** (rancher-01..03), one at a time; after a reboot it waits for `rke2-server` and port 6443, then 60 s for etcd
3. **admin** (nuc-00) last; patched, but only rebooted when asked, since every infra VM runs on it

The playbook picks the update method per host. SLES uses `zypper patch`. SL Micro (read-only root) uses `transactional-update patch`. A host reboots only when the patch needs it, and never when it is the machine running the playbook.

Not covered: Harvester nodes (upgrade through Harvester), appliances, workstations. See the header of `inventory/hosts.yml`.

## Run it

From any host that can SSH to the lab as `mansible` (and as `sles` with `~/.ssh/id_rsa-prime` for the Rancher nodes), normally nuc-00:

```bash
cd Ansible
ansible-playbook patch.yml                          # everything
ansible-playbook patch.yml --limit infra_vms        # one group
ansible-playbook patch.yml --limit nuc-00-02        # one host
ansible-playbook patch.yml -e patch_reboot=false    # patch only, report pending reboots
ansible-playbook patch.yml --limit nuc-00 -e patch_reboot=true   # reboot nuc-00 (not from nuc-00)
ansible all -m ping                                 # reachability check
```

Installing Ansible on the controller (ansible-core is enough, the playbook uses only built-in modules):

```bash
python3 -m venv ~/.venvs/ansible && ~/.venvs/ansible/bin/pip install ansible-core
```

Targets need `python3`. Check the SL Micro hosts (litellm, rancher-0x) first: `ansible all -m ping`.

## sudo

The playbook doesn't use `become`. It runs each privileged step as `sudo -n <exact command>`. Ansible's `become` wraps everything in `/bin/sh -c`, so a sudoers allow-list can't match it, and allowing `/bin/sh` would be the same as `NOPASSWD: ALL`.

So a host can keep `NOPASSWD: ALL`, or move to an allow-list with a password for everything else, as nuc-00-02 does (`Files/nuc-00-02/etc/sudoers.d/mansible`, installed by `Scripts/nuc-00-02/configure_sudo_mansible.sh`). The commands an allow-list needs for `patch.yml`:

| Host type | Commands (exact) |
|:--|:--|
| SLES | `/usr/bin/zypper --non-interactive refresh` · `/usr/bin/zypper --non-interactive patch --auto-agree-with-licenses --with-interactive` · `/usr/bin/zypper needs-rebooting` · `/usr/bin/systemctl reboot` |
| SL Micro | `/usr/sbin/transactional-update --non-interactive patch` · `/usr/bin/systemctl reboot` |

If you change a command in `tasks/patch_host.yml`, change it in the sudoers files too.
