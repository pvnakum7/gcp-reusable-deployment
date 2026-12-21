#!/usr/bin/env bash
# Roll a Cloud Run service or 2nd-gen Cloud Function back to an earlier revision by moving
# 100% of traffic to it (no rebuild, takes seconds).
#
# Inputs (environment):
#   CDP_TARGET_ENV      target.env from resolve_target.py
#   ROLLBACK_REVISION   revision to restore. Empty = newest READY revision that is not
#                       currently serving (i.e. "the one before").
#   CDP_DRY_RUN         true = print commands only
# Outputs ($GITHUB_OUTPUT): from_revision, revision, service_url
set -Eeuo pipefail
# shellcheck source=deploy/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

load_target
service="$CDP_SERVICE_NAME"   # gen2 functions share the name of their Cloud Run service
target="${ROLLBACK_REVISION:-}"

if [[ "${CDP_DRY_RUN:-false}" == "true" ]]; then
  current="${service}-dryrun"
  target="${target:-${service}-previous}"
else
  current="$(serving_revision "$service")"
  if [[ -z "$target" ]]; then
    target="$(gcloud run revisions list --service "$service" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
      --sort-by='~metadata.creationTimestamp' --limit 20 --format=json | CURRENT="$current" python3 -c '
import json, os, sys
cur = os.environ.get("CURRENT", "")
for r in json.load(sys.stdin):
    name = r["metadata"]["name"]
    ready = any(c.get("type") == "Ready" and c.get("status") == "True" for c in r.get("status", {}).get("conditions", []))
    if ready and name != cur:
        print(name)
        break
')"
  fi
  [[ -n "$target" ]] || die "no earlier READY revision found to roll back to"
  gcloud run revisions describe "$target" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
    --format='value(metadata.name)' >/dev/null || die "revision $target does not exist"
fi

if [[ "$target" == "$current" ]]; then
  log "revision $target already serves 100% of traffic - nothing to do"
else
  log "rolling ${service} back: ${current:-?} -> ${target}"
  run gcloud run services update-traffic "$service" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
    --to-revisions "${target}=100" --quiet
fi
set_output from_revision "$current"
set_output revision "$target"
if [[ "${CDP_DRY_RUN:-false}" != "true" ]]; then
  set_output service_url "$(gcloud run services describe "$service" --project "$CDP_GCP_PROJECT_ID" \
    --region "$CDP_REGION" --format='value(status.url)')"
fi
log "rollback complete; traffic is on ${target}"
