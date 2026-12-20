# AutoYaST profiles (homelab servers)

Served from nuc-00 at `http://10.10.12.10/ipxe/autoyast/<host>.xml`. A host's
DHCP entry (`etc/dhcpd.d/dhcpd-hosts.conf`) sends it to `ipxe/homelab.ipxe`,
whose install entry passes `autoyast=` to the SLES installer.

| Profile | Host | OS | Role |
|:--|:--|:--|:--|
| `snuc-01.xml` | snuc-01 (10.10.12.11, alias `mlm`) | SLES 15 SP7 | SUSE Multi-Linux Manager 5.2 server |

## Install media

The SLES 15 SP7 Full ISO, loop-mounted on nuc-00 by `/etc/fstab` (`ro,nofail`,
listed after the `/srv/www` bind mount it lives under):

    /srv/www/htdocs/images/SLE-15-SP7-Full-x86_64-GM-Media1.iso
      -> /srv/www/htdocs/OS/SLE-15-SP7-Full-x86_64-GM-Media1

Check a new ISO before mounting: `checkmedia <iso>` (embedded SHA-256 and SUSE signature).

## snuc-01: install

1. Boot snuc-01 from the network (through its BMC, `snuc-01-bmc`, 10.10.12.121). It
   is headless, so watch the serial console on ttyS4.
2. From the homelab menu, pick **snuc-01: SLES 15 SP7 for Multi-Linux Manager
   (AutoYaST)**. This erases `/dev/nvme0n1`: a pre-script wipes it first.
3. During the install, `sshd=1` lets you log in as root@10.10.12.11 with the bootstrap
   password and read `/var/log/YaST2/y2log` if something fails. The **SSH
   debug** entry boots the same installer without AutoYaST and doesn't touch the disk.
4. After about 5 minutes (about 830 packages from nuc-00) it reboots into the installed system.
   `ssh -i ~/.ssh/id_ed25519-kubernerdes mansible@snuc-01` from nuc-00.

Result: `/` btrfs 128 GB, `/var/lib/containers` XFS ~825 GB (MLM's podman
volumes), EFI 512 MB. firewalld allows ssh, http, https, 4505-4506/tcp. The
ISO repos stay configured on purpose, for installs that don't need MLM.

## snuc-01: after the install

Change the bootstrap password for root and mansible, then run
`Scripts/snuc-01/build_snuc-01.sh` on snuc-01 as root. It registers SLES, the
Containers module and the **SUSE Multi-Linux Manager Server Extension for SLE**
5.2 with SCC (it asks for the two codes; they stay out of git), patches the
system and installs `mgradm`/`mgrctl`. Then deploy MLM under its role name:

    sudo mgradm install podman mlm.homelab.kubernerdes.com

MLM's FQDN becomes its permanent identity (web UI, Salt master, client repo
URLs). Renaming it later is a documented but multi-step procedure.
