locals {
  provider_vars   = read_terragrunt_config(find_in_parent_folders("provider.hcl"))
  datacenter_vars = read_terragrunt_config(find_in_parent_folders("datacenter.hcl"))
  node_vars       = read_terragrunt_config(find_in_parent_folders("node.hcl"))

  network_yaml = {
    for idx, mac_addresses in yamldecode(sops_decrypt_file(format("%s/network.enc.yaml", get_terragrunt_dir()))).mac_addresses :
    mac_addresses.name => mac_addresses
  }

  # ------------------------------------------------------------------
  # Fireactions hosts
  # ------------------------------------------------------------------
  # A Fireactions pool is host-local: each host independently maintains its own
  # `replicas` count and there is no cross-host scheduler. Several hosts form
  # one logical pool purely by sharing the same runner labels, so scaling out is
  # "add an entry here, add it to the Ansible inventory, re-run the playbook".
  #
  # Adding a host requires a matching entry in network.enc.yaml for the MAC.
  #
  # MEMORY BUDGET - petruk-pve0 is OVERCOMMITTED on allocation.
  #   Physical 251.5 GiB, allocated 354 GiB (+102.5 GiB, ~141%) with these four
  #   hosts. Measured touched memory before -03/-04 was 174 GiB with 77 GiB
  #   available, and a Fireactions host only faults in ~7 GiB idle / ~24 GiB
  #   with every small runner busy. So the realistic add is +14 GiB idle and
  #   +48 GiB under full CI load - it fits, but the node's spare memory is now
  #   the thing that runs out first. Watch `free -g` on petruk-pve0, not the
  #   allocation figure.
  #
  #   The swing factor is cantrik-01/02/03: 120 GiB allocated, ~9 GiB touched,
  #   and balloon=0 so none of it can be reclaimed as Talos takes on workload.
  #   1panel is NOT slack either - it holds all 64 GiB and its guest genuinely
  #   uses ~49 GiB. If the node needs headroom back, shrink cantrik (or give it
  #   a balloon), not these hosts.
  #
  #   NOTE: shrinking the Fireactions pools does NOT relieve host memory
  #   pressure. floating = 0 means Proxmox commits the full `vm_memory_mib`
  #   regardless of how many microVMs are running inside. Only this value moves
  #   the host-level number.
  #
  # CPU - the node has room, which is why scaling out beats raising replicas.
  #   petruk-pve0 has 40 cores / 80 threads and measured 85% idle at load ~13.
  #   At 8 vCPU per host the pools asked for 32 vCPU (small 16 + medium 8 +
  #   large 8), 4x the host, and on 2026-11-27 /proc/pressure/cpu showed 20-80%
  #   "some" stall with load 8-18 on every host: API test shards hit their
  #   8-minute timeout and 2 s Playwright specs hit their 30 s limit. Hosts are
  #   now 16 vCPU and small is 6 per host (28 vCPU asked, ~1.75x). Node vCPU
  #   allocation goes from 106 to 138 of 80 threads (~1.7x) - fine while the
  #   node sits this idle; recheck `top` on petruk-pve0 after the change.
  #
  #   SIX HOSTS (fireactions-05/06 added 2026-11-27): 96 vCPU for Fireactions,
  #   node allocation ~170 of 80 threads (~2.1x), memory allocation +64 GiB to
  #   ~418 GiB of 251.5 (~166%). That fits only while cantrik-01/02/03 stay
  #   stopped or ballooned; watch `free -g` on petruk-pve0 with CI busy.
  #
  #   reboot_after_update = true: changing cores REBOOTS the host and kills its
  #   running CI jobs. Apply one host at a time (-target), when CI is quiet.
  hosts = {
    # 113-117 since 2026-11-27: all four hosts were recreated (the 16 vCPU apply
    # replaced them) and a fifth and sixth added, so the block is contiguous.
    # containerd_disk_cache overrides the containerd disk's cache mode for one
    # host (see vm_containerd_disk_cache below).
    "fireactions-01" = { vm_id = 113 }
    "fireactions-02" = { vm_id = 114 }
    "fireactions-03" = { vm_id = 115 }
    "fireactions-04" = { vm_id = 116 }
    "fireactions-05" = { vm_id = 117 }
    "fireactions-06" = { vm_id = 118 }
  }

  # 8 cores x 2 sockets = 16 vCPU per host.
  vm_cpu_cores   = 8
  vm_cpu_sockets = 2
  vm_memory_mib  = 32768

  # Root device.
  vm_root_disk_size = 50

  # Dedicated device for the Containerd devmapper thin pool. Thin-provisioned,
  # so this is a ceiling rather than an upfront allocation. Addressed in the
  # guest as /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_drive-scsi1 (the scsi1
  # slot), which is stable across reboots unlike /dev/sdb. Ubuntu 26.04 no
  # longer creates the scsi-SQEMU_QEMU_HARDDISK_<serial> link, so the serial
  # below is not part of the path any more; the playbook's preflight reads it
  # with lsblk and refuses to wipe a disk whose serial does not match. Keep the
  # interface (scsi1) and the serial in step with the fireactions vars.
  #
  # Cut from 200 GiB to 100 GiB to buy back allocation on local-lvm for the
  # Harbor data disk. This is not tight: measured usage was 1.36% of a 190 GiB
  # pool across 4 microVMs (~600 MiB each), and the base image size ceiling per
  # microVM is 30 GiB, so 100 GiB still covers every pool running at once.
  #
  # LVM CANNOT SHRINK A THIN VOLUME IN PLACE. Applying a reduction here means
  # the disk is destroyed and recreated empty, which wipes the devmapper pool
  # and every cached runner image on that host. Do it one host at a time so the
  # other keeps serving CI, and re-run the playbook's `containerd` tag
  # afterwards to rebuild the pool. See the Fireactions README.
  vm_containerd_disk_size   = 100
  vm_containerd_disk_serial = "containerd"

  # Cache mode of the containerd disk. Every microVM gets its own devmapper
  # snapshot device, and the guest page cache is per device, so each microVM
  # reads its base image blocks from this disk again: measured 475 MB read and
  # 14 MB written by one microVM from boot to exit (2026-12-23). With "none"
  # those reads reach the node's NVMe, which carries every VM disk. With
  # "writethrough" the node's page cache serves the repeated reads, and writes
  # are still on disk before they complete. Measured on 2026-12-23 over the same
  # 10 minutes: ~25 MB read per microVM with writethrough against ~547 MB with
  # none. A changed cache mode stays pending until the VM is stopped and
  # started (an apply alone does not do it), so drain the host, apply with
  # -target, then `qm shutdown` and `qm start` it, one host at a time.
  vm_containerd_disk_cache = "writethrough"

  vm_defaults = {
    node_name           = local.node_vars.locals.node
    bios                = "ovmf"
    machine             = "q35"
    started             = true
    protection          = false
    on_boot             = true
    reboot_after_update = true
    scsi_hardware       = "virtio-scsi-single"
    pool_id             = "virtualmachines-pool"
    tags                = ["ci", "fireactions"]

    # Starts AFTER harbor-01 (order 4). The runner image is pulled through
    # Harbor's ghcr.io proxy cache, so on a cold boot of the node the registry
    # has to be up before the pools start trying to refill.
    startup = [
      {
        order      = 5
        up_delay   = 10
        down_delay = 10
      }
    ]
    agent = [
      {
        enabled = true
      }
    ]
    clone = [
      {
        vm_id = 9002 # ubuntu26-cloudinit (Ubuntu 26.04 LTS since 2026-11-27)
      }
    ]
    operating_system = [
      {
        type = "l26"
      }
    ]
    # `type = "host"` is REQUIRED: Firecracker needs /dev/kvm inside the guest,
    # which only works when the host CPU virtualization extensions are passed
    # through. petruk-pve0 already runs with kvm_intel.nested=Y; the playbook
    # live/ansible/playbooks/pve/enable-nested-virtualization.yaml makes that
    # persistent and verifiable.
    cpu = [
      {
        cores   = local.vm_cpu_cores
        type    = "host"
        sockets = local.vm_cpu_sockets
        numa    = true
        flags   = ["+aes"]
      }
    ]
    # Ballooning is disabled (floating = 0) on purpose. Firecracker microVMs
    # claim real memory, so letting the host reclaim it under pressure would
    # kill in-flight CI jobs. This is what makes these VMs hard-committed
    # against the node's memory budget.
    memory = [
      {
        dedicated = local.vm_memory_mib
        floating  = 0
      }
    ]

    vga = [
      {
        type = "serial0"
      }
    ]
    efi_disk = [
      {
        datastore_id = "local-lvm"
        type         = "4m"
      }
    ]
    disk = [
      {
        interface    = "scsi0"
        datastore_id = "local-lvm"
        size         = local.vm_root_disk_size
        cache        = "none"
        aio          = "io_uring"
        backup       = true
        iothread     = true
        ssd          = true
      },
      # Excluded from backups: every byte on it is a reproducible container
      # image layer, and it is wiped into an LVM thin pool by Ansible.
      {
        interface    = "scsi1"
        datastore_id = "local-lvm"
        size         = local.vm_containerd_disk_size
        serial       = local.vm_containerd_disk_serial
        cache        = local.vm_containerd_disk_cache
        discard      = "on"
        aio          = "io_uring"
        backup       = false
        iothread     = true
        ssd          = true
      },
    ]
    serial_device = [
      {
        device = "socket"
      }
    ]
    rng = [
      {
        source    = "/dev/urandom"
        max_bytes = 1024
        period    = 1000
      }
    ]
  }
}

terraform {
  source = "git::https://github.com/kholisrag/iac-modules.git?ref=proxmox-vms/v0.1.0"
}

prevent_destroy = false

include "parent" {
  path = find_in_parent_folders("root.hcl")
}

inputs = {
  vms = { for name, host in local.hosts : name => merge(local.vm_defaults, {
    name        = name
    vm_id       = host.vm_id
    description = format("Fireactions GitHub Actions Runner Orchestrator VM (%s)", name)

    disk = [
      local.vm_defaults.disk[0],
      merge(local.vm_defaults.disk[1], {
        cache = lookup(host, "containerd_disk_cache", local.vm_containerd_disk_cache)
      }),
    ]

    cloud_init = {
      datastore_id = "ssd"
      user_data    = sops_decrypt_file(format("%s/user-data.enc.yaml", get_terragrunt_dir()))
      network_data = sops_decrypt_file(format("%s/network-config.enc.yaml", get_terragrunt_dir()))
      meta_data = yamlencode({
        "instance-id"    = name
        "vm-id"          = host.vm_id
        "vm-name"        = name
        "local-hostname" = format("%s.homelab", name)
      })
    }

    network_device = [
      {
        bridge      = "vmbr1"
        model       = "virtio"
        mac_address = local.network_yaml[name].mac_address
        queues      = 8
      }
    ]
  }) }
}
