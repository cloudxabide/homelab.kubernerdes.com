$TTL 86400 
$ORIGIN homelab.kubernerdes.com. 
@	IN SOA      nuc-00.homelab.kubernerdes.com.  root.kubernerdes.com. ( 
            2026122201 ; Serial
            86400      ; Refresh
            7200       ; Retry
            2419200    ; Expire
            3600 )   ; Negative Cache TTL

             IN NS       nuc-00.homelab.kubernerdes.com.
             IN NS       nuc-00-02.homelab.kubernerdes.com.

; Infra Hardware devices
sophos-xgs88 	IN 	A	10.10.12.1
firewall 	IN	CNAME	sophos-xgs88.homelab.kubernerdes.com.
gateway		IN	CNAME	sophos-xgs88.homelab.kubernerdes.com.
cisco-sg300-28	IN 	A	10.10.12.2 
mikrotik-switch	IN 	A	10.10.12.3
truenas		 IN 	A	10.10.12.7

; Infra Hosts
nuc-00-02	IN	A	10.10.12.9
nuc-00		IN	A	10.10.12.10
snuc-01		IN	A	10.10.12.11	; SUSE Multi-Linux Manager (SLES 15 SP7)
mlm		IN	A	10.10.12.11	; SUSE Multi-Linux Manager; the PTR for .11 points here (MLM's identity)
librenms	IN	A	10.10.12.12
litellm		IN	A	10.10.12.13
ts-onprem	IN	A	10.10.12.14
glkvm		IN	A	10.10.12.20

; KVMs for NUCs (shared by all ENVIRONMENTs)
nuc-01-kvm	IN	A	10.10.12.111
nuc-02-kvm	IN	A	10.10.12.112
nuc-03-kvm	IN	A	10.10.12.113
nuc-04-kvm	IN	A	10.10.12.114
nuc-05-kvm	IN	A	10.10.12.115
nuc-06-kvm	IN	A	10.10.12.116
snuc-01-bmc	IN	A	10.10.12.121

; Load Balancer for Harvester Cluster(s) - one LB per Harvester Cluster
; These are the Host Address - define VIP elsewhere

; Workstations
cyberpunk	IN	A 	10.10.12.245
vision		IN	A	10.10.12.246
blackmesa	IN	A	10.10.12.247
wall-e		IN 	A	10.10.12.248
wheatley-wifi	IN 	A	10.10.12.249
jarvis		IN 	A	10.10.12.250	; Hermes Agent behind nginx (*.homelab wildcard)
hermes		IN	CNAME	jarvis
*.jarvis		IN 	A	10.10.12.250
spark-e		IN 	A	10.10.12.251
wheatley	IN 	A	10.10.12.252
los-alamos	IN	CNAME	wheatley

docs            IN      CNAME   cloudxabide.github.io.

; DHCP pool (10.10.13.128-.254; PTRs in db-13)
$GENERATE 128-254 dhcp-$ IN A 10.10.13.$
