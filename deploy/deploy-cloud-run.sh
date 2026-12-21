#!/usr/bin/env bash
# Build, push and deploy a container to Cloud Run, then route 100% traffic to it.
#
# Inputs (environment):
#   CDP_TARGET_ENV   target.env written by resolve_target.py (default ./target.env)
#   SOURCE_DIR       build context (default .)
#   DOCKERFILE       path relative to SOURCE_DIR (default Dockerfile)
#   BUILD_ARGS       optional "K=V;K2=V2" docker build args
#   IMAGE_TAG        default: $GITHUB_SHA or a timestamp
#   CDP_DRY_RUN      true = print the gcloud/docker commands only
# Outputs ($GITHUB_OUTPUT): previous_revision, revision, service_url, image
set -Eeuo pipefail
# shellcheck source=deploy/lib/common.sh
. "$(dirname "$0")/lib/common.sh"

load_target
require CDP_ARTIFACT_REGISTRY

SOURCE_DIR="${SOURCE_DIR:-.}"
DOCKERFILE="${DOCKERFILE:-Dockerfile}"
IMAGE_TAG="${IMAGE_TAG:-${GITHUB_SHA:-manual-$(date +%Y%m%d%H%M%S)}}"
IMAGE="${CDP_ARTIFACT_REGISTRY}/${CDP_SERVICE_NAME}:${IMAGE_TAG}"
REGISTRY_HOST="${CDP_ARTIFACT_REGISTRY%%/*}"

[[ -f "${SOURCE_DIR}/${DOCKERFILE}" ]] || die "Dockerfile not found: ${SOURCE_DIR}/${DOCKERFILE}"

log "target ${CDP_APP_NAME}/${CDP_ENVIRONMENT}: Cloud Run ${CDP_SERVICE_NAME} in ${CDP_GCP_PROJECT_ID}/${CDP_REGION}"

previous=""
if [[ "${CDP_DRY_RUN:-false}" != "true" ]]; then
  previous="$(serving_revision "$CDP_SERVICE_NAME")"
fi
log "currently serving revision: ${previous:-<none - first deployment>}"
set_output previous_revision "$previous"

# ---------------------------------------------------------------- build & push
run gcloud auth configure-docker "$REGISTRY_HOST" --quiet
build_args=()
if [[ -n "${BUILD_ARGS:-}" ]]; then
  IFS=';' read -r -a _ba <<< "$BUILD_ARGS"
  for kv in "${_ba[@]}"; do [[ -n "$kv" ]] && build_args+=(--build-arg "$kv"); done
fi
run docker build "${build_args[@]}" \
  --label "org.opencontainers.image.revision=${GITHUB_SHA:-unknown}" \
  --label "org.opencontainers.image.source=${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-local}" \
  -f "${SOURCE_DIR}/${DOCKERFILE}" -t "$IMAGE" "$SOURCE_DIR"
run docker push "$IMAGE"
set_output image "$IMAGE"

# ---------------------------------------------------------------- deploy
labels="cdp-managed=true,cdp-app=$(label_value "$CDP_APP_NAME"),cdp-env=$(label_value "$CDP_ENVIRONMENT")"
labels+=",commit-sha=$(label_value "${GITHUB_SHA:-none}"),cdp-run-id=$(label_value "${GITHUB_RUN_ID:-manual}")"
labels+=",cdp-actor=$(label_value "${GITHUB_ACTOR:-unknown}")"

nr_env=""
if [[ -n "${CDP_NEWRELIC_APP_NAME:-}" ]]; then
  nr_env="NEW_RELIC_APP_NAME=${CDP_NEWRELIC_APP_NAME}"
fi
env_arg="$(gcloud_kv "${CDP_ENV_VARS:-}" "$nr_env")"
secret_arg="$(gcloud_kv "${CDP_SECRET_ENV:-}")"

args=(run deploy "$CDP_SERVICE_NAME"
  --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" --platform managed
  --image "$IMAGE"
  --memory "${CDP_MEMORY:-512Mi}" --cpu "${CDP_CPU:-1}"
  --min-instances "${CDP_MIN_INSTANCES:-0}" --max-instances "${CDP_MAX_INSTANCES:-10}"
  --labels "$labels" --quiet)
[[ -n "${CDP_RUNTIME_SERVICE_ACCOUNT:-}" ]] && args+=(--service-account "$CDP_RUNTIME_SERVICE_ACCOUNT")
[[ -n "$env_arg" ]] && args+=(--set-env-vars "$env_arg")
[[ -n "$secret_arg" ]] && args+=(--set-secrets "$secret_arg")
# Private by default: without a flag, --quiet keeps the service authenticated-only and gcloud does
# not touch the IAM policy (so the deployer only needs roles/run.developer). Making a service public
# is an IAM change; see docs/02-gcp-setup.md section 2.4.
if [[ "${CDP_ALLOW_UNAUTHENTICATED:-false}" == "true" ]]; then
  args+=(--allow-unauthenticated)
fi

run gcloud "${args[@]}"
# A previous rollback pins traffic to an old revision; send traffic back to the latest one.
run gcloud run services update-traffic "$CDP_SERVICE_NAME" --project "$CDP_GCP_PROJECT_ID" \
  --region "$CDP_REGION" --to-latest --quiet

if [[ "${CDP_DRY_RUN:-false}" == "true" ]]; then
  set_output revision "${CDP_SERVICE_NAME}-dryrun"
  set_output service_url "https://${CDP_SERVICE_NAME}-dryrun.a.run.app"
  exit 0
fi
desc="$(gcloud run services describe "$CDP_SERVICE_NAME" --project "$CDP_GCP_PROJECT_ID" --region "$CDP_REGION" \
  --format='value(status.latestReadyRevisionName,status.url)')"
revision="$(cut -f1 <<< "$desc")"
url="$(cut -f2 <<< "$desc")"
[[ -n "$revision" ]] || die "could not determine the new revision"
set_output revision "$revision"
set_output service_url "$url"
log "deployed revision $revision at $url"
