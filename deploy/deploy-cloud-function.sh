#!/usr/bin/env bash
# Deploy a 2nd-gen Cloud Function (Cloud Run functions) from source.
#
# Inputs (environment):
#   CDP_TARGET_ENV   target.env written by resolve_target.py (default ./target.env)
#   SOURCE_DIR       function source directory (default .)
#   CDP_DRY_RUN      true = print the gcloud commands only
# Outputs ($GITHUB_OUTPUT): previous_revision, revision, service_url, image (source dir)
set -Eeuo pipefail
# shellcheck source=deploy/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

load_target
require CDP_RUNTIME CDP_ENTRY_POINT

SOURCE_DIR="${SOURCE_DIR:-.}"
[[ -d "$SOURCE_DIR" ]] || die "source directory not found: $SOURCE_DIR"

log "target ${CDP_APP_NAME}/${CDP_ENVIRONMENT}: Cloud Function ${CDP_SERVICE_NAME} (${CDP_RUNTIME}) in ${CDP_GCP_PROJECT_ID}/${CDP_REGION}"

previous=""
if [[ "${CDP_DRY_RUN:-false}" != "true" ]]; then
  previous="$(gcloud functions describe "$CDP_SERVICE_NAME" --gen2 --project "$CDP_GCP_PROJECT_ID" \
    --region "$CDP_REGION" --format='value(serviceConfig.revision)' 2>/dev/null || true)"
fi
log "currently serving revision: ${previous:-<none - first deployment>}"
set_output previous_revision "$previous"

labels="cdp-managed=true,cdp-app=$(label_value "$CDP_APP_NAME"),cdp-env=$(label_value "$CDP_ENVIRONMENT")"
labels+=",commit-sha=$(label_value "${GITHUB_SHA:-none}"),cdp-run-id=$(label_value "${GITHUB_RUN_ID:-manual}")"
labels+=",cdp-actor=$(label_value "${GITHUB_ACTOR:-unknown}")"

nr_env=""
[[ -n "${CDP_NEWRELIC_APP_NAME:-}" ]] && nr_env="NEW_RELIC_APP_NAME=${CDP_NEWRELIC_APP_NAME}"
env_arg="$(gcloud_kv "${CDP_ENV_VARS:-}" "$nr_env")"
secret_arg="$(gcloud_kv "${CDP_SECRET_ENV:-}")"

args=(functions deploy "$CDP_SERVICE_NAME" --gen2
  --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION"
  --runtime "$CDP_RUNTIME" --entry-point "$CDP_ENTRY_POINT" --source "$SOURCE_DIR"
  --memory "${CDP_MEMORY:-256Mi}" --cpu "${CDP_CPU:-1}"
  --min-instances "${CDP_MIN_INSTANCES:-0}" --max-instances "${CDP_MAX_INSTANCES:-10}"
  --update-labels "$labels" --quiet)
[[ -n "${CDP_RUNTIME_SERVICE_ACCOUNT:-}" ]] && args+=(--service-account "$CDP_RUNTIME_SERVICE_ACCOUNT")
[[ -n "$env_arg" ]] && args+=(--set-env-vars "$env_arg")
[[ -n "$secret_arg" ]] && args+=(--set-secrets "$secret_arg")

case "${CDP_TRIGGER_TYPE:-http}" in
  http)
    args+=(--trigger-http)
    # private unless the sheet says otherwise (see deploy-cloud-run.sh)
    if [[ "${CDP_ALLOW_UNAUTHENTICATED:-false}" == "true" ]]; then
      args+=(--allow-unauthenticated)
    fi ;;
  topic)  require CDP_TRIGGER_VALUE; args+=(--trigger-topic "$CDP_TRIGGER_VALUE") ;;
  bucket) require CDP_TRIGGER_VALUE; args+=(--trigger-bucket "$CDP_TRIGGER_VALUE") ;;
  *) die "unsupported trigger_type ${CDP_TRIGGER_TYPE}" ;;
esac

run gcloud "${args[@]}"
# Gen2 functions run on a Cloud Run service of the same name. If a previous rollback pinned
# traffic to an old revision, send traffic back to the latest one.
run gcloud run services update-traffic "$CDP_SERVICE_NAME" --project "$CDP_GCP_PROJECT_ID" \
  --region "$CDP_REGION" --to-latest --quiet

set_output image "source:${GITHUB_SHA:-local}"
if [[ "${CDP_DRY_RUN:-false}" == "true" ]]; then
  set_output revision "${CDP_SERVICE_NAME}-dryrun"
  set_output service_url "https://${CDP_REGION}-${CDP_GCP_PROJECT_ID}.cloudfunctions.net/${CDP_SERVICE_NAME}"
  exit 0
fi
desc="$(gcloud functions describe "$CDP_SERVICE_NAME" --gen2 --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
  --format='value(state,serviceConfig.revision,serviceConfig.uri)')"
state="$(cut -f1 <<< "$desc")"
revision="$(cut -f2 <<< "$desc")"
url="$(cut -f3 <<< "$desc")"
[[ "$state" == "ACTIVE" ]] || die "function state is $state after deployment"
set_output revision "$revision"
set_output service_url "$url"
log "deployed revision $revision at $url"
