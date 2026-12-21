#!/usr/bin/env bash
# Deploy a serverless app to Cloud Run FROM SOURCE (no Dockerfile needed): Cloud Build detects the
# language with Google Cloud buildpacks (Node.js, Python, Go, Java, .NET, Ruby, PHP), builds the image,
# stores it in Artifact Registry (repository "cloud-run-source-deploy") and deploys it.
# If the source contains a Dockerfile, Cloud Build uses it instead of buildpacks.
#
# Inputs (environment):
#   CDP_TARGET_ENV   target.env written by resolve_target.py (default ./target.env)
#   SOURCE_DIR       application source directory (default .)
#   CDP_DRY_RUN      true = print the gcloud commands only
# Outputs ($GITHUB_OUTPUT): previous_revision, revision, service_url, image
set -Eeuo pipefail
# shellcheck source=deploy/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

load_target
SOURCE_DIR="${SOURCE_DIR:-.}"
[[ -d "$SOURCE_DIR" ]] || die "source directory not found: $SOURCE_DIR"

log "target ${CDP_APP_NAME}/${CDP_ENVIRONMENT}: Cloud Run (source/buildpacks) ${CDP_SERVICE_NAME} in ${CDP_GCP_PROJECT_ID}/${CDP_REGION}"

previous=""
if [[ "${CDP_DRY_RUN:-false}" != "true" ]]; then
  previous="$(serving_revision "$CDP_SERVICE_NAME")"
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

args=(run deploy "$CDP_SERVICE_NAME"
  --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" --platform managed
  --source "$SOURCE_DIR"
  --memory "${CDP_MEMORY:-512Mi}" --cpu "${CDP_CPU:-1}"
  --min-instances "${CDP_MIN_INSTANCES:-0}" --max-instances "${CDP_MAX_INSTANCES:-10}"
  --labels "$labels" --quiet)
[[ -n "${CDP_RUNTIME_SERVICE_ACCOUNT:-}" ]] && args+=(--service-account "$CDP_RUNTIME_SERVICE_ACCOUNT")
[[ -n "$env_arg" ]] && args+=(--set-env-vars "$env_arg")
[[ -n "$secret_arg" ]] && args+=(--set-secrets "$secret_arg")
# private by default; making a service public changes IAM (see docs/gcp-setup.md)
[[ "${CDP_ALLOW_UNAUTHENTICATED:-false}" == "true" ]] && args+=(--allow-unauthenticated)

run gcloud "${args[@]}"
run gcloud run services update-traffic "$CDP_SERVICE_NAME" --project "$CDP_GCP_PROJECT_ID" \
  --region "$CDP_REGION" --to-latest --quiet

if [[ "${CDP_DRY_RUN:-false}" == "true" ]]; then
  set_output revision "${CDP_SERVICE_NAME}-dryrun"
  set_output service_url "https://${CDP_SERVICE_NAME}-dryrun.a.run.app"
  set_output image "source:${GITHUB_SHA:-local}"
  exit 0
fi
desc="$(gcloud run services describe "$CDP_SERVICE_NAME" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
  --format='value(status.latestReadyRevisionName,status.url,spec.template.spec.containers[0].image)')"
revision="$(cut -f1 <<< "$desc")"
url="$(cut -f2 <<< "$desc")"
image="$(cut -f3 <<< "$desc")"
[[ -n "$revision" ]] || die "could not determine the new revision"
set_output revision "$revision"
set_output service_url "$url"
set_output image "${image:-source:${GITHUB_SHA:-local}}"
log "deployed revision $revision at $url"
