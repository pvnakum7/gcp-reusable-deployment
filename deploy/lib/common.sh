#!/usr/bin/env bash
# Shared helpers for the deploy scripts. Source it: . "$(dirname "$0")/lib/common.sh"
set -Eeuo pipefail

log()  { printf '[cdp] %s\n' "$*" >&2; }
warn() { printf '::warning::%s\n' "$*" >&2; }
die()  { printf '::error::%s\n' "$*" >&2; exit 1; }

# Print and run a command; in DRY_RUN mode only print it.
run() {
  printf '[cdp] $ %s\n' "$*" >&2
  if [[ "${CDP_DRY_RUN:-false}" == "true" ]]; then
    return 0
  fi
  "$@"
}

# Write key=value to $GITHUB_OUTPUT (and echo locally).
set_output() {
  local key="$1" value="${2:-}"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
  printf '[cdp] output %s=%s\n' "$key" "$value" >&2
}

require() {
  local v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || die "required variable $v is empty"
  done
}

# Load the target produced by resolve_target.py --env-file
load_target() {
  local file="${1:-${CDP_TARGET_ENV:-target.env}}"
  [[ -f "$file" ]] || die "target env file $file not found (run deploy/resolve_target.py --env-file)"
  # shellcheck disable=SC1090
  . "$file"
  require CDP_APP_NAME CDP_ENVIRONMENT CDP_DEPLOYMENT_TYPE CDP_GCP_PROJECT_ID CDP_REGION CDP_SERVICE_NAME
}

# GCP label values: lowercase letters, digits, '-', '_' ; max 63 chars.
label_value() {
  local v
  v="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9_-' '-')"
  printf '%s' "${v:0:63}"
}

# Convert "K=V;K2=V2" into gcloud's alternate-delimiter syntax "^@^K=V@K2=V2"
# so values may safely contain commas.
gcloud_kv() {
  local raw="${1:-}" extra="${2:-}" out="" part
  local -a parts=()
  IFS=';' read -r -a parts <<< "$raw"
  for part in "${parts[@]}" ${extra:+"$extra"}; do
    part="$(printf '%s' "$part" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$part" ]] && continue
    [[ "$part" == *"@"* ]] && die "values in env_vars/secret_env must not contain '@': $part"
    out+="${out:+@}${part}"
  done
  [[ -n "$out" ]] && printf '^@^%s' "$out"
  return 0
}

# Name of the revision currently receiving the most traffic, or empty.
serving_revision() {
  local service="$1"
  gcloud run services describe "$service" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
    --format=json 2>/dev/null | python3 -c '
import json, sys
try:
    s = json.load(sys.stdin)
except ValueError:
    sys.exit(0)
st = s.get("status", {})
best = None
for t in st.get("traffic", []):
    rev = t.get("revisionName") or (st.get("latestReadyRevisionName") if t.get("latestRevision") else None)
    if rev and (best is None or t.get("percent", 0) > best[1]):
        best = (rev, t.get("percent", 0))
print(best[0] if best else st.get("latestReadyRevisionName", ""))
' || true
}
