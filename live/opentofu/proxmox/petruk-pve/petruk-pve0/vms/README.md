# Proxmox VE - Virtual Machines

## Reserved outside this repository

Another repository creates and manages these VM ids and two resource pools on `petruk-pve0`. Do not reuse the ids, and do not add, change or remove those pools here.

| VM id     | What                                                             | Address                             |
| --------- | ---------------------------------------------------------------- | ----------------------------------- |
| `119`     | a CI VM                                                          | DHCP reservation in `dnsmasq_hosts` |
| `120`     | a CI emulator VM                                                 | static, `10.10.99.20`               |
| `121`     | an orb provider VM                                               | DHCP reservation in `dnsmasq_hosts` |
| `122`     | an orb template builder VM (stopped, cloned into templates)      | DHCP reservation in `dnsmasq_hosts` |
| `130-149` | short-lived orb VMs, created and destroyed at runtime by a token | DHCP from the LAN range             |

The reservations are entries of `dnsmasq_hosts` in the OPNsense vault (`live/ansible/playbooks/opnsense/vars/vault.yaml`).
