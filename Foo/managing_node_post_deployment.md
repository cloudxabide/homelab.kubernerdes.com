# Adding Node Post Deployment

So... my iPXE harvester config files all point to 
```
server: http://10.10.15.100:443/
```

Which.. if I want to add a node after deploying the Let's Encrypt cert, will fail (as the LE cert has no IP-based SANs).
Therefore - if I forgot to update the harvester config to point at the hostname instead of IP - this is necessary


On snuc-01 (ssh rancher@10.10.15.111):
```
sudo sed -i.bak 's|https://10.10.15.100:443|https://harvester.prime.kubernerdes.com:443|' \
  /etc/rancher/rancherd/config.yaml /oem/90_custom.yaml /oem/harvester.config
sudo grep -n "harvester.prime" /etc/rancher/rancherd/config.yaml /oem/90_custom.yaml /oem/harvester.config
sudo systemctl restart rancherd
sudo journalctl -u rancherd -f
```

## Removing node
Status: unresolved

I went to remove my SNUC node from my 6-node Virt cluster and Longhorn wasn't having it.  Not a functional problem - but still annoying and "not good" to have a node flagged as "degraded/bad/not OK" for the remainder of that Longhorn lifetime.
Not sure what to do here - perhaps Longhorn v2 does not have the same issue?
