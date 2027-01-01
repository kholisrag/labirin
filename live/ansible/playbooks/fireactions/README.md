# fireactions

[Fireactions](https://fireactions.io/latest/) runs ephemeral self-hosted GitHub
Actions runners inside [Firecracker](https://firecracker-microvm.github.io/)
microVMs. Every job gets a fresh microVM that is destroyed when the job ends, so
no state leaks between builds.

This playbook installs the whole stack on a Proxmox guest:

| Component | Role |
| --- | --- |
| Firecracker | VMM that boots each microVM |
| Containerd (devmapper) | Pulls runner images, hands each microVM a thin-provisioned root device |
| CNI (bridge + firewall + tc-redirect-tap) | Networking for the microVMs |
| Guest kernel | Minimal `vmlinux` every microVM boots |
| Fireactions | Orchestrator: registers runners with GitHub, scales pools |

> [!NOTE]
> This installs **upstream** [`hostinger/fireactions`](https://github.com/hostinger/fireactions)
> again (v2.2.2). It ran a fork until then — see [Why the fork](#why-the-fork)
> for what it was for and how to go back.

## Layout

```text
live/ansible/playbooks/fireactions/
├── install-fireactions.yaml   # entrypoint
├── tasks/                     # one file per component
├── templates/                 # systemd units, containerd + CNI + fireactions config
└── vars/
    ├── main.yaml              # versions, pools, sizing
    └── vault.yaml             # GitHub App ID + private key (ansible-vault)
```

The VM itself is provisioned by OpenTofu at
`live/opentofu/proxmox/petruk-pve/petruk-pve0/vms/fireactions/`.

## Prerequisites

### 1. Nested virtualization on the Proxmox node

Firecracker needs `/dev/kvm` **inside** the guest. `petruk-pve0` already runs
with `kvm_intel.nested=Y`, so this is currently satisfied — but it was set at
runtime, not persisted. Run the playbook to make it survive a reboot:

```bash
# On the Proxmox node - persists kvm_intel/kvm_amd nested=1
ansible-playbook live/ansible/playbooks/pve/enable-nested-virtualization.yaml
```

...and `cpu type = "host"` on the VM, which the OpenTofu unit already sets. After
enabling nesting the guest needs a **cold stop/start** — a reboot from inside the
guest keeps the old CPU model.

Verify from inside the VM:

```bash
ls -la /dev/kvm
grep -cE '(vmx|svm)' /proc/cpuinfo   # must be > 0
```

### 2. GitHub App

One App (`<org>-fireactions`, owned by `<org>`) serves both scopes. It has
to be **installed separately on every account** whose runners you want — the App
existing is not enough, and a missing installation shows up as a `404` on
`GET /orgs/.../installation` rather than anything more helpful.

1. Go to `https://github.com/organizations/<org>/settings/apps` →
   **New GitHub App**.
2. Name it e.g. `<org>-fireactions`. Homepage URL can be anything.
3. Uncheck **Webhook → Active**. Fireactions has no webhook handler at all — it
   maintains a standing pool of idle runners rather than reacting to queued jobs.
4. Grant:
   - **Organization permissions → Self-hosted runners**: Read and write
   - **Repository permissions → Administration**: Read and write
     (this is what repository-scoped runners register through)
5. Under **Where can this GitHub App be installed?** choose *Any account*. Not
   strictly needed while every pool is org-scoped, but it is what lets you add a
   repository-scoped pool under a different account later without recreating the
   App.
6. Create the App, note the **App ID**, then **Generate a private key** and keep
   the downloaded `.pem`.
7. **Install App** on the `<org>` organisation — that is the only scope the
   pools register with today. A repository-scoped pool would additionally need
   the App installed on *that repository's owner*; installing on the org does
   nothing for another account.

Fireactions resolves the installation per pool at runtime
(`FindOrganizationInstallation` / `FindRepositoryInstallation`), so nothing has
to be pinned in the config.

### 3. Secrets

Both values live in `vars/vault.yaml`, encrypted with `ansible-vault` against the
repo-level `.vault_pass` (itself SOPS-encrypted as `.vault_pass.enc`):

```bash
# Materialise the vault password if you have not already
sops -d .vault_pass.enc > .vault_pass && chmod 600 .vault_pass

# Fill in the App ID and paste the PEM
ansible-vault edit live/ansible/playbooks/fireactions/vars/vault.yaml
```

The playbook refuses to run while the placeholders are still in place. The
rendered `/etc/fireactions/config.yaml` contains the private key in cleartext and
is written `0600 root:root` with `no_log: true` on the templating task.

#### Rotating the App's private key

GitHub accepts several keys for one App at the same time, so the old key keeps
working until every host has the new one.

1. In the App's settings, under **Private keys**, choose **Generate a private
   key**. GitHub lists each key by its SHA256 fingerprint.
2. Replace the PEM in the vault with `ansible-vault edit`, as above. Then check
   that the vault holds the new key. This prints a public fingerprint, never the
   key, and it has to match the one GitHub shows:

   ```bash
   ansible-vault view live/ansible/playbooks/fireactions/vars/vault.yaml |
     sed -n '/BEGIN.*PRIVATE KEY/,/END.*PRIVATE KEY/p' | sed 's/^ *//' |
     openssl pkey -pubout -outform DER | openssl sha256 -binary | base64
   ```

3. Merge. The apply drains and restarts all six hosts, one at a time.
4. Confirm the same fingerprint on **every** host, fireactions-06 included:

   ```bash
   ssh fireactions-01.internal.khol.is "sudo sed -n '/BEGIN/,/END/p' /etc/fireactions/config.yaml |
     sed 's/^ *//' | openssl pkey -pubout -outform DER | openssl sha256 -binary | base64"
   ```

5. Only then delete the old key on GitHub, and delete the downloaded `.pem`.
   After that, never revert the vault commit: it would restore a dead key.

### 4. Host resolution

Every host has a static DHCP reservation and an internal DNS record, applied from
`live/ansible/playbooks/opnsense/vars/vault.yaml`:

| Host | MAC | IP | DNS |
| --- | --- | --- | --- |
| fireactions-01 | `<mac-from-network.enc.yaml>` | `<fireactions-01-ip>` | `fireactions-01.<internal-domain>` |
| fireactions-02 | `<mac-from-network.enc.yaml>` | `<fireactions-02-ip>` | `fireactions-02.<internal-domain>` |
| fireactions-03 | `<mac-from-network.enc.yaml>` | `<fireactions-03-ip>` | `fireactions-03.<internal-domain>` |
| fireactions-04 | `<mac-from-network.enc.yaml>` | `<fireactions-04-ip>` | `fireactions-04.<internal-domain>` |

The reservations live in `dnsmasq_hosts` (applied with
`manage-dnsmasq-host-overrides.yaml`) and the A records in `unbound_hosts`
(applied with `manage-local-dns.yaml`). A new host needs an entry in both.

> [!NOTE]
> `opnsense_host` in that vault is `opnsense.<public-zone>`. A workstation whose
> `/etc/resolver/` only covers `<internal-domain>` cannot resolve it, and every
> OPNsense playbook then fails with `nodename nor servname provided`. Fix it at
> the resolver rather than per-run — pointing the whole zone at OPNsense is one
> file:
>
> ```bash
> sudo mkdir -p /etc/resolver
> echo 'nameserver <pve-host-ip>' | sudo tee /etc/resolver/<public-zone>
> ```
>
> Overriding with `-e opnsense_host=<ip>` does **not** work: the certificate has
> no IP SAN, so TLS verification fails, and disabling verification is not an
> acceptable workaround.

Then add each to `~/.ssh/config`, which is what the inventory's `ansible_host`
values resolve through:

```sshconfig
Host petruk-pve0-fireactions-01
    hostname <fireactions-01-ip>
    port 22
    user ansible
Host petruk-pve0-fireactions-02
    hostname <fireactions-02-ip>
    port 22
    user ansible
Host petruk-pve0-fireactions-03
    hostname <fireactions-03-ip>
    port 22
    user ansible
Host petruk-pve0-fireactions-04
    hostname <fireactions-04-ip>
    port 22
    user ansible
```

> [!NOTE]
> The IPs are not contiguous with `-01`/`-02`: `.13` and `.14` were already taken
> by `harbor-01` and `rustfs-01` when `-03`/`-04` were added. The MACs skip
> `:22`/`:23` for the same reason.

A reservation only takes effect at the guest's next DHCP negotiation. To move a
guest that is still holding a pool lease, without rebooting it:

```bash
# Detached so the SSH connection dropping does not kill the restart
sudo systemd-run --on-active=3 --unit=dhcp-refresh --collect /bin/sh -c \
  'rm -f /run/systemd/netif/leases/*; systemctl restart systemd-networkd'
```

The microVMs are recreated when networkd restarts, so the runners re-register
under new names — harmless, but expect ~1 minute of churn.

## Usage

```bash
source .labirin_venv/bin/activate

# Everything
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/fireactions \
  live/ansible/playbooks/fireactions/install-fireactions.yaml

# A single component (tags: dependencies, firecracker, containerd, cni, kernel, fireactions)
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/fireactions \
  live/ansible/playbooks/fireactions/install-fireactions.yaml --tags containerd
```

> [!WARNING]
> The `containerd` tag wipes `fireactions_containerd_device` and converts it into
> an LVM thin pool. The pre-flight check refuses to touch a device with mounted
> filesystems, but it cannot tell "empty disk" from "disk you care about".

## Pools and sizing

Four tiers are defined in `vars/main.yaml`. Pick one with `runs-on`:

| Tier | `runs-on` | Registers with | vCPU | RAM ceiling | Replicas/host | Idle cost | All busy |
| --- | --- | --- | --- | --- | --- | --- | --- |
| small | `fireactions-small` | `<org>` org | 2 | 4 GiB | 4 | ~2.4 GiB | 10 GiB |
| medium | `fireactions-medium` | `<org>` org | 4 | 8 GiB | 2 | ~1.4 GiB | 16 GiB |
| large | `fireactions-large` | `<org>` org | 8 | 12 GiB | 1 | ~0.8 GiB | 12 GiB |
| | | | | | **7 per host** | **~4.6 GiB** | **38 GiB** |

`replicas` is per-host, so with five shared hosts the concurrency is 5×: **20
`small` runners org-wide**, plus 10 `medium` and 5 `large` — with every
host on the shared labels. A host held as a canary is not, and § *The canary*
below has the figures for that.

`small` carries the entire org: **12 `runs-on` declarations** across
`security.yml` (7), `release.yml` (3), `ci.yml` and `pr-title-lint.yml` — and
**zero** target `medium` or `large`. Concurrent PRs stack that fan-out, which is
what kept jobs queueing at 5 replicas. `medium` and `large` are kept at 1 anyway:
an idle microVM costs ~0.7 GiB and effectively no CPU, so keeping them registered
lets a workflow adopt those labels without a config change.

Every tier is **organisation-scoped**, so only workflows in `<org>`
repositories can see these runners.

Each tier also carries an explicit spec label (`fireactions-2vcpu-4gb` etc.) if
you prefer to pin by shape rather than by name.

### The infra host

**fireactions-06 serves only `fireactions-infra`, and only its microVMs may
reach the Proxmox API.** garwa-app's `infra-plan` and `infra-apply` run there
(garwa-app issue 4115); a test in that repo fails if any other workflow names
the label. Every other host keeps the full egress block, so a PR's code or a
third-party action on the shared pools cannot reach the node or its login page.

The egress firewall (`tasks/egress-firewall.yaml`) drops every RFC1918 and
link-local destination from `fireactions-br0` except DNS and 1Panel HTTPS. The
infra host adds one more set, `allowed_infra_tcp`: exact address and port pairs
from `vault_fireactions_egress_allowed_infra_tcp` in `vars/vault.yaml`, written
as `"address:port"` strings, accepted before the private-network drop. On the
other hosts the set and its rule are not rendered at all.

**It is a whole host because Fireactions cannot separate pools on the
network.** It hard-codes one CNI network for every pool, so all pools on a host
share `fireactions-br0` and one subnet, and nftables can only tell hosts apart.
A shared pool on the infra host would reach Proxmox too.

The switch is `host_vars/fireactions_vm_06.yaml` beside the fireactions
inventory, setting `fireactions_infra_host: true` (the canary's mechanism, but
permanent). That host's `fireactions_pools` resolves to `fireactions_infra_pools`
alone: 3 microVMs of the small shape, labels `self-hosted` and
`fireactions-infra`. The shared tiers lose one host, 4 `small`, 2 `medium` and 1
`large`.

**This pool is trying the Ubuntu 26.04 runner image**, set by
`fireactions_infra_runner_image` in `vars/main.yaml`; every other pool stays on
24.04. To go back, set the pool's `image` to `fireactions_runner_image` and
merge: only fireactions-06 drains and restarts, and it pulls the 24.04 image
from Harbor again. The image repository's bump job moves this tag in the same
pull request as `fireactions_runner_image`, so merging one restarts this host
too: do not merge it during a long garwa-app `infra-apply`.

**Rolling it out takes two applies, in this order.** Merging runs the
unattended `--tags fireactions`, which moves the host's pools; the firewall is
not in that tag, so then run, from the repo root:

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/fireactions/inventory.yaml \
  live/ansible/playbooks/fireactions/install-fireactions.yaml \
  --tags egress-firewall --limit fireactions_vm_06 --check --diff
```

and again without `--check`. Pools first means the host stops serving shared
jobs before it can reach Proxmox. Check with `sudo nft list set inet
fireactions_egress allowed_infra_tcp` on fireactions-06 (one element) and on any
other host (no such set).

### The canary

A host can be taken out of the shared pool for the length of a rollout window,
so a kernel or VMM change can be proven on one host before the other three get
it. The switch is a single file beside the fireactions inventory, in its
`host_vars/` directory, and no such file exists while no window is open:

```yaml
# inventories/petruk-pve/petruk-pve0/pve-vms/fireactions/host_vars/fireactions_vm_01.yaml
fireactions_canary: true
```

**Creating it is the on switch and deleting it is the off switch.** There is no
`false` variant — `vars/main.yaml` defaults the name, so an absent file is a
host that is not a canary. Neither direction needs an edit to `vars/main.yaml`
and neither needs a manual step on a box: the label lives inside the unattended
`--tags fireactions` apply, so **merging the file is the operation** — which is
also why it never reaches `main` ahead of a window. Both of the pull requests
that carry it in and back out are *written* ahead of one, which is a different
act; see [Opening and closing a window](#opening-and-closing-a-window) below.

It must go beside *that* inventory. `fireactions_vm_01` also appears in
`pve-vms/all/inventory.yaml`, but that file's only group is `all_vms`, and this
play runs against `fireactions_all` — so `host_vars/` next to `all/` would be
read by nothing and the apply would go green having changed no label.

All three of that host's pools drop their shared labels for one flat set,
`self-hosted` + `fireactions-canary`:

| `runs-on` | Outside a window | With one canary |
| --- | --- | --- |
| `fireactions-small` | 32 | 24 |
| `fireactions-medium` | 4 | 3 |
| `fireactions-large` | 4 | 3 |
| `fireactions-canary` | 0 | 10 |

> [!WARNING]
> **On a canary host the three tiers are indistinguishable.** They carry the
> same labels, so `runs-on: fireactions-canary` cannot pick a shape — a job
> needing 12 GiB may land on a 4 GiB `small` and be OOM-killed. Size canary
> work for the *small* tier, not for the tier you think you asked for.

> [!IMPORTANT]
> **The flip restarts fireactions on that host**, because rendering the config
> notifies the restart handler. Both directions therefore destroy that host's
> microVMs and kill whatever jobs they hold — up to 10, and only those actually
> running something. Check nothing is mid-CI before flipping, and re-run what
> died; nothing retries it for you.

Leaving a canary on costs 8 of the org's 32 `small` runners and strands 10
microVMs on a label nothing dispatches to, so no `host_vars/` file sets
`fireactions_canary` outside a window — its absence is the off state, and
`grep -l fireactions_canary host_vars/` answers whether one is open. Never pick
the infra host as a canary: the flag would change nothing there.

> [!NOTE]
> A repository-scoped tier (`fireactions-repo-small`, registered with
> this repo) was removed once that work moved into the `<org>` org.
> Upstream does not support that scope; only the fork does. To bring it back, switch to the fork
> (see [Why the fork](#why-the-fork)) and set `repository: <owner>/<repo>` on a pool
> *instead of* `organization` + `group_id`, and install the App on that repo's
> owner. `group_id` must be omitted there: user accounts have no runner groups,
> and the two scopes are mutually exclusive per pool. The scopes are never
> interchangeable — GitHub does not offer an org runner to a repo-scoped
> workflow, or the reverse, even with identical labels.

#### Opening and closing a window

**Two pull requests bound a window, and both are open before either one
merges.** They are stacked, and the stacking is forced rather than stylistic:
the off switch is a deletion, and a deletion needs its target present in the
base it is opened against. A branch cut from `main` that removes a `host_vars/`
file `main` does not have leaves nothing to compare, and GitHub will not open a
pull request for it — so the second one is based on the first.

| | Base | Head | Diff |
| --- | --- | --- | --- |
| **A — on** | `main` | `canary-on` | creates `host_vars/fireactions_vm_01.yaml` |
| **B — off** | `canary-on` | `canary-off` | deletes it |

**Write B first — before A merges, and so before any canary exists.** These
labels are organisation-scoped, and the gap between adding one and taking it
away again is precisely where somebody forgets: nothing outside this repository
announces that a window is open, the cost above is paid for every hour of the
forgetting, and the person who would notice is the one who opened it. The
cheapest guard is having already written the way back — as a pull request
other people can see and merge, not a local branch and not an intention.

**Writing both ahead of a window is not committing the flag file to `main`.**
Merging is still the operation: until A lands, the file exists only on
`canary-on` and B's deletion of it only on `canary-off`, so `main` stays in the
off state the whole time the two sit open. That is what lets the way back be
written while there is still nothing to switch off.

**Merging A retargets B.** This repository sets `delete_branch_on_merge: true`,
so squashing A deletes the `canary-on` branch and GitHub moves B's base to
`main`, where its diff becomes the deletion against a `main` that now carries
the file. If that retarget does not fire it is one command, not a broken
procedure:

```bash
gh pr edit <B> --base main
```

Merging B is what closes the window, carried out by the same unattended apply
that carried out A.

### There is no autoscaler

> [!IMPORTANT]
> `replicas` are **standing** microVMs, not on-demand capacity. Fireactions has
> no webhook handler and no `workflow_job` awareness — its only HTTP surface is
> `/metrics`. `Pool.Run()` simply holds the pool at `replicas` forever, replacing
> each microVM as a job consumes it. **The replica count *is* the concurrency
> limit**, so size it for the widest simultaneous fan-out you expect, not the
> average. Anything beyond it queues.

For a one-off burst there is a live lever that needs no restart and no playbook
run — but it is lost when the service restarts, so mirror any keeper back into
`vars/main.yaml`:

```bash
sudo fireactions pools scale fireactions-small --replicas 8
sudo fireactions pools ls          # CURRENT catches up to DESIRED in ~30-60s
```

### Why `mem_size_mib` is not the budget

`mem_size_mib` is a **ceiling, not a reservation**. Firecracker backs guest RAM
with a lazily-populated anonymous mmap, so a microVM only holds what the guest
has actually touched. Measured on these hosts:

```console
$ ps -eo rss,args | grep [f]irecracker      # RSS in MiB
   778  ... fireactions-large    # 12 GiB configured, idle
   684  ... fireactions-medium   #  8 GiB configured, idle
  2458  ... fireactions-small    #  4 GiB configured, running a job
  2137  ... fireactions-small    #  4 GiB configured, running a job
   584  ... fireactions-small    #  4 GiB configured, idle
```

So budget against the idle floor (always paid) and the measured busy figure, not
against `mem_size_mib`. With every tier busy that is ~38 GiB plus ~2 GiB of host,
**more than the 32 GiB a host has**, so this sizing overcommits. There is no swap
and `vm.overcommit_memory` is `0` (heuristic), so a breach takes out a microVM via
the OOM killer rather than the host. That happened to a busy `large` on each of
two hosts on 2026-12-30. Check `free -m` after raising a tier.

`small` keeps its 4 GiB ceiling rather than being trimmed to buy more replicas —
busy jobs measure 2.0–2.5 GiB, so 3 GiB would start OOM-killing real work.

### CPU, not memory, is now the ceiling

vCPU is oversubscribed ~2.75:1 against the VM's 8. That is cheap while microVMs
idle — Firecracker vCPU threads only burn host CPU when the guest is running —
but with ~5 jobs live, `vmstat` showed the host already saturated:

```console
$ vmstat 1                       # us sy id wa st gu
 ... 0 14  2  0  0 84            # 84% guest time, 1-2% idle
```

Replicas past that still help, because a CI job spends much of its life on
checkout, image pulls and SARIF uploads rather than on CPU. But the return
diminishes: **beyond ~8 per host you are mostly converting queue wait into slower
wall-clock per job.** Real headroom past this point means adding a third
Fireactions host, not a bigger number in `vars/main.yaml`.

Disk is not the constraint: each microVM writes ~600 MiB into the devmapper
thin pool (`lvs containerd` showed **1.36% used** across 4 microVMs on the
190 GiB pool it had then). That measurement is why the backing disk was cut
from 200 GiB to 100 GiB — see [Resizing the containerd disk](#resizing-the-containerd-disk).

## The runner image is ours, and comes from Harbor

`fireactions_runner_image` points at
`<registry-host>/<org>/fireactions-images/ubuntu24.04:TAG`,
not at ghcr.io and no longer at Hostinger's image directly. That is Harbor's own
`<org>` project on `harbor-01` (`live/ansible/playbooks/harbor/`), which
`<org>/fireactions-images` pushes to on every build — **not** the `ghcr` proxy
cache, which is the same path with `ghcr/` in front and is now the fallback.

The proxy was the pull path until the image grew to ~1.9 GB. Its first pull of
a tag fetched from ghcr.io, across the ISP, what the build had just pushed from
this LAN; it evicts a tag 7 days after its last pull; and every pull needed
ghcr.io up and `vault_harbor_ghcr_*` valid. The pushed copy has none of that —
and no upstream either, so **a tag has to be in Harbor before
`fireactions_runner_image` names it** (`200` is present, `404` is not):

```bash
curl -so /dev/null -w '%{http_code}\n' \
  "https://<registry-host>/api/v2.0/projects/<org>/repositories/fireactions-images%252Fubuntu24.04/artifacts/<tag>"
```

our own `<org>/fireactions-images`
derives from the same Hostinger base, pinned by digest, and adds three things —
each unreachable by any other mechanism:

- **A `run.sh` shim.** Fireactions' in-guest agent starts the runner with a fixed
  six-variable environment allowlist, so a Dockerfile `ENV`, `/etc/environment`,
  a systemd `Environment=` and a pool `metadata:` entry all go nowhere.
- **`/etc/resolv.conf` pointing at `10.10.1.1`.** The upstream image bakes
  `1.1.1.1` and `8.8.8.8`, so **no microVM could resolve `*.<internal-domain>`** —
  which is why Athens was configured correctly for days and served nothing while
  CI stayed green. Measured in
  Measured; tracked in the consuming project's own issue tracker.
- **A patched `Runner.Worker.dll`**, from `-a1abf5a` onward, so `actions/cache`
  reaches `<cache-host>` instead of GitHub. The shim is not
  enough on its own: the runner reads `ACTIONS_RESULTS_URL` out of every job
  message and writes it over whatever the environment held — a second overwrite,
  independent of the allowlist above.
  Tracked in the consuming project's own issue tracker.

> [!WARNING]
> **The runner can undo that third one by itself.** `--jitconfig` leaves no
> `config.sh --disableupdate`, so a mid-life self-update replaces `/opt/runner/bin`
> and the patch is gone. It degrades **silently** — the cache server proxies
> anything it does not serve straight to GitHub, so no job fails and nothing goes
> red. The image warns at boot; the evidence is the server's own counters:
>
> ```bash
> curl -s https://<cache-host>/metrics | grep '^cache_'
> ```

> [!IMPORTANT]
> **The package is private, and the escape hatch changes because of it.**
> containerd here carries no registry credentials and does not need any on this
> path: Harbor's `<org>` project is public — verified, an anonymous token against
> `/v2/<org>/fireactions-images/ubuntu24.04/manifests/<tag>` returns 200.
>
> But a **direct** `ghcr.io/<org>/...` reference would fail, and that is what
> an emergency escape hatch reaches for. Fall back to
> `ghcr.io/hostinger/fireactions-images/...`, which is public — at the cost of
> the resolver fix, so expect internal names to stop resolving again.

A pool refills a microVM after **every** job, so a busy PR pulls this image
dozens of times. From the LAN that is seconds rather than a WAN round trip.

> [!IMPORTANT]
> **Harbor is now a hard dependency for CI capacity.** Fireactions pulls with
> containerd's default resolver — there is no mirror fallback and nowhere to
> put credentials, which is also why the `<org>` project is public. If
> Harbor is unreachable the pools stop replacing consumed microVMs and jobs
> queue behind whatever is still alive. `harbor-01` therefore has Proxmox
> startup order 4 and these hosts have 5.
>
> Two escape hatches, both re-run with `--tags fireactions`. A tag missing
> from the `<org>` project while Harbor is healthy: put `ghcr/` back in front of
> the vaulted path, and the proxy serves any tag ghcr.io holds. Harbor itself
> down: set `fireactions_runner_image` back to
> `ghcr.io/hostinger/fireactions-images/...`.

Jobs that pull images *inside* the microVM should use the cache too — that is
where Docker Hub's rate limit actually bites:

```yaml
- uses: docker/setup-buildx-action@v3
  with:
    install: true
    driver: docker-container
    config-inline: |
      [registry."docker.io"]
        mirrors = ["<registry-host>/dockerhub"]
```

Note there is no `http = true` / `insecure = true` here, unlike
[the upstream tutorial](https://fireactions.io/latest/tutorials/docker-registry-mirror/)
this is modelled on. That tutorial mirrors to a plain-HTTP registry bound to
the CNI gateway (`192.168.128.1:5003`); ours is real HTTPS behind 1Panel with a
publicly trusted Let's Encrypt certificate, so nothing has to be told to trust
it. The microVMs reach it over the NAT'ed CNI bridge like any other LAN
address, and resolve the name through the host's `/etc/resolv.conf`.

## Resizing the containerd disk

`vm_containerd_disk_size` in the OpenTofu unit is **100 GiB**, cut from 200 GiB
to buy back allocation on `local-lvm` for Harbor's 300 GiB data disk. The pool
measured 1.36% used across 4 microVMs. The per-microVM ceiling
(`fireactions_containerd_base_image_size`) is 40 GiB, raised from 30 GiB on
2026-12-02 for the job that builds the runner image. It is a thin ceiling: 100
GiB covers the measured usage, not every microVM filling its device at once.

### Changing the per-microVM ceiling

Merging a new `fireactions_containerd_base_image_size` is not enough. The
unattended Semaphore apply runs `--tags fireactions` only, so it never rewrites
`/etc/containerd/config.toml`. Run the `containerd` tag by hand, one host first:

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/fireactions \
  live/ansible/playbooks/fireactions/install-fireactions.yaml \
  --limit fireactions_vm_01 --tags containerd,fireactions --diff
```

On a host whose thin pool already exists this changes two things: the config
line, and a containerd restart. The pool and the cached images are left alone
(measured on 2026-12-02, 30 GiB to 40 GiB, all six hosts). Then drop `--limit`;
the play's `serial: 1` rolls the rest one at a time. `--check` is no use here:
it fails at the containerd download task, which depends on a skipped command.

Confirm on a host. Each microVM is one block device of the new size, so a host
with nine replicas lists nine:

```bash
sudo grep base_image_size /etc/containerd/config.toml
lsblk -o SIZE -n -l | sort | uniq -c
```

> [!CAUTION]
> **LVM cannot shrink a thin volume in place.** Applying a reduction destroys
> and recreates the disk empty, which wipes the devmapper pool and every cached
> runner image on that host. Any microVM running at the time dies with it.

Do it one host at a time so the other keeps serving CI:

```bash
# 1. Drain host 01 - pause its pools, release idle runners, wait for busy ones
#    (see "Restarts drain first" under Upgrading)
ssh fireactions-01.internal.khol.is 'sudo fireactions-drain oprek-sh 3600'
ssh fireactions-01.internal.khol.is 'sudo systemctl stop fireactions'

# 2. Recreate the disk
cd live/opentofu/proxmox/petruk-pve/petruk-pve0/vms/fireactions
terragrunt plan     # confirm it touches ONLY fireactions-01's scsi1
terragrunt apply

# 3. Rebuild the thin pool and restart
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/fireactions \
  live/ansible/playbooks/fireactions/install-fireactions.yaml \
  --limit fireactions_vm_01 --tags containerd,fireactions
```

Then repeat for `fireactions-02`. Growing it later is the reverse and is
non-destructive — enlarge in Proxmox, then `lvextend` the thin pool.

## Verifying

```bash
systemctl status fireactions
journalctl -u fireactions -f
fireactions pools ls
```

All runners should appear as **Idle** at
`https://github.com/organizations/<org>/settings/actions/runners`.

Then run a job against the pool labels:

```yaml
jobs:
  test:
    runs-on: fireactions-small
    steps:
      - run: uname -a && docker --version
```

To get a shell in a live microVM (default password `fireactions`):

```bash
fireactions microvm login <vm-id>
```

## Scaling out across several VMs

A pool is **host-local**: each Fireactions host holds its own `replicas` count,
and there is no cross-host scheduler. To spread one logical pool over several
Proxmox VMs, run this same playbook on each of them with the *same pool name and
labels*. All the runners register under those labels and GitHub load-balances
jobs across them; runner names get a unique suffix per microVM, so there are no
collisions.

Total concurrency is the **sum** of `replicas` over every host — there is no
global cap, so raising host count raises the ceiling.

Two hosts (`fireactions-01`, `fireactions-02`) are currently deployed. Adding a
third is:

1. Add `"fireactions-03" = { vm_id = 111 }` to `local.hosts` in the OpenTofu
   unit, plus a MAC entry in `network.enc.yaml`. The Containerd disk serial is
   scoped per-VM, so it needs no change.
2. Add `fireactions_vm_03` to
   `inventories/.../pve-vms/fireactions/inventory.yaml`.
3. Add the DHCP reservation and SSH alias, then `terragrunt apply` and re-run
   the playbook — it targets the whole group.

`vars/main.yaml` does **not** change when host count changes. Identical pool
definitions on every host is exactly what makes them one logical pool, and
per-host concurrency simply adds up.

> [!CAUTION]
> **`petruk-pve0` is overcommitted on memory allocation.** Physical 251.5 GiB,
> allocated 354 GiB (~141%) with the four hosts deployed. Allocation is not the
> number that bites — guest RAM faults in lazily — but the node's *touched*
> memory now is, measured at **199 GiB used with 52 GiB available** right after
> `-03`/`-04` came up. A Fireactions host faults in ~7 GiB idle and ~24 GiB with
> every `small` runner busy, so a full-tilt CI burst across all four is roughly
> another 60 GiB on top of idle. That still fits, but it is no longer
> comfortable. **Watch `free -g` on the node, not the allocation figure**, and
> treat a fifth host as needing headroom to come from somewhere first.
>
> The swing factor is `cantrik-01/02/03`: 120 GiB allocated, ~9 GiB touched,
> `balloon=0` so none of it is reclaimable. 1panel is
> not slack either — it holds all 64 GiB and genuinely uses ~49 GiB. If you need
> headroom back, shrink cantrik or give it a balloon.
>
> Note that **shrinking the pools does not relieve host memory pressure**.
> `floating = 0` means Proxmox commits the full 32 GiB per host regardless of
> how many microVMs run inside it. Only `vm_memory_mib` moves that number.

Adding hosts on the **same** Proxmox node does add throughput, as long as the
node has CPU to spare — and it does: petruk-pve0 is 40 cores / 80 threads and
measured **85% idle at load ~13** with two hosts running. Each host is only
8 vCPU and saturates its own share at ~5 concurrent jobs, which is precisely why
scaling out beat raising `replicas` further. Node-wide vCPU allocation is 106 of
80 threads (~1.33×) with four hosts.

Extra hosts also buy blast-radius isolation (a wedged devmapper pool now takes
out a quarter of capacity, not half) and rolling upgrades. What a second *node*
would buy beyond this is memory headroom, which is the resource actually running
low — see the caution above.

## Why the fork

> [!NOTE]
> **No longer in use.** Since v2.2.2 `fireactions_release_repo` is back on
> `hostinger/fireactions`: every pool is organisation-scoped, so reason 1 no
> longer applies, and upstream now tags `Pools` with `dive`, which fixes reason 2.
> Kept here because it is still the way back if a repository-scoped pool is
> needed again.

`fireactions_release_repo` used to point at
[`kholisrag/fireactions`](https://github.com/kholisrag/fireactions), not
`hostinger/fireactions`. Two reasons:

1. **Repository-scoped runners.** Upstream's `RunnerConfig` has an
   `organization` field marked `validate:"required"` and no repository
   equivalent, so personal (user) accounts cannot use Fireactions at all — they
   can't own organisation runners or runner groups. The fork adds `repository`,
   makes the two scopes mutually exclusive, resolves the App installation per
   scope, and defaults `group_id` to `1` where groups don't exist.
2. **A validation bug.** Upstream tags `Pools` as `validate:"required,min=1"`
   with no `dive`, so go-playground applies those rules to the *slice* and never
   descends into the elements — meaning **no field inside any pool was ever
   validated**, upstream's own `required` fields included. `fireactions
   validate` would happily accept a pool with no image and no labels. The fork
   adds `dive`.

Release assets follow upstream's naming exactly, so reverting is just
`fireactions_release_repo` and `fireactions_version`. Downloads are pinned by
SHA-256 against the release's `checksums.txt` — GitHub release assets are
mutable, and this is a fork we control, so the pin is worth having.

Fork tags track upstream with a `-personal.N` suffix
(`v2.0.5` → `v2.0.5-personal.1`).

## Upgrading

Bump `fireactions_version` in `vars/main.yaml` and re-run with `--tags
fireactions`. The config is validated with `fireactions validate` before it is
written, so a schema change in a new release fails the run instead of leaving a
broken service. See the
[upgrade guide](https://fireactions.io/latest/user-guide/upgrade-guide/).

### Restarts drain first

Every Fireactions restart stops every microVM on the host, and a runner image
bump, a config change or a version bump all restart it. Before the restart,
the `Drain Fireactions before its restart` handler runs
`files/fireactions-drain.sh` (installed as `fireactions-drain`):

1. `fireactions pools pause` on every pool, so no new microVM boots.
2. For each microVM, delete its runner through the GitHub API. GitHub refuses
   with 422 while the runner is running a job, so the delete only ever removes
   idle runners; a removed runner exits and its microVM reboots away.
3. Retry every 15 s until no busy runner is left, or until
   `fireactions_drain_timeout_seconds` (an hour) passes.

Then the restart runs as before and un-pauses the pools. With `serial: 1`,
only one host is out of the pool at a time. The script never fails the play: on
a timeout or an error it logs it and the restart kills what is left, which is
what every restart did before.

Two Fireactions behaviours rule out the simpler ways to do this. `pools scale`
down stops whichever microVM it picks, busy or not. And `pools pause` alone
leaves idle runners registered, still taking jobs that the restart would kill.

A new runner image is pulled and unpacked before the drain starts, while the old
runners keep taking jobs, so the restarted pools boot from it straight away. If
the pull fails, the play stops there and the host keeps running the old image.
Until the prune at the end of the play, both images sit in the thin pool.

To see what a drain would do without changing anything:

```bash
ssh fireactions-01.internal.khol.is 'sudo FIREACTIONS_DRAIN_DRY_RUN=1 fireactions-drain oprek-sh 0'
```

When upstream releases a new version, rebase the fork onto that tag, tag it
`vX.Y.Z-personal.1`, and let the fork's release workflow publish the assets —
then bump `fireactions_version` here.

## Guest kernel: why not Hostinger's

The upstream install docs tell you to download a prebuilt kernel from
`storage.googleapis.com/fireactions/kernels/...`. **That kernel does not work
here.** It is built without ACPI, and every virtio device is rejected at probe
time:

```text
virtio_blk: probe of virtio0 failed with error -22
```

leaving the guest with no root device, so it panics with `Cannot open root
device "vda"` and the runner never comes online. Reproduced identically on
Firecracker 1.9.1 and 1.16.1 and on both published Hostinger builds — it is the
kernel, not the VMM. There is also no `6.1` prebuilt despite the docs implying
one; the bucket only has `amd64/5.10`, `arm64/5.10` and a dated `amd64/5.10`.

This playbook uses the **official Firecracker CI kernel** instead
(`fireactions_kernel_url`), which is ACPI-capable — plus one required change:
`noapic` is removed from `fireactions_kernel_args`. With an ACPI kernel the
virtio-mmio devices are enumerated through ACPI, and `noapic` disables the
IOAPIC so they never get an IRQ (`virtio-mmio LNRO0005:01: IRQ index 0 not
found`). Both changes are needed; either alone still fails.

You will still see this in a healthy microVM — it is harmless. Firecracker
appends its own `virtio_mmio.device=` entries which collide with the regions
ACPI already claimed; the ACPI-discovered devices are the ones that work:

```text
virtio-mmio virtio-mmio.0: can't request region ... failed with error -16
```

A healthy boot shows `virtio_blk virtio0: [vda] ... 30.0 GiB` and reaches
`multi-user.target`.

## Troubleshooting

- `snapshotter not loaded: devmapper: invalid argument` — the thin pool name in
  `/etc/containerd/config.toml` must be `<volume group>-<thin pool>`, i.e.
  `containerd-thinpool`. The playbook asserts `ctr plugins ls` shows devmapper
  `ok`, so this should surface at install time.
- A pool stays below its replicas and the log shows no error — containerd may be
  waiting on udev. `sudo dmsetup udevcookies` lists a cookie that is minutes old,
  and `journalctl -u systemd-udevd` shows a worker `killed`. Restarting
  Fireactions does not help. Release the wait with the cookie from that list; it
  interrupts no microVM, and the pool refills within seconds:

  ```bash
  sudo dmsetup udevcomplete <cookie>
  ```

  `fireactions_udev_event_timeout_seconds` makes this rarer, and the
  [monitoring](../monitoring/README.md) playbook alerts on it.
- Several jobs on one host lose their runner in the same second — the host ran out
  of memory. `journalctl -k | grep 'Out of memory'` names the `firecracker`
  process the kernel killed. Until `OOMPolicy=continue` was set, systemd then
  stopped Fireactions and every other microVM on the host: on 2026-12-22 one
  `large` at its 12 GiB took eight others with it. Now only the killed microVM's
  job is lost, but the host is still short of memory, so find the job that filled
  it.
- Runners never appear in GitHub — check the App is *installed* on that pool's
  scope, not just created. Each account needs its own installation. Org pools
  need **Self-hosted runners** read+write, repository pools need
  **Administration** read+write.
- `github: finding installation for <owner>: 404` — the App is not installed on
  that account, or the installation excludes that repository.
- Pools stop refilling and the log shows a pull failure against
  `<registry-host>` — Harbor is down, its 1Panel site is broken, the `<org>`
  project is not public, or the tag was never pushed to it. Check
  `curl -fsS https://<registry-host>/api/v2.0/health` first; see
  `live/ansible/playbooks/harbor/README.md`.
- Jobs queue forever — the workflow's `runs-on` labels must match the pool's
  `labels` exactly, and the pool must be registered with *that* repository's
  scope. An org runner is never offered to a personal repo's workflow.
- The "Install the Fireactions configuration" task fails with no detail — that
  task is `no_log: true` because the repo sets `diff: always` in `ansible.cfg`
  and a diff would print the private key. Reproduce the error on the host
  instead: `fireactions validate /etc/fireactions/config.yaml`.

More: <https://fireactions.io/latest/help/troubleshooting/>
