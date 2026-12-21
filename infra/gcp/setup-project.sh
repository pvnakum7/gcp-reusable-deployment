#!/usr/bin/env bash
# One-time bootstrap of a GCP project for the central deployment platform.
#
# Creates (idempotently):
#   * required APIs
#   * a Workload Identity Pool + GitHub OIDC provider, restricted to your GitHub organisation
#     (and, for production, to the "production" GitHub Environment on main/master)
#   * a deployer service account with least-privilege roles
#   * an Artifact Registry docker repository (Cloud Run images)
#
# Usage:
#   ./setup-project.sh --project acme-orders-prod --tier production --github-org acme-org \
#       [--region us-central1] [--ar-repo apps] [--pool github-prod] [--github-environment production]
#       [--enable-source-deploy]   # also allow deployment_type=cloud_run_source (Cloud Build + buildpacks)
#   ./setup-project.sh --project acme-orders-nonprod --tier non-production --github-org acme-org
#
# Then grant each application repository with ./grant-repository.sh.
# Prints the wif_provider and deployer_service_account values for config/deploy-targets.csv.
set -Eeuo pipefail

PROJECT="" TIER="" ORG="" REGION="us-central1" AR_REPO="apps" POOL="" PROVIDER="github" SA_NAME="cdp-deployer"
GH_ENV="production" DRY_RUN=false SOURCE_DEPLOY=false

usage() { sed -n '2,20p' "$0"; exit 1; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT="$2"; shift 2 ;;
    --tier) TIER="$2"; shift 2 ;;
    --github-org) ORG="$2"; shift 2 ;;
    --region) REGION="$2"; shift 2 ;;
    --ar-repo) AR_REPO="$2"; shift 2 ;;
    --pool) POOL="$2"; shift 2 ;;
    --github-environment) GH_ENV="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --enable-source-deploy) SOURCE_DEPLOY=true; shift ;;
    -h|--help) usage ;;
    *) echo "unknown argument $1"; usage ;;
  esac
done
[[ -n "$PROJECT" && -n "$ORG" ]] || usage
[[ "$TIER" == "production" || "$TIER" == "non-production" ]] || { echo "--tier must be production or non-production"; exit 1; }
[[ -n "$POOL" ]] || POOL=$([[ "$TIER" == "production" ]] && echo github-prod || echo github-nonprod)

run() { echo "+ $*" >&2; [[ "$DRY_RUN" == "true" ]] || "$@"; }
exists() { [[ "$DRY_RUN" == "true" ]] && return 1; "$@" >/dev/null 2>&1; }

if [[ "$DRY_RUN" == "true" ]]; then
  NUMBER="123456789012"
else
  NUMBER="$(gcloud projects describe "$PROJECT" --format='value(projectNumber)')"
fi
SA="${SA_NAME}@${PROJECT}.iam.gserviceaccount.com"

echo "== enabling APIs"
run gcloud services enable --project "$PROJECT" \
  iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com cloudresourcemanager.googleapis.com \
  run.googleapis.com cloudfunctions.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com \
  secretmanager.googleapis.com eventarc.googleapis.com pubsub.googleapis.com logging.googleapis.com

echo "== workload identity pool ${POOL}"
if ! exists gcloud iam workload-identity-pools describe "$POOL" --project "$PROJECT" --location global; then
  run gcloud iam workload-identity-pools create "$POOL" --project "$PROJECT" --location global \
    --display-name "GitHub Actions (${TIER})"
fi

# Only tokens from your organisation are accepted. Production additionally requires the job to
# run in the protected GitHub Environment and on main/master - so a feature branch can never
# obtain production credentials, even if someone edits a workflow.
CONDITION="assertion.repository_owner == '${ORG}'"
if [[ "$TIER" == "production" ]]; then
  CONDITION+=" && assertion.environment == '${GH_ENV}' && (assertion.ref == 'refs/heads/main' || assertion.ref == 'refs/heads/master')"
fi
MAPPING="google.subject=assertion.sub,attribute.repository=assertion.repository,attribute.repository_owner=assertion.repository_owner,attribute.ref=assertion.ref,attribute.actor=assertion.actor"

echo "== OIDC provider ${PROVIDER}"
if exists gcloud iam workload-identity-pools providers describe "$PROVIDER" --project "$PROJECT" --location global --workload-identity-pool "$POOL"; then
  run gcloud iam workload-identity-pools providers update-oidc "$PROVIDER" --project "$PROJECT" --location global \
    --workload-identity-pool "$POOL" --attribute-mapping "$MAPPING" --attribute-condition "$CONDITION"
else
  run gcloud iam workload-identity-pools providers create-oidc "$PROVIDER" --project "$PROJECT" --location global \
    --workload-identity-pool "$POOL" --display-name "GitHub OIDC" \
    --issuer-uri "https://token.actions.githubusercontent.com" \
    --attribute-mapping "$MAPPING" --attribute-condition "$CONDITION"
fi

echo "== deployer service account ${SA}"
if ! exists gcloud iam service-accounts describe "$SA" --project "$PROJECT"; then
  run gcloud iam service-accounts create "$SA_NAME" --project "$PROJECT" \
    --display-name "Central deployment platform deployer (${TIER})"
fi

# Least privilege for deploying Cloud Run services and gen2 Cloud Functions:
#   run.developer            deploy revisions, update traffic (no IAM policy changes)
#   cloudfunctions.developer deploy functions
#   artifactregistry.writer  push images (scoped to the repository below, not the project)
#   cloudbuild.builds.editor functions are built by Cloud Build
#   run.invoker              call private services in the post-deploy smoke test
#   logging.viewer           read build/deploy logs when troubleshooting
for role in roles/run.developer roles/cloudfunctions.developer roles/cloudbuild.builds.editor \
            roles/run.invoker roles/logging.viewer; do
  run gcloud projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:${SA}" --role "$role" \
    --condition=None --quiet >/dev/null
done

echo "== artifact registry ${AR_REPO} (${REGION})"
if ! exists gcloud artifacts repositories describe "$AR_REPO" --project "$PROJECT" --location "$REGION"; then
  run gcloud artifacts repositories create "$AR_REPO" --project "$PROJECT" --location "$REGION" \
    --repository-format docker --description "Images deployed by the central deployment platform"
fi
run gcloud artifacts repositories add-iam-policy-binding "$AR_REPO" --project "$PROJECT" --location "$REGION" \
  --member "serviceAccount:${SA}" --role roles/artifactregistry.writer --quiet >/dev/null

if [[ "$SOURCE_DEPLOY" == "true" ]]; then
  echo "== source deployments (cloud_run_source)"
  # gcloud run deploy --source uploads the source to a Cloud Storage bucket, builds it with Cloud Build and
  # pushes the image to the Artifact Registry repository "cloud-run-source-deploy" (created here, so the
  # deployer never needs Artifact Registry admin).
  if ! exists gcloud artifacts repositories describe cloud-run-source-deploy --project "$PROJECT" --location "$REGION"; then
    run gcloud artifacts repositories create cloud-run-source-deploy --project "$PROJECT" --location "$REGION" \
      --repository-format docker --description "Images built by Cloud Run source deployments"
  fi
  run gcloud artifacts repositories add-iam-policy-binding cloud-run-source-deploy --project "$PROJECT" --location "$REGION" \
    --member "serviceAccount:${SA}" --role roles/artifactregistry.writer --quiet >/dev/null
  # storage.admin is needed once to create the source bucket; afterwards it can be reduced to
  # roles/storage.objectAdmin on that bucket (see docs/gcp-setup.md).
  for role in roles/storage.admin roles/serviceusage.serviceUsageConsumer; do
    run gcloud projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:${SA}" --role "$role" \
      --condition=None --quiet >/dev/null
  done
fi

cat <<EOF

Done. config/deploy-targets.csv values for ${PROJECT}:
  wif_provider              projects/${NUMBER}/locations/global/workloadIdentityPools/${POOL}/providers/${PROVIDER}
  deployer_service_account  ${SA}
  artifact_registry         ${REGION}-docker.pkg.dev/${PROJECT}/${AR_REPO}

Next: allow each application repository to use the deployer:
  ./grant-repository.sh --project ${PROJECT} --pool ${POOL} --repository ${ORG}/<repo> [--runtime-sa <sa-email>]
EOF
