# harbor

[Harbor](https://goharbor.io/docs/2.15.0/) here is not a place to *keep*
images — it is a **pull-through proxy cache** in front of Docker Hub, ghcr.io,
Quay and registry.k8s.io. Every image the homelab pulls goes through it once,
is stored for the project's retention window, and is served from the LAN after
that.

The immediate reason it exists is Fireactions: its microVM runner image is
pulled from ghcr.io on every pool refill, and a busy PR refills a pool a dozen
times. See
[the Fireactions tutorial this is modelled on](https://fireactions.io/latest/tutorials/docker-registry-mirror/)
and [Harbor's proxy cache docs](https://goharbor.io/docs/2.15.0/administration/configure-proxy-cache/).

| Piece | Role |
| --- | --- |
| Docker CE + compose v2 | Harbor ships as a Compose stack |
| `/data` on a dedicated disk | Registry blobs, Postgres, Redis, job logs |
| [`robertdebock.harbor`](https://github.com/robertdebock/ansible-role-harbor) | Unarchives the installer and runs `install.sh` |
| `templates/harbor.yml.j2` | Replaces the role's config — its template predates 2.15 |
| `tasks/proxy-cache.yaml` | Registry endpoints + proxy cache projects, over the API |
| `tasks/configurations.yaml` | Instance-wide settings over the API — not `harbor.yml` |
| `tasks/gc.yaml` | The garbage collection schedule — what makes retention real |

## Layout

```text
live/ansible/playbooks/harbor/
├── install-harbor.yaml    # entrypoint
├── tasks/                 # one file per component
├── templates/
│   └── harbor.yml.j2      # replaces the role's 2.6.0-era config
└── vars/
    ├── main.yaml          # versions, upstreams, proxy projects, sizing
    └── vault.yaml         # admin + Postgres passwords, upstream creds (ansible-vault)
```

The VM itself is provisioned by OpenTofu at
`live/opentofu/proxmox/petruk-pve/petruk-pve0/vms/harbor/`.

## Where the traffic actually goes

```text
  runner microVM / workstation / containerd
        |  https://<registry-host>
        v
  1Panel VM (<1panel-ip>) - OpenResty
        |  TLS terminated with the *.<internal-domain> wildcard
        |  http://<harbor-ip>
        v
  harbor-01 (<harbor-ip>) - Harbor on :80
        |  cache miss only
        v
  docker.io / ghcr.io / quay.io / registry.k8s.io
```

Two names, and mixing them up is the most likely thing to go wrong:

| Name | Resolves to | For |
| --- | --- | --- |
| `<registry-host>` | Unbound **alias** → `<panel-host>` | Every client. This is Harbor's `external_url`. |
| `<harbor-guest>` | **A record** → `<harbor-ip>` | SSH, Ansible, and the 1Panel upstream. Not a registry endpoint. |

The certificate is the Let's Encrypt wildcard OPNsense renews and pushes into
1Panel (`live/ansible/playbooks/1panel/acme-cert-updater.yaml`), so it is
publicly trusted — **no `insecure-registries` entry is needed anywhere**, and
if you find yourself adding one, something else is wrong.

## Prerequisites

### 1. DNS

Both names are applied from `live/ansible/playbooks/opnsense/vars/vault.yaml`:

| Record | Kind | Value |
| --- | --- | --- |
| `harbor-01` DHCP reservation | `dnsmasq_hosts` | `<mac-from-network.enc.yaml>` → `<harbor-ip>` |
| `<harbor-guest>` | `unbound_hosts` | `<harbor-ip>` |
| `<registry-host>` | `unbound_host_aliases` | → `<panel-host>` |

```bash
ansible-playbook live/ansible/playbooks/opnsense/manage-dnsmasq-host-overrides.yaml \
  -e opnsense_host=opnsense.<internal-domain>
ansible-playbook live/ansible/playbooks/opnsense/manage-local-dns.yaml \
  -e opnsense_host=opnsense.<internal-domain>
```

> [!NOTE]
> `opnsense_host` in that vault is `opnsense.<public-zone>`, which does not resolve
> from a workstation whose `/etc/resolver/` only covers `<internal-domain>`.
> Hence the `-e` override above — same box, and the wildcard covers it, so TLS
> still verifies.

Then add the SSH alias the inventory resolves through:

```sshconfig
Host petruk-pve0-harbor-01
    hostname <harbor-ip>
    port 22
    user ansible
```

### 2. The 1Panel reverse proxy

`<registry-host>` is nothing until 1Panel has a website for it:

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/1panel \
  live/ansible/playbooks/1panel/manage-websites.yaml
```

That playbook is where the registry-specific nginx tuning lives — see its own
section below for why a default reverse proxy is not enough.

### 3. Secrets

```bash
sops -d .vault_pass.enc > .vault_pass && chmod 600 .vault_pass
ansible-vault edit live/ansible/playbooks/harbor/vars/vault.yaml
```

`vault_harbor_admin_password` and `vault_harbor_db_password` are generated
already — both are **first-install-only**, since one seeds Harbor's admin
account and the other initialises Postgres' superuser.

> [!NOTE]
> `harbor_admin_password` is only read on the **first** install — it seeds
> Postgres and is ignored on every later run. Rotate it in the UI and mirror it
> back into the vault, or `tasks/proxy-cache.yaml` stops authenticating.

#### Upstream credentials

Every proxy cache pulls anonymously until one of these is filled in. Each pair
is HTTP basic auth — **a username and a token, never an account password**,
because Harbor stores what it is given and replays it on every cache miss.

| Vault pair | Access key | Access secret |
| --- | --- | --- |
| `vault_harbor_dockerhub_*` | Docker Hub account name (not the email) | Personal access token, *public repo read-only* scope |
| `vault_harbor_ghcr_*` | GitHub login that owns the token | **Classic** PAT with `read:packages` — fine-grained PATs carry no package scopes |
| `vault_harbor_quay_*` | Robot account `namespace+robotname`, or the literal `$oauthtoken` | The robot's token, or an OAuth access token |
| — | `registry.k8s.io` has no accounts at all | — |

Docker Hub is the one worth doing first: anonymous pulls are rate-limited **per
source IP**, and this cache is a single source IP for the whole homelab, so
without a token every CI job in the lab shares one anonymous quota.

For Quay, prefer a robot account (Organization → Robot accounts) over an OAuth
token — it is scoped to the repositories you grant it and can be revoked on its
own, where an OAuth token inherits the scopes of whoever generated it.

Half a pair fails the run in `tasks/preflight.yaml`: a username with no token
authenticates as nobody, which surfaces much later as a rate limit or a 404 on
an image that plainly exists.

##### Filling one in after the fact

Credentials are the **one thing `tasks/proxy-cache.yaml` reconciles** — the
registry endpoints and the projects themselves are create-only. So adding a
token to a cache that is already serving CI is just:

```bash
ansible-vault edit live/ansible/playbooks/harbor/vars/vault.yaml
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml --tags proxy-cache
```

Nothing is deleted and the cache stays warm. That is *why* credentials are the
exception: a registry endpoint cannot be replaced without taking its projects
with it, since a project's `registry_id` is immutable.

> [!IMPORTANT]
> Harbor never hands a stored secret back — `GET /registries` masks it as
> `*****` — so a run can see *that* a secret is set, and what username it goes
> with, but not whether it still matches the vault. **Rotating a token without
> changing the username** is invisible from the API, and needs:
>
> ```bash
> ... --tags proxy-cache -e harbor_registry_credentials_force_update=true
> ```

Each endpoint is then pinged with its stored credentials
(`POST /registries/ping`, which resolves the secret server-side). An
unreachable *anonymous* upstream is only reported — Harbor should not fail a
run because quay.io is having a morning — but an endpoint that has credentials
and is rejected fails it, because that one is ours. Set
`harbor_registry_verify_credentials: false` to skip the check entirely.

> [!NOTE]
> How much the ping proves depends on the adapter. `docker-hub` logs in for
> real (and rejects a bad token before the ping, on the write itself); the
> generic `docker-registry` adapter used for Quay and `registry.k8s.io` is
> happy as long as the registry answers. Treat a green ping there as
> "reachable", not "authenticated" — the `curl` in Troubleshooting is what
> settles it.

Every task that touches a credential — including the asserts that report on
them — runs under `no_log`. That is not decoration: a *looped* task prints its
whole loop item on failure rather than the label, and these loop over
`harbor_registries`, whose entries hold the tokens. Anything added here that
loops over the registry list, or over a result registered from it, needs the
same treatment.

## Usage

```bash
source .labirin_venv/bin/activate
ansible-galaxy role install -r requirements.yml -p .ansible/roles

# Everything
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml

# A single component (tags: dependencies, data-volume, docker, harbor,
# service, proxy-cache, configurations, gc, robots)
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml --tags proxy-cache
```

## Using the cache

The project name replaces the upstream registry host; the rest of the path is
passed through verbatim.

| Upstream | Through the cache |
| --- | --- |
| `alpine:3` | `<registry-host>/dockerhub/library/alpine:3` |
| `grafana/grafana:11` | `<registry-host>/dockerhub/grafana/grafana:11` |
| `ghcr.io/hostinger/fireactions-images/ubuntu24.04:TAG` | `<registry-host>/ghcr/hostinger/fireactions-images/ubuntu24.04:TAG` |
| `quay.io/prometheus/node-exporter:v1` | `<registry-host>/quay/prometheus/node-exporter:v1` |
| `registry.k8s.io/pause:3.10` | `<registry-host>/k8s/pause:3.10` |

> [!IMPORTANT]
> The `library/` prefix is **not optional**. Docker only expands the bare name
> `alpine` into `library/alpine` for Docker Hub itself — against any other
> registry host, `<registry-host>/dockerhub/alpine:3` is a 404.

Inside a GitHub Actions job, point BuildKit at it rather than rewriting every
`FROM`:

```yaml
- uses: docker/setup-buildx-action@v3
  with:
    install: true
    driver: docker-container
    config-inline: |
      [registry."docker.io"]
        mirrors = ["<registry-host>/dockerhub"]
```

No `http = true` / `insecure = true` here, unlike the upstream Fireactions
tutorial — that tutorial mirrors to a plain HTTP registry on the CNI gateway.
This one is real HTTPS with a publicly trusted certificate.

### The projects are public

Anonymous pull has to work: the Fireactions hosts pull the runner image with
containerd's default resolver, which carries no credentials and has nowhere to
put any. A private project would take CI down. The exposure is bounded — the
projects are reachable only from the LAN, and a proxy cache can serve only what
its upstream already serves anonymously.

### You cannot push here

Every project this playbook declares is a proxy cache, and Harbor rejects
pushes to those. Ordinary projects exist beside them, created by the
repositories that push to them and not declared here — the one the Fireactions
runner image is pulled from is such a project (`../fireactions/README.md`). If
the homelab itself ever needs to *store* an image, add an ordinary (non-proxy)
project —
and note that a project's `registry_id` cannot be changed after creation, so
the two kinds are decided once, at creation.

## Who may create a project

`harbor_project_creation_restriction` is **`adminonly`**. Harbor's default is
`everyone`, and `everyone` does not mean "everyone who has the permission" — it
means the check is **not performed at all**:

```go
if onlyAdmin && !(a.isSysAdmin(ctx, rbac.ActionCreate) || secCtx.IsSolutionUser())
```

With `everyone`, `onlyAdmin` is false and the whole condition short-circuits, so
a robot's grants are never consulted. That is why a robot deliberately created
*without* `project:create` created a project anyway, and got a `201`.

> [!IMPORTANT]
> `isSysAdmin` there is **not** `secCtx.IsSysAdmin()`, which is hardcoded
> `false` for every robot — it is
> `RequireSystemAccess(ctx, action, rbac.ResourceProject)`, an ordinary
> permission check against `/system/project`. So a **system-level robot holding
> `system:/:project:create` still creates projects under `adminonly`**, and the
> repositories that provision through one are unaffected.

What `adminonly` does stop is an ordinary user account, or a robot without that
grant, creating projects on a registry whose projects are declared in
`vars/main.yaml`.

**Checked against this host, not only against the source.** Two throwaway
system robots were minted, used, and deleted in the same play: the one holding
`system:/:project:create` created a project (`201`), the one holding only
`system:/:project:list` was refused (`403`). So the gate is on, and a
provisioning robot shaped like the first keeps working.

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml --tags configurations
```

## Garbage collection

**Retention marks; garbage collection reclaims.** A retention policy deletes the
artifact row and moves it to Harbor's artifact trash — it does not touch
`/data`. Garbage collection is the pass that walks that trash and removes the
blobs. Without a GC schedule the second half never runs, and every retention
policy on the host is bookkeeping.

That was this host's state until `tasks/gc.yaml`: `GET /system/gc/schedule`
answered `200` with an empty body and `GET /system/gc` listed **zero**
executions, while four proxy cache projects had been marking artifacts nightly
since the day Harbor came up.

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml --tags gc
```

| Var | Default | |
| --- | --- | --- |
| `harbor_gc_cron` | `0 0 3 * * *` | 03:00 daily — the proxy caches sweep at `0 0 0 * * *`, so a run reclaims what last night marked |
| `harbor_gc_delete_untagged` | `false` | see below — the job defaults it to **true** when absent |
| `harbor_gc_workers` | `1` | 1–10; outside that is a `400` |
| `harbor_gc_dry_run` | `false` | worth one `true` run before changing `delete_untagged` |

> [!IMPORTANT]
> The cron is **six fields, seconds first**, and Harbor rejects any value but
> `0` in that field. A five-field expression is accepted and means something
> else. `tasks/gc.yaml` asserts this before the API can answer `400`.

> [!NOTE]
> `GET /system/gc/schedule` returns **`200` with an empty body** when there is
> no schedule — not a `404`. A caller that checks only the status code concludes
> one exists.

### Why `delete_untagged` is off

An untagged artifact here is one of two things, and neither wants deleting on a
nightly timer:

- **something pulled through a cache by digest.** Retention's `**` tag selector
  never marks it — it has no tag to match — so `delete_untagged: true` is the
  only thing that would, and it would evict it every night. Digest-pinned pulls
  are what GitOps tooling makes.
- **an un-tagged manifest in `oprek-sh` or `oprek-sh-internal`**, which are
  ordinary projects rather than caches. `/data` is not backed up, and there is
  nothing to restore from.

Tagged artifacts are untouched either way — GC removes blobs belonging to
artifacts that are already deleted, and a child manifest referenced by a
multi-arch index is not listed as untagged at all.

**Checked against a real run rather than argued.** The first GC this host has
ever had completed `Success`, purging 5 manifests and 9 blobs for 3,952,811
bytes. The 60 artifacts in the two non-cache projects were enumerated by digest
before and after: **none was removed**, including all 44 tagged and
immutable-flagged ones, and including the single untagged artifact — which is
what `delete_untagged: false` claims and the only way to see it is a run.

```bash
# what a run reports, after the fact
curl -fsS -u "$ADMIN" http://127.0.0.1/api/v2.0/system/gc?page_size=1 \
  | jq '.[0] | {job_status, job_parameters}'
```

`job_parameters` grows `freed_space`, `purged_blobs` and `purged_manifests`
once the run ends — that is where "did it actually reclaim anything" is
answered.

The cost is a leak: a digest-only cache entry is now reclaimed by nothing. That
is bounded and visible where the alternative is not, and it is one variable to
change once a `dry_run: true` run shows what it would take.

## System robot grants

Other repositories automate against this Harbor as system-level robots. Those
robots are **created by hand, once**; `--tags robots` reconciles only what they
are allowed to do.

```bash
ansible-playbook -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/harbor \
  live/ansible/playbooks/harbor/install-harbor.yaml --tags robots
```

### It only ever widens

`PUT /robots/{id}` **replaces** a robot's permission set — Harbor has no
add-a-grant call. So a declaration that is merely incomplete revokes whatever
it forgot, and the owner of that robot finds out days later as a 403 inside
their own playbook. `tasks/robots.yaml` therefore compares the live grants
against the declared ones and **stops** if applying the declaration would
remove any.

Narrowing a robot stays a deliberate act in the UI. That is the right way
round: narrowing is the direction that breaks other people's automation, and it
should not happen as a side effect of running the installer.

### The declaration is vaulted

`harbor_system_robots_managed` defaults to `vault_harbor_system_robots_managed`
and is empty unless the vault sets it, which skips the tasks entirely.

Not because a robot's account name is a secret. This repository is public, and
this Harbor serves private projects belonging to repositories that are not —
the names of those accounts, and of the projects they can reach, are theirs to
publish rather than ours. `vars/main.yaml` carries the schema and an example
with placeholder names.

### Two traps in Harbor's robot API

**`GET /robots` lists system robots only.** With no `q=` it defaults to
`Level=system, ProjectID=0`. Listing a *project* robot needs
`?q=Level=project,ProjectID=<id>` and the numeric id — there is no
`/projects/<name>/robots` endpoint in 2.15; that returns 404. A caller that
forgets this gets an empty list rather than an error, and a create-if-missing
loop built on it creates a duplicate on every run.

**A robot creating a robot cannot exceed itself.** `isValidPermissionScope`
requires the new robot's grants to be a subset of the creator's, matched on
`(kind, namespace)` and then on `(resource, action, effect)`. So a robot with
`robot:create` on a project still cannot mint a credential stronger than its
own — but it also cannot mint one holding a permission it lacks, which is the
half that surprises people: to create a pull-only robot, the creator needs
`repository:pull` itself.

## Sizing

| | |
| --- | --- |
| vCPU | 4 (2 cores × 2 sockets) |
| RAM | 8 GiB, balloons to 4 GiB |
| Root disk | 50 GiB, `local-lvm`, backed up |
| `/data` | 300 GiB, `local-lvm`, **not** backed up |

Harbor's published recommendation is 4 vCPU / 8 GiB / 160 GiB. The disk is
larger than that because the recommendation is for a registry holding your own
artifacts, and this one holds a week of everything the homelab pulls from the
internet. Proxy cache projects get a 7-day retention policy automatically, so
300 GiB is a working set rather than an archive.

Trivy is **not** deployed — `install.sh` only ships it when invoked as
`install.sh --with-trivy`, and the role calls it with no flags. Scanning a
pull-through cache would mean scanning the whole internet. Adding it later
means raising the RAM.

`/data` being excluded from backups is deliberate: almost every byte is a
cached upstream layer that re-pulls on demand, and everything else — projects,
registry endpoints, retention — is declared in `vars/main.yaml` and re-applied
by `--tags proxy-cache`. The recovery path is "re-run Ansible", not "restore".

**Robot accounts are the exception, and this used to say otherwise.** Nothing
here creates one; `--tags robots` reconciles the *grants* of robots that
already exist, and a robot Harbor has lost is recreated by hand — see
[System robot grants](#system-robot-grants). A robot's secret is shown once, at
creation, and is not recoverable from the database either, so restoring one is
a new secret and a re-distribution regardless of what Ansible knows.

Paying for this disk is what shrank the Fireactions containerd disks from
200 GiB to 100 GiB in the same change; see that playbook's README.

## How much of the role we actually use

`robertdebock.harbor` is thin — three tasks and a handler — and we use two of
the three:

| Role does | We |
| --- | --- |
| Unarchives the official installer to `/home/harbor` | keep it |
| Templates `harbor.yml` | **overwrite it** — see below |
| Runs `./install.sh` from a handler | keep it |
| — | install Docker ourselves (`tasks/docker.yaml`) |
| — | prepare `/data` ourselves (`tasks/data-volume.yaml`) |

**Its `harbor.yml` template does not work with Harbor 2.15.** It is frozen at
the 2.6.0 schema, and 2.15's `prepare` indexes `jobservice.job_loggers` with no
fallback, so `install.sh` dies before writing a single container config:

```text
File "/usr/src/app/utils/configs.py", line 232, in parse_yaml_config
  config_dict['job_loggers'] = js_config["job_loggers"]
KeyError: 'job_loggers'
```

`tasks/harbor-config.yaml` therefore writes `templates/harbor.yml.j2` over the
role's file. It cannot be done by overriding the template, because Ansible
resolves a `template:` src from inside a role against the role's own
`templates/` directory first — a same-named file here is never reached. Both
tasks notify the same `Run installer` handler, and handlers run once after
every task that notified them, so `install.sh` is invoked exactly once, against
our file.

Two other things that template fixed along the way: `data_volume` is now driven
by `harbor_data_mount` instead of being hardcoded, and `_version` matches the
release we install rather than saying `2.6.0` (harmless on a fresh install —
only `harbor-migrator` reads it — but wrong to leave for a future in-place
upgrade).

The role also declares no dependencies, so **it does not install Docker** — the
docker roles in its `requirements.yml` exist only for its Molecule scenario.

### Quay uses the generic adapter

`harbor_registries` gives quay.io `type: docker-registry`, not `type: quay`,
even though the `quay` adapter exists and Harbor's docs list Quay as supported
for proxy cache. Proxy cache projects are additionally gated on
`PERMITTED_REGISTRY_TYPES_FOR_PROXY_CACHE`, which in 2.15 is:

```text
docker-hub, harbor, azure-acr, ali-acr, aws-ecr, google-gcr,
docker-registry, github-ghcr, jfrog-artifactory
```

A `quay` endpoint is accepted; the *project* then fails with
`bad request: unsupported registry type quay`. quay.io is a plain OCI registry
for public pulls, so the generic adapter is all it needs.

## Surviving a reboot

**Harbor does not come back on its own, and `restart: always` is why it looks
like it should.** Every container in the generated `docker-compose.yml` carries
that policy, so the obvious reading is that a reboot is handled. It is not, and
the failure is silent until something pulls an image.

Eight of the nine services log through Docker's **`syslog` driver at
`tcp://localhost:1514`**, and the thing listening on that port is the ninth
container, `harbor-log`. It is the only one on `json-file`:

| container | log driver |
| --- | --- |
| `harbor-log` | `json-file` |
| `registry`, `registryctl`, `postgresql`, `redis`, `core`, `portal`, `jobservice`, `proxy` | `syslog` → `tcp://localhost:1514` |

On boot Docker restores every restart-policy container **in parallel**.
`depends_on` orders `docker compose up`; it is not recorded in the container and
Docker's restart-on-boot never reads it. So the eight race `harbor-log` and the
ones that lose die before their first instruction:

```console
$ docker inspect harbor-core --format '{{.State.Error}}'
failed to create task for container: failed to initialize logging driver:
dial tcp 127.0.0.1:1514: connect: connection refused
```

**And nothing retries them.** Docker's restart manager restarts containers that
ran and *exited*; these failed at task creation, so from its point of view there
is no run to restart. They stay `Exited (128)` indefinitely — the observed state
was eight containers dead for four days behind a healthy `harbor-log`, and the
symptom is a **502 from OpenResty**, because `proxy` is one of the eight and the
1Panel vhost has nothing to reach.

### What fixes it

`harbor.service`, templated by `tasks/service.yaml`:

```ini
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=/home/harbor
ExecStart=/usr/bin/docker compose up -d
```

`compose up` **is** ordered, so one run of it after the engine is up puts
`harbor-log` in place before anything opens a syslog socket at it. Two details
in the unit are load-bearing:

- **`RequiresMountsFor=/data`.** The data disk is mounted `nofail`, and `nofail`
  means systemd does not order the mount before `local-fs.target` — it is
  *wanted*, not required, and boot continues without waiting. Without this line
  the stack can come up against an empty `/data` on the root disk, which is a
  worse outcome than being down.
- **`ExecStop` is `compose stop`, not `compose down`.** `down` removes the
  containers; there is nothing to gain, since all the state is in `/data`.

The generated `docker-compose.yml` is **not** edited to drop the restart
policies, even though they now do nothing useful at boot: `install.sh`
regenerates that file from `harbor.yml` via `prepare`, so the edit would not
survive the next version bump. They still cover a crash mid-life, which the unit
does not. The cost is cosmetic — at boot Docker tries and fails once, and then
`harbor.service` starts everything properly.

### The playbook heals a host that is already in this state

A steady-state run used to be unable to. `tasks/preflight.yaml` finds the
version marker matching, `harbor_needs_install` is false, the role's tasks are
gated off and `install.sh` never runs — correctly, since that gate is what stops
the stack bouncing on every run. The first task to touch a dead Harbor was then
the health wait at the top of `tasks/proxy-cache.yaml`, which spun for five
minutes and failed the play without saying why.

`tasks/service.yaml` now runs before it and reconciles on **Compose's own view**
rather than on the API or on `systemctl is-active`:

```bash
docker compose config --services                  # what should run
docker compose ps --services --status running     # what does
```

Neither of the other two probes works here. The health endpoint takes 60–90s to
answer after an install, so a fresh install would read as down and get bounced.
`is-active` reports the *unit*, which is a oneshot with `RemainAfterExit` — it
stays active for as long as the boot-time `compose up` exited 0, which is
exactly true and exactly useless in the case where the containers died
afterwards.

Where the two lists differ, the unit is `restarted` (not `started` — `started`
against an active oneshot is a no-op).

## Verifying

```bash
# On the host
systemctl is-enabled harbor.service                          # "enabled"
docker compose -f /home/harbor/docker-compose.yml ps         # nine, all Up
docker ps --format '{{.Names}}\t{{.Status}}'
curl -fsS http://127.0.0.1/api/v2.0/health | jq .status     # "healthy"

# From anywhere on the LAN
docker pull <registry-host>/dockerhub/library/alpine:3
```

A cache hit is visible as the pull completing without upstream traffic; the
authoritative view is **Projects → dockerhub → Repositories** in the UI, which
only lists what has actually been cached.

## Troubleshooting

- **502 from the registry host after a reboot, and `docker ps -a` shows eight
  containers `Exited (128)` behind a healthy `harbor-log`** — the syslog race
  above. Immediate fix is `cd /home/harbor && docker compose up -d`; the durable
  one is `--tags service`, which installs the unit that prevents it and brings
  the stack up in the same run.
- **`unauthorized` or `404` on a pull that should work** — check the path has
  the project name as its first segment and `library/` for Docker Hub official
  images.
- **A project exists but does not proxy** — its `registry_id` is 0, which
  happens when a project of that name was created by hand first. It cannot be
  converted; delete it and re-run. `tasks/proxy-cache.yaml` asserts this rather
  than letting it fail at pull time.
- **`413 Request Entity Too Large` on a push or a large layer** — OpenResty on
  1Panel, not Harbor. `client_max_body_size` must be `0` on that site; see
  `live/ansible/playbooks/1panel/manage-websites.yaml`.
- **API tasks fail with 401 after a while** — the admin password was rotated in
  the UI and not mirrored back into `vars/vault.yaml`.
- **Docker Hub `toomanyrequests`** — the anonymous quota for the whole homelab
  is used up. Fill in `vault_harbor_dockerhub_*`.
- **A token was added but nothing changed** — the endpoint is reconciled only
  when the *username* changes or a secret appears/disappears. Same username,
  new token, needs `-e harbor_registry_credentials_force_update=true`.
- **`Harbor refused the credentials for: dockerhub (HTTP 500)`** — the
  `docker-hub` adapter validates eagerly: writing a credential makes Harbor log
  in to `hub.docker.com/v2/users/login/` there and then, and a rejected login
  comes back through the API as a bare `internal server error`. The real
  message is in the core log, which is why the failure points at it:

  ```bash
  docker logs --since 10m harbor-core 2>&1 | grep -i error
  # ... login to dockerhub error: {"detail":"Incorrect authentication credentials"}
  ```

  A rejected update stores nothing — the endpoint keeps whatever it had. To
  check a credential without involving Harbor at all, ask Docker directly; the
  second of these is exactly what a `docker pull` does:

  ```bash
  curl -s -o /dev/null -w '%{http_code}\n' -u "$USER:$TOKEN" \
    'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/alpine:pull'
  ```

  `200` means the pair is good, `401` means Docker rejected it. Run it without
  `-u` first as a control — anonymous returns `200`, so a `401` there is a
  network problem, not a credential one. The equivalents are
  `https://ghcr.io/token?service=ghcr.io&scope=repository:OWNER/IMAGE:pull` and
  `https://quay.io/v2/auth?service=quay.io&scope=repository:NS/IMAGE:pull`.
- **`Harbor could not authenticate to '<name>'`** — the ping rejected the
  credentials in the vault. Usually an account password where a token belongs,
  a fine-grained GitHub PAT (no package scopes), or a Quay robot name without
  its `namespace+` prefix.
- **Harbor is down and CI stops refilling pools** — expected. The Fireactions
  runner image is pulled through this cache, so Harbor is a hard dependency for
  CI capacity. The escape hatch is to point `fireactions_runner_image` back at
  `ghcr.io/...` and re-run that playbook with `--tags fireactions`.
