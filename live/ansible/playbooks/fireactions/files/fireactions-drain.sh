#!/usr/bin/env bash
# Managed by Ansible - live/ansible/playbooks/fireactions/
#
# Drains this host's Fireactions pools before a restart, which stops every
# microVM on it: pause the pools so no new microVM boots, delete each idle
# runner from GitHub so it takes no job, and wait for the busy ones to finish.
#
# GitHub refuses to delete a runner that is running a job (HTTP 422), so the
# delete itself is the "is it idle?" check. Reading the runner state first and
# deleting second would race a job being assigned in between. A deleted idle
# runner exits and its microVM reboots away; the paused pool does not replace
# it. A busy runner becomes deletable, or is gone, once its job ends.
#
# Usage: fireactions-drain ORG TIMEOUT_SECONDS
#
# It never fails the play. On a timeout or an error it says so and exits 0, and
# the restart that follows kills whatever is left, as every restart did before
# this script existed. The restart also un-pauses the pools: Fireactions keeps
# the paused flag in memory only.
#
# FIREACTIONS_DRAIN_DRY_RUN=1 pauses nothing and deletes nothing: it prints
# each microVM with its GitHub runner and busy flag once, and exits.
# No `set -E`: the ERR trap must stay out of $(...), or a failed app_token
# would exit its subshell 0 and hand the log line back as the token.
set -euo pipefail
# Without it bash turns -e off inside $(...), and a failed API call there would
# carry on with an empty value instead of failing the assignment.
shopt -s inherit_errexit

org="$1"
timeout="$2"
fa="${FIREACTIONS_BIN:-/usr/local/bin/fireactions}"
endpoint="${FIREACTIONS_ENDPOINT:-127.0.0.1:8080}"
config="${FIREACTIONS_CONFIG:-/etc/fireactions/config.yaml}"
api="${GITHUB_API_URL:-https://api.github.com}"
interval="${FIREACTIONS_DRAIN_INTERVAL:-15}"
# How long a booting microVM with no GitHub runner yet is waited for. Past it,
# one is taken to be broken, so it cannot hold the drain open.
boot_grace="${FIREACTIONS_DRAIN_BOOT_GRACE:-180}"
dry_run="${FIREACTIONS_DRAIN_DRY_RUN:-0}"

log() { echo "fireactions-drain: $*"; }

trap 'log "error on line $LINENO; restarting without a full drain"; exit 0' ERR

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# $1 Authorization header value, $2 method, $3 path. Prints the body.
gh() {
  curl -fsS --max-time 30 -X "$2" \
    -H "Authorization: $1" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$api$3"
}

# An installation token for the GitHub App Fireactions itself uses, minted from
# the App ID and key in the Fireactions config.
app_token() {
  local app_id now jwt sig installation key
  app_id="$(awk '/^  app_id:/ { print $2 }' "$config")"
  now="$(date +%s)"
  jwt="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url).$(
    printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "$app_id" | b64url)"
  # The key copy is removed here, success or not: this runs inside $(...), so
  # an EXIT trap in the main shell would never see it.
  key="$(mktemp)"
  if awk '/^  app_private_key: \|/ { k = 1; next }
          k && /^    / { sub(/^    /, ""); print; next }
          k { exit }' "$config" >"$key" &&
    sig="$(printf '%s' "$jwt" | openssl dgst -sha256 -sign "$key" -binary | b64url)"; then
    rm -f "$key"
  else
    rm -f "$key"
    return 1
  fi
  jwt="$jwt.$sig"
  # Explicit returns: the drain loop calls this in an `if`, where -e is off.
  installation="$(gh "Bearer $jwt" GET "/orgs/$org/installation" | jq -er .id)" || return 1
  gh "Bearer $jwt" POST "/app/installations/$installation/access_tokens" | jq -er .token
}

# Every runner in the org, one "name id busy" line each.
list_runners() {
  local page=1 body
  # Explicit returns: the drain loop calls this in an `if`, where -e is off.
  while :; do
    body="$(gh "Bearer $token" GET "/orgs/$org/actions/runners?per_page=100&page=$page")" || return 1
    jq -e '.runners | type == "array"' >/dev/null <<<"$body" || return 1
    jq -r '.runners[] | "\(.name) \(.id) \(.busy)"' <<<"$body"
    if (($(jq '.runners | length' <<<"$body") < 100)); then return 0; fi
    page=$((page + 1))
  done
}

# Prints the HTTP status of deleting runner $1.
delete_runner() {
  curl -sS --max-time 30 -o /dev/null -w '%{http_code}' -X DELETE \
    -H "Authorization: Bearer $token" -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$api/orgs/$org/actions/runners/$1"
}

if ! pools="$("$fa" pools list --endpoint "$endpoint" 2>/dev/null)"; then
  log "no Fireactions server on $endpoint; nothing to drain"
  exit 0
fi

start="$(date +%s)"
token="$(app_token)"
token_at="$start"

if [[ "$dry_run" == 1 ]]; then
  runners="$(list_runners)"
  "$fa" ps --endpoint "$endpoint" | awk 'NR > 1 { print $2, $4 }' |
    while read -r name state; do
      log "dry run: $name state=$state github=$(awk -v n="$name" '$1 == n { print "id=" $2, "busy=" $3 }' <<<"$runners")"
    done
  exit 0
fi

while read -r pool; do
  "$fa" pools pause "$pool" --endpoint "$endpoint" >/dev/null
done < <(awk 'NR > 1 { print $1 }' <<<"$pools")
log "paused $(awk 'NR > 1 { print $1 }' <<<"$pools" | paste -sd ' ' -); waiting up to ${timeout}s"

declare -A gone
while :; do
  now="$(date +%s)"
  machines="$("$fa" ps --endpoint "$endpoint" | awk 'NR > 1 { print $2, $4 }')"
  if [[ -z "$machines" ]]; then
    log "no microVMs left after $((now - start))s"
    exit 0
  fi
  # Installation tokens live an hour; renew well before that. A GitHub API
  # error skips this round rather than ending the drain early, which would
  # kill the busy jobs it is waiting for; the timeout still bounds it.
  busy=0
  booting=0
  api_ok=1
  if ((now - token_at > 3000)); then
    if new_token="$(app_token)"; then
      token="$new_token"
      token_at="$now"
    else
      api_ok=0
    fi
  fi
  if ((api_ok)) && ! runners="$(list_runners)"; then api_ok=0; fi
  if ((!api_ok)); then
    log "GitHub API error; retrying"
    machines=""
    busy=1
  fi

  while read -r name state; do
    if [[ -z "$name" ]]; then continue; fi
    if [[ -n "${gone[$name]:-}" ]]; then continue; fi
    id="$(awk -v n="$name" '$1 == n { print $2 }' <<<"$runners")"
    if [[ -z "$id" ]]; then
      # Fireactions registers each runner (JIT) before its microVM boots, so a
      # missing one has almost always finished its job and is on its way out.
      # The grace covers one still booting that is not listed yet.
      if [[ "$state" == Unknown || "$state" == Starting ]] && ((now - start < boot_grace)); then
        booting=$((booting + 1))
      else
        gone[$name]=1
      fi
      continue
    fi
    code="$(delete_runner "$id")" || code=000
    case "$code" in
      204 | 404)
        gone[$name]=1
        log "removed idle runner $name"
        ;;
      422) busy=$((busy + 1)) ;;
      *)
        log "deleting $name returned HTTP $code; treating it as busy"
        busy=$((busy + 1))
        ;;
    esac
  done <<<"$machines"

  if ((busy == 0 && booting == 0)); then
    log "drained after $((now - start))s"
    exit 0
  fi
  if ((now - start >= timeout)); then
    log "timed out after ${timeout}s with $busy busy runner(s); restarting anyway"
    exit 0
  fi
  log "waiting on $busy busy and $booting booting microVM(s)"
  sleep "$interval"
done
