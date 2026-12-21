# Reusable GCP deployment (Cloud Run container, Cloud Run source, Cloud Functions)

`.github/workflows/reusable-deploy.yml` deploys any application repository to GCP. The **target comes only from
`config/deploy-targets.csv` in this central repository**, matched by repository + branch, so an application
repository cannot redirect a deployment to another project or environment.

## 1. Deployment types

| `deployment_type` | What is deployed | How | Repository needs |
|---|---|---|---|
| `cloud_run` | container | `docker build` → push to Artifact Registry (`artifact_registry` column) → `gcloud run deploy --image` | `Dockerfile` listening on `$PORT` |
| `cloud_run_source` | serverless app from source | `gcloud run deploy --source` → Cloud Build with Google Cloud **buildpacks** (Node.js, Python, Go, Java, .NET, Ruby, PHP), or the folder's Dockerfile if present | source + dependency manifest; `Procfile` or language default start command |
| `cloud_function` | Cloud Functions 2nd gen | `gcloud functions deploy --gen2` with HTTP, Pub/Sub (`trigger_type=topic`) or Cloud Storage (`bucket`) trigger | function source, `runtime` and `entry_point` columns |

All three:

1. Authenticate keylessly with **Workload Identity Federation** (no JSON keys).
2. Record the serving revision before deploying.
3. Route 100% of traffic to the new revision.
4. Run the optional smoke test (`smoke_path`) and the New Relic health gate.
5. **Roll back automatically** by moving traffic to the previous revision when the deploy or the gate fails.
6. Send the **deployment e-mail** via ACS.
7. Upload `deployment-record.json`.

## 2. Pipeline

```mermaid
flowchart TD
    P[push / PR / dispatch in the app repo] --> R[resolve: deploy-targets.csv row for repo + branch]
    R -->|no row| S[skip]
    R --> B[build + unit tests; PR: docker build check]
    B -->|pull_request| V[done: validate only]
    B --> G{GitHub Environment approval<br/>production: required reviewers}
    G --> D[deploy job, one at a time per service]
    D --> T{deployment_type}
    T -->|cloud_run| C1[docker build/push + run deploy --image]
    T -->|cloud_run_source| C2[run deploy --source - Cloud Build buildpacks]
    T -->|cloud_function| C3[functions deploy --gen2]
    C1 & C2 & C3 --> H[smoke test + New Relic gate]
    H -->|fail| RB[traffic back to previous revision]
    H -->|pass| OK[SUCCEEDED]
    RB & OK --> M[deployment-record.json + ACS e-mail to POC / mail_cc]
```

Rollback on demand: `.github/workflows/reusable-rollback.yml` (in each repo: *Actions → rollback*), same
approval, same lock, e-mail included.

## 3. Use it from an application repository

Copy a template from `templates/`:

| Template | Type |
|---|---|
| `templates/cloud-run-service` | `cloud_run` (Node.js + Dockerfile + New Relic agent) |
| `templates/cloud-run-source-app` | `cloud_run_source` (Python Flask, `Procfile`, no Dockerfile) |
| `templates/cloud-function` | `cloud_function` (Python HTTP function) |

Each template has `.github/workflows/deploy.yml` (about 30 lines, it only calls the reusable workflow),
`rollback.yml` and `dependency-update.yml`. Replace `acme-org/central-patch-deploy` with your central repository.

```yaml
jobs:
  deploy:
    uses: acme-org/central-patch-deploy/.github/workflows/reusable-deploy.yml@main
    with:
      central_repository: acme-org/central-patch-deploy
      source_dir: .
      python_version: "3.12"
      test_command: pip install -r requirements.txt pytest && pytest -q
    secrets:
      NEW_RELIC_API_KEY: ${{ secrets.NEW_RELIC_API_KEY }}
      CDP_APP_ID: ${{ secrets.CDP_APP_ID }}
      CDP_APP_PRIVATE_KEY: ${{ secrets.CDP_APP_PRIVATE_KEY }}
      ACS_HOST: ${{ secrets.ACS_HOST }}
      ACS_KEY: ${{ secrets.ACS_KEY }}
      ACS_FROM: ${{ secrets.ACS_FROM }}
```

Inputs: `central_repository`, `central_ref`, `app_name` (monorepo), `source_dir`, `dockerfile`, `build_args`,
`node_version`, `python_version`, `test_command`, `dry_run`. Outputs: `status`, `revision`, `service_url`.

## 4. Register the application

Add one row per environment to `config/deploy-targets.csv` (column reference: [deploy-targets.md](deploy-targets.md)):

```csv
status-web,acme-org/status-web,develop,non-production,cloud_run_source,acme-orders-nonprod,us-central1,status-web,non-production,projects/222222222222/locations/global/workloadIdentityPools/github-nonprod/providers/github,cdp-deployer@acme-orders-nonprod.iam.gserviceaccount.com,,,,,http,,512Mi,1,0,5,false,APP_ENV=non-production,,,,,off,5,2000,0,99,120,true,false,/,commerce,web-team@acme.example,,true
```

Then prepare GCP ([gcp-setup.md](gcp-setup.md)): `infra/gcp/setup-project.sh` (add `--enable-source-deploy` for
`cloud_run_source`) once per project, and `infra/gcp/grant-repository.sh` once per repository and project.

## 5. Test a deployment safely

1. `python3 deploy/resolve_target.py --repository acme-org/status-web --branch develop --event push`: which row applies.
2. *Actions → deploy → Run workflow* with `dry_run: true`: prints every gcloud/docker command, deploys nothing.
3. Push to `develop` → non-production deployment, smoke test, e-mail.
4. Run the `rollback` workflow once in non-production.
5. Merge to `main` → approval → production.

## 6. Troubleshooting

| Symptom | Fix |
|---|---|
| `no target in the deploy targets sheet` | add/adjust the row (repository + branch) |
| WIF `attribute condition` rejected | production only from `main`/`master` in the `production` environment |
| `iam.serviceAccounts.actAs` denied | `grant-repository.sh --runtime-sa ...` |
| `cloud_run_source`: Cloud Build permission / bucket errors | `setup-project.sh --enable-source-deploy`; Cloud Build SA needs Artifact Registry writer |
| `cloud_run_source`: build cannot detect the language | add a dependency manifest (`requirements.txt`, `package.json`, `go.mod`, `pom.xml`) and a `Procfile`, or a Dockerfile |
| `container failed to start and listen on PORT` | the app must listen on `$PORT` |
| Function build fails | Cloud Build service account permissions ([gcp-setup.md](gcp-setup.md)) |
| No deployment e-mail | `ACS_*` secrets not passed by the calling workflow, or `poc_email` empty in the row |
