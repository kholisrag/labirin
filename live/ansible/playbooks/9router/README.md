# 9router

[9router](https://github.com/decolua/9router) is an **AI gateway**: one
OpenAI/Anthropic-compatible endpoint in front of many model providers, with
fallback between them. Provider accounts are added in its dashboard; clients get
a 9router API key and never see the provider's own.

It is a Compose stack on the 1Panel guest, created through 1Panel's API like
[athens](../athens/README.md) and [semaphore](../semaphore/README.md).

```text
client --https--> OpenResty on the 1Panel VM (TLS, wildcard certificate)
                    --http--> 127.0.0.1:3700 --> 9router container :20128
```

`<aigateway-host>` is an Unbound alias onto `<panel-host>`. The real names are
vaulted; see [Split DNS](../../README.md#1-split-dns-for-the-internal-zone).

## Install or upgrade

Set the version in `vars/main.yaml`, then run in this order from the repo root.
The WAF step needs the site directory that the website step creates.

```bash
INV=live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/1panel
PB=live/ansible/playbooks

ansible-playbook $PB/opnsense/manage-local-dns.yaml -e opnsense_host=opnsense.<internal-domain>
ansible-playbook $PB/9router/install-9router.yaml
ansible-playbook -i $INV $PB/1panel/manage-websites.yaml
ansible-playbook -i $INV $PB/1panel/manage-waf-overrides.yaml
```

A version bump alone needs only `install-9router.yaml`.

## Secrets

`vars/vault.yaml` holds the hostname and four secrets, each at least 24
characters of `[A-Za-z0-9_-]`. Generate one with `openssl rand -hex 32`.

| Key | If it changes |
| --- | --- |
| `vault_9router_initial_password` | Nothing, once a password is set in the UI |
| `vault_9router_jwt_secret` | Everyone is signed out of the dashboard |
| `vault_9router_api_key_secret` | Do not change: an input to issued API keys |
| `vault_9router_machine_id_salt` | Do not change: an input to issued API keys |

## First use

1. Sign in at `https://<aigateway-host>/dashboard` with the initial password.
2. Add providers, then create an API key.
3. Point clients at `https://<aigateway-host>/v1` with that key.

Leave **Require API key** and **Require login** on. They are settings in
9router's database, not environment variables, so this playbook cannot enforce
them. `REQUIRE_API_KEY`, which upstream documents, is not read by 0.6.13.

## After every version bump

9router has had several advisories where a caller could use the stored provider
credentials without a key. Every one of these must answer 401, except the last,
which the proxy block refuses with 404:

```bash
for route in v1/models v1/chat/completions responses codex/x systemone V1/chat/completions; do
  curl -s -o /dev/null -w "%{http_code} $route\n" -X POST -d '{}' \
    -H 'Content-Type: application/json' -H 'X-9r-Real-Ip: 127.0.0.1' \
    "https://<aigateway-host>/$route"
done
```

## Data

Everything is in `/opt/1panel/docker/compose/9router/data`: SQLite, its backups,
and the provider credentials. Losing it means adding every provider again.
