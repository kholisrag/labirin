# Proxmox VE - Virtual Machines

## Reserved outside this repository

VM id `119` and one resource pool on `petruk-pve0` belong to a CI VM that another repository creates and manages. Do not reuse the id, and do not add, change or remove that pool here. Its DHCP reservation is the last entry of `dnsmasq_hosts` in the OPNsense vault (`live/ansible/playbooks/opnsense/vars/vault.yaml`).
