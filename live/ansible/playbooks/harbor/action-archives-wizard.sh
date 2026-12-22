#!/usr/bin/env bash
# Put the action archive filler's secrets into harbor/vars/vault.yaml.
#
# A human runs this, never an agent: it reads the sops age identity from
# Bitwarden and asks for a GitHub token. It writes three vault variables and
# prints no secret:
#
#   vault_action_archives_s3_access_key  gha-action-archives-filler
#   vault_action_archives_s3_secret_key  48 random hex characters
#   vault_action_archives_github_token   a fine-grained PAT, read-only
#
# A variable already in the vault is kept, so a second run changes nothing
# (pass --replace-token to rotate the PAT). The bucket, the policy and the
# RustFS user are not made here: manage-iam.yaml makes them from this vault.
#
# Usage, from the repository root:
#   live/ansible/playbooks/harbor/action-archives-wizard.sh --bw-item NAME [--dry-run] [--replace-token]

set -euo pipefail

readonly VAULT=live/ansible/playbooks/harbor/vars/vault.yaml
readonly ACCESS_KEY=gha-action-archives-filler

DRY_RUN=0
REPLACE_TOKEN=0
BW_ITEM=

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
      --replace-token) REPLACE_TOKEN=1 ;;
      --bw-item) [[ $# -ge 2 ]] || die "--bw-item needs a value"; BW_ITEM="$2"; shift ;;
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

has_var() { grep -q "^$1:" "$2"; }

main() {
  parse_args "$@"
  preflight

  log "1. read the sops age identity from Bitwarden item '$BW_ITEM' into a temporary file"
  log "2. decrypt .vault_pass.enc with it, into the same temporary directory"
  log "3. decrypt $VAULT"
  log "4. add $ACCESS_KEY and a random S3 secret, unless already present"
  log "5. ask for the read-only GitHub token, unless present (or --replace-token)"
  log "6. re-encrypt $VAULT; the temporary directory is removed on exit"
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

  if ((REPLACE_TOKEN)) || ! has_var vault_action_archives_github_token "$tmp/vault.yaml"; then
    local token
    printf 'Fine-grained PAT (Contents + Pull requests: read, garwa-app and fireactions-images): ' >&2
    IFS= read -rs token
    printf '\n' >&2
    [[ "$token" =~ ^github_pat_[A-Za-z0-9_]+$ ]] || die "that is not a fine-grained PAT (github_pat_...)"
    grep -v '^vault_action_archives_github_token:' "$tmp/vault.yaml" >"$tmp/vault.next" || true
    printf 'vault_action_archives_github_token: "%s"\n' "$token" >>"$tmp/vault.next"
    mv "$tmp/vault.next" "$tmp/vault.yaml"
    changed=1
  fi

  if ((changed == 0)); then
    log "all three variables are already in $VAULT; nothing changed"
    return
  fi
  vault encrypt --vault-password-file "$tmp/vault_pass" "$tmp/vault.yaml" >/dev/null 2>&1 \
    || die "could not re-encrypt; $VAULT is unchanged"
  cat "$tmp/vault.yaml" >"$VAULT"
  log "done: $VAULT is re-encrypted. Tell the agent, and it commits the file."
}

main "$@"
