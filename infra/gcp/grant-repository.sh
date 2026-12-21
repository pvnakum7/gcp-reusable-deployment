#!/usr/bin/env bash
# Allow ONE GitHub repository to impersonate the deployer service account through WIF, and
# (optionally) allow the deployer to attach a runtime service account to the service.
#
# Usage:
#   ./grant-repository.sh --project acme-orders-prod --pool github-prod --repository acme-org/orders-api \
#       [--deployer cdp-deployer] [--runtime-sa orders-api-runtime@acme-orders-prod.iam.gserviceaccount.com] \
#       [--create-runtime-sa] [--secret newrelic-license-key]
set -Eeuo pipefail

PROJECT="" POOL="" REPO="" DEPLOYER="cdp-deployer" RUNTIME_SA="" CREATE_RUNTIME=false SECRET="" DRY_RUN=false
usage() { sed -n '2,9p' "$0"; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --pool) POOL="$2"; shift 2 ;;
    --repository) REPO="$2"; shift 2 ;;
    --deployer) DEPLOYER="$2"; shift 2 ;;
    --runtime-sa) RUNTIME_SA="$2"; shift 2 ;;
    --create-runtime-sa) CREATE_RUNTIME=true; shift ;;
    --secret) SECRET="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1"; usage ;;
  esac
done
[[ -n "$PROJECT" && -n "$POOL" && "$REPO" == */* ]] || usage
run() { echo "+ $*" >&2; [[ "$DRY_RUN" == "true" ]] || "$@"; }

if [[ "$DRY_RUN" == "true" ]]; then NUMBER=123456789012; else
  NUMBER="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')"; fi
SA="${DEPLOYER}@${PROJECT}.iam.gserviceaccount.com"
MEMBER="principalSet://iam.googleapis.com/projects/${NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository/${REPO}"

echo "== ${REPO} may impersonate ${SA}"
run gcloud iam service-accounts add-iam-policy-binding "$SA" --project "$PROJECT" \
  --role roles/iam.workloadIdentityUser --member "$MEMBER" --quiet >/dev/null

if [[ -n "$RUNTIME_SA" ]]; then
  if [[ "$CREATE_RUNTIME" == "true" ]] && { [[ "$DRY_RUN" == "true" ]] || ! gcloud iam service-accounts describe "$RUNTIME_SA" --project "$PROJECT" >/dev/null 2>&1; }; then
    run gcloud iam service-accounts create "${RUNTIME_SA%%@*}" --project "$PROJECT" --display-name "Runtime identity for ${REPO}"
  fi
  echo "== deployer may attach runtime identity ${RUNTIME_SA}"
  run gcloud iam service-accounts add-iam-policy-binding "$RUNTIME_SA" --project "$PROJECT" \
    --role roles/iam.serviceAccountUser --member "serviceAccount:${SA}" --quiet >/dev/null
  if [[ -n "$SECRET" ]]; then
    echo "== runtime identity may read secret ${SECRET}"
    run gcloud secrets add-iam-policy-binding "$SECRET" --project "$PROJECT" \
      --role roles/secretmanager.secretAccessor --member "serviceAccount:${RUNTIME_SA}" --quiet >/dev/null
  fi
else
  # Without a dedicated runtime SA, Cloud Run / Functions use the Compute default SA.
  COMPUTE_SA="${NUMBER}-compute@developer.gserviceaccount.com"
  echo "== no runtime SA given: deployer may attach the default compute SA (prefer a dedicated one)"
  run gcloud iam service-accounts add-iam-policy-binding "$COMPUTE_SA" --project "$PROJECT" \
    --role roles/iam.serviceAccountUser --member "serviceAccount:${SA}" --quiet >/dev/null
fi
echo "done"
