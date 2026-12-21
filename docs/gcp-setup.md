# GCP setup, IAM permissions and authentication

Deployments use **keyless authentication**: GitHub's OIDC token is exchanged through **Workload Identity
Federation (WIF)** for a short-lived token of a **deployer service account**. No JSON keys exist anywhere.

## 2.1 Recommended project layout

| Project | Tier | Contains |
|---|---|---|
| `acme-<app>-prod` (one or more) | production | prod services, `github-prod` WIF pool, `cdp-deployer` SA |
| `acme-<app>-nonprod` (one or more) | non-production | dev/staging services, `github-nonprod` WIF pool, `cdp-deployer` SA |

Several applications may share a project. Every sheet row names its own project, so any mix works.

## 2.2 Bootstrap a project (once per project)

```bash
gcloud auth login
cd infra/gcp

# production project: tokens accepted only from your org, the "production" GitHub Environment, main/master
./setup-project.sh --project acme-orders-prod --tier production --github-org acme-org --region us-central1

# non-production project: tokens accepted from any repository of your org
./setup-project.sh --project acme-orders-nonprod --tier non-production --github-org acme-org --region us-central1
```

Add `--dry-run` to print every command without running it, and `--enable-source-deploy` if the project
hosts `cloud_run_source` apps (section 2.4). The script is idempotent and prints the
values for `config/deploy-targets.csv`:

```
wif_provider              projects/111111111111/locations/global/workloadIdentityPools/github-prod/providers/github
deployer_service_account  cdp-deployer@acme-orders-prod.iam.gserviceaccount.com
artifact_registry         us-central1-docker.pkg.dev/acme-orders-prod/apps
```

What it creates:

| Resource | Details |
|---|---|
| APIs | iam, iamcredentials, sts, run, cloudfunctions, cloudbuild, artifactregistry, secretmanager, eventarc, pubsub, logging |
| WIF pool | `github-prod` or `github-nonprod` |
| OIDC provider `github` | issuer `https://token.actions.githubusercontent.com`; mapping `google.subject, attribute.repository, attribute.repository_owner, attribute.ref, attribute.actor` |
| Attribute condition (non-prod) | `assertion.repository_owner == 'acme-org'` |
| Attribute condition (prod) | `... && assertion.environment == 'production' && (assertion.ref == 'refs/heads/main' \|\| assertion.ref == 'refs/heads/master')` |
| Service account | `cdp-deployer@<project>.iam.gserviceaccount.com` |
| Artifact Registry | docker repository `apps` in the region |

## 2.3 Grant each application repository (once per repo and project)

```bash
./grant-repository.sh --project acme-orders-prod --pool github-prod --repository acme-org/orders-api \
    --runtime-sa orders-api-runtime@acme-orders-prod.iam.gserviceaccount.com --create-runtime-sa \
    --secret newrelic-license-key
```

This binds `roles/iam.workloadIdentityUser` on the deployer SA to
`principalSet://iam.googleapis.com/projects/<NUMBER>/locations/global/workloadIdentityPools/github-prod/attribute.repository/acme-org/orders-api`.
Only that repository can impersonate the deployer. It also lets the deployer attach the runtime SA and
lets the runtime SA read the New Relic license secret.

## 2.4 IAM matrix (least privilege)

| Principal | Role | Scope | Why |
|---|---|---|---|
| GitHub repo (WIF principalSet) | `roles/iam.workloadIdentityUser` | deployer SA | impersonation, ID tokens for smoke tests |
| `cdp-deployer` | `roles/run.developer` | project | deploy revisions, update traffic (cannot change IAM policies) |
| `cdp-deployer` | `roles/cloudfunctions.developer` | project | deploy gen2 functions |
| `cdp-deployer` | `roles/cloudbuild.builds.editor` | project | functions are built by Cloud Build |
| `cdp-deployer` | `roles/artifactregistry.writer` | the `apps` repository only | push images |
| `cdp-deployer` | `roles/run.invoker` | project | call private services in the smoke test |
| `cdp-deployer` | `roles/logging.viewer` | project | read build/deploy logs |
| `cdp-deployer` | `roles/iam.serviceAccountUser` | each runtime SA | attach the runtime identity |
| runtime SA | `roles/secretmanager.secretAccessor` | each referenced secret | `secret_env` |

### Source deployments (`cloud_run_source`)

`gcloud run deploy --source` uploads the folder to Cloud Storage, builds it with Cloud Build (buildpacks or the
folder's Dockerfile) and pushes the image to the Artifact Registry repository `cloud-run-source-deploy`.
`setup-project.sh --enable-source-deploy` pre-creates that repository (writer only for the deployer) and grants
`roles/storage.admin` (needed once to create the source bucket) and `roles/serviceusage.serviceUsageConsumer`.
After the first successful deployment you can replace `roles/storage.admin` with `roles/storage.objectAdmin`
on the created bucket (`run-sources-<project>-<region>` or `<project>_cloudbuild`). The Cloud Build service
account must be able to push to `cloud-run-source-deploy` (`roles/artifactregistry.writer`).

### Things that need more than `run.developer`

* **`allow_unauthenticated=true`**: making a service public changes its IAM policy, which needs
  `roles/run.admin`. Better: let a platform admin grant `allUsers` → `roles/run.invoker` once, and keep
  the deployer on `run.developer`. Private services (the default) never touch the IAM policy: the deploy
  scripts pass no `--[no-]allow-unauthenticated` flag unless the sheet sets `allow_unauthenticated=true`.
* **Gen2 function builds**: Cloud Build runs as the project's build service account (the Compute default
  SA in new projects). If builds fail with permission errors, grant that SA `roles/cloudbuild.builds.builder`
  and give the deployer `roles/iam.serviceAccountUser` on it.
* **Event triggers** (`topic`, `bucket`): Eventarc needs `roles/eventarc.eventReceiver` on the runtime SA,
  and, for GCS triggers, the GCS service agent needs `roles/pubsub.publisher`.

## 2.5 Secrets for applications

```bash
printf '%s' "$NEW_RELIC_LICENSE_KEY" | gcloud secrets create newrelic-license-key \
    --project acme-orders-prod --replication-policy automatic --data-file=-
```

Reference it in the sheet: `secret_env = NEW_RELIC_LICENSE_KEY=newrelic-license-key:latest`.
The sheet validator rejects secret-looking names (`*PASSWORD*`, `*TOKEN*`, `*API_KEY*`, …) in plain `env_vars`.

## 2.6 How the token exchange is validated

1. The deploy job requests an OIDC token (`permissions: id-token: write`). Its claims include
   `repository`, `repository_owner`, `ref`, `environment`.
2. `google-github-actions/auth` exchanges it at STS against the provider in the sheet row (`wif_provider`).
   GCP evaluates the provider's **attribute condition**.
3. The federated identity impersonates `deployer_service_account`, which works only if that repository's
   principalSet holds `workloadIdentityUser`.
4. Tokens expire after one hour and are never written to logs.
