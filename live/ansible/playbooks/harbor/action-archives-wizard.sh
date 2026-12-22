#!/usr/bin/env bash
# Put the action archive filler's secrets into harbor/vars/vault.yaml.
#
# A human runs this, never an agent: it reads the sops age identity from
# Bitwarden. It writes two vault variables and prints no secret:
#
#   vault_action_archives_s3_access_key  gha-action-archives-filler
#   vault_action_archives_s3_secret_key  48 random hex characters
#
# A variable already in the vault is kept, so a second run changes nothing.
# The bucket, the policy and the RustFS user are not made here:
# manage-iam.yaml makes them from this vault. The filler reads GitHub with
# read-only deploy keys generated on the Harbor VM, so no token is stored.
#
# --apply-iam HOST then runs rustfs/manage-iam.yaml against the RustFS guest at
# HOST (as `ansible`, over the SSH keys this machine already has), after you
# answer y. It creates the gha-action-archives bucket and its anonymous policy,
# and the filler's policy and user; everything else it declares is already
# live and stays as is. (No --check run: the play's read tasks are commands,
# which check mode skips, so it cannot preview.)
#
# Usage, from the repository root:
#   live/ansible/playbooks/harbor/action-archives-wizard.sh --bw-item NAME [--apply-iam HOST] [--dry-run]

set -euo pipefail

readonly VAULT=live/ansible/playbooks/harbor/vars/vault.yaml
readonly ACCESS_KEY=gha-action-archives-filler

DRY_RUN=0
BW_ITEM=
IAM_HOST=

log() { printf '==> %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  sed -n '2,/^$/s/^# \{0,1\}//p' "$0" >&2
  exit "${1:-0}"
}

parse_args() {
  while (($#)); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --bw-item) [[ $# -ge 2 ]] || die "--bw-item needs a value"; BW_ITEM="$2"; shift ;;
      --apply-iam) [[ $# -ge 2 ]] || die "--apply-iam needs the RustFS guest's address"; IAM_HOST="$2"; shift ;;
      -h | --help) usage 0 ;;
      *) die "unknown argument: $1" ;;
    esac
    shift
  done
  [[ -n "$BW_ITEM" ]] || die "--bw-item is required: the Bitwarden item holding the sops age identity"
}

preflight() {
  [[ -f .sops.yaml && -f .vault_pass.enc && -f "$VAULT" ]] \
    || die "run from the labirin repository root (needs .sops.yaml, .vault_pass.enc, $VAULT)"
  local tool
  for tool in bw sops uvx openssl; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
  done
  if ((DRY_RUN)); then
    return
  fi
  grep -q '"status":"unlocked"' <<<"$(bw status 2>/dev/null)" \
    || die "Bitwarden is locked: run 'export BW_SESSION=\$(bw unlock --raw)' first"
}

vault() { uvx --quiet --from ansible-core ansible-vault "$@"; }

manage_iam() {
  uvx --quiet --python 3.13 --from ansible-core==2.21.2 ansible-playbook \
    -i live/ansible/inventories/petruk-pve/petruk-pve0/pve-vms/rustfs/inventory.yaml \
    -e "ansible_host=$IAM_HOST" -e ansible_user=ansible \
    --vault-password-file "$1" live/ansible/playbooks/rustfs/manage-iam.yaml "${@:2}"
}

has_var() { grep -q "^$1:" "$2"; }

main() {
  parse_args "$@"
  preflight

  log "1. read the sops age identity from Bitwarden item '$BW_ITEM' into a temporary file"
  log "2. decrypt .vault_pass.enc with it, into the same temporary directory"
  log "3. decrypt $VAULT"
  log "4. add $ACCESS_KEY and a random S3 secret, unless already present"
  log "5. re-encrypt $VAULT; the temporary directory is removed on exit"
  if [[ -n "$IAM_HOST" ]]; then
    log "6. run rustfs/manage-iam.yaml against $IAM_HOST after you answer y"
  fi
  if ((DRY_RUN)); then
    log "dry run: nothing read, nothing written"
    return
  fi

  local tmp
  tmp="$(mktemp -d)"
  chmod 0700 "$tmp"
  # shellcheck disable=SC2064 # expand $tmp now, it is local
  trap "rm -rf '$tmp'" EXIT

  { bw get notes "$BW_ITEM" 2>/dev/null; bw get password "$BW_ITEM" 2>/dev/null; } \
    | grep -E '^AGE-SECRET-KEY-' >"$tmp/age.key" || true
  [[ -s "$tmp/age.key" ]] || die "no AGE-SECRET-KEY line in the notes or password of '$BW_ITEM'"
  chmod 0600 "$tmp/age.key"

  SOPS_AGE_KEY_FILE="$tmp/age.key" sops -d .vault_pass.enc >"$tmp/vault_pass" \
    || die "sops could not decrypt .vault_pass.enc with that identity"
  vault view --vault-password-file "$tmp/vault_pass" "$VAULT" >"$tmp/vault.yaml" \
    || die "could not decrypt $VAULT"

  local changed=0
  if ! has_var vault_action_archives_s3_access_key "$tmp/vault.yaml"; then
    printf 'vault_action_archives_s3_access_key: "%s"\n' "$ACCESS_KEY" >>"$tmp/vault.yaml"
    changed=1
  fi
  if ! has_var vault_action_archives_s3_secret_key "$tmp/vault.yaml"; then
    printf 'vault_action_archives_s3_secret_key: "%s"\n' "$(openssl rand -hex 24)" >>"$tmp/vault.yaml"
    changed=1
    log "generated the filler's S3 secret"
  fi

  if ((changed == 0)); then
    log "both variables are already in $VAULT; nothing changed"
  else
    vault encrypt --vault-password-file "$tmp/vault_pass" "$tmp/vault.yaml" >/dev/null 2>&1 \
      || die "could not re-encrypt; $VAULT is unchanged"
    cat "$tmp/vault.yaml" >"$VAULT"
    log "$VAULT is re-encrypted. Tell the agent, and it commits the file."
  fi

  [[ -n "$IAM_HOST" ]] || { log "done"; return; }
  ((changed == 0)) || die "commit and merge the vault change before --apply-iam"
  log "manage-iam.yaml will create, on $IAM_HOST: bucket gha-action-archives with"
  log "anonymous GetObject only; policy gha-action-archives-rw; user $ACCESS_KEY"
  local answer
  read -rp "Apply to RustFS? [y/N] " answer
  [[ "$answer" == y ]] || { log "not applied"; return; }
  manage_iam "$tmp/vault_pass" || die "manage-iam.yaml failed"
  log "done: manage-iam.yaml applied. Tell the agent."
}

main "$@"
