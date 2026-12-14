$TTL 86400 
$ORIGIN enclave.kubernerdes.com. 
@	IN SOA      nuc-00.homelab.kubernerdes.com.  root.kubernerdes.com. ( 
            2026121402 ; Serial
            86400      ; Refresh
            7200       ; Retry
            2419200    ; Expire
            3600 )   ; Negative Cache TTL

             IN NS       nuc-00.homelab.kubernerdes.com.
             IN NS       nuc-00-02.homelab.kubernerdes.com.

; Rancher Cluster
rancher         IN      A       10.10.13.30
rancher-01      IN      A       10.10.13.31
rancher-02      IN      A       10.10.13.32
rancher-03      IN      A       10.10.13.33
; Observability Cluster
observability           IN      A       10.10.13.40
observability-01        IN      A       10.10.13.41
observability-02        IN       A      10.10.13.42
observability-03        IN       A      10.10.13.43
; Apps Cluster
apps            IN      A       10.10.13.50

; Load Balancer for Harvester Cluster(s) - one LB per Harvester Cluster
; These are the Host Address - define VIP elsewhere

; Hardware Devices in the 1xx range
; NUC cluster (Harvester Edge)
harvester	IN	A	10.10.13.100
nuc-01		IN	A	10.10.13.101
nuc-02		IN	A	10.10.13.102
nuc-03		IN	A	10.10.13.103
nuc-04		IN	A	10.10.13.104
nuc-05		IN	A	10.10.13.105
nuc-06		IN	A	10.10.13.106



; Application Wildcard Endpoints
; Separate from the apps cluster VIP (.50, Kubernetes API): this is the
; ingress endpoint (80/443) for user apps, created by hand on the Harvester LB.
*.apps.enclave.kubernerdes.com. 	IN 	A 	10.10.13.51

; Docs hosted at github pages
docs.enclave.kubernerdes.com.   IN      CNAME   cloudxabide.github.io.

; Harbor CNAME
harbor.enclave.kubernerdes.com.	IN	CNAME nuc-00.enclave.kubernerdes.com.
