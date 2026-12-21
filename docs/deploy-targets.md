# Deploy targets sheet (`config/deploy-targets.csv`): Production / Non-Production

`config/deploy-targets.csv` is the **single source of truth** for what gets deployed where.
`config/deploy-targets.xlsx` is the same data for editing in Excel (drop-downs + a `column-guide`
sheet). Convert with `python scripts/sheet_tool.py to-csv` / `to-xlsx`. CI reads the CSV.

## 5.1 How a pipeline run picks a row

1. `repository` must equal the calling repository (case-insensitive).
2. `branch` must match the pushed branch: exact (`main`) or glob (`release/*`). An exact match wins over a glob.
3. If the workflow passes `app_name` (monorepo with several services), only that app is considered.
4. Exactly one **enabled** row must remain. None → the run is skipped (not an error). Disabled-only or
   several rows → the run fails with an explanation.
5. Event decides the mode: `pull_request` → build/test only; `push` / `workflow_dispatch` → deploy.

`python3 deploy/resolve_target.py --repository <owner/repo> --branch <branch> --event push` shows the result locally.

## 5.2 Production vs Non-Production

| Rule | Enforced by |
|---|---|
| `environment` is `production` or `non-production` | sheet validation |
| Production rows only for `main` / `master` | sheet validation **and** the production WIF provider condition |
| Production rows must have `approval_required=true` | sheet validation; approval itself = GitHub Environment reviewers |
| Production uses the production WIF pool / deployer SA / project | `wif_provider` + `deployer_service_account` in the row; the prod pool only trusts the `production` environment |
| Health gate `strict` recommended for production | warning if `off` |
| Public production endpoints | warning if `allow_unauthenticated=true` |

Typical mapping: `develop → non-production`, `release/* → non-production (staging environment)`,
`main → production`. Several non-production rows can use different `github_environment` values
(`dev`, `staging`), each with its own GitHub protection rules.

## 5.3 Column reference

| Column | Required | Default | Description |
|---|---|---|---|
| `app_name` | yes |  | Logical application name (lowercase, 3-63 chars). Unique together with environment. |
| `repository` | yes |  | GitHub repository as owner/name. |
| `branch` | yes |  | Branch that deploys to this row: exact (main) or glob (release/*). Production: main/master only. |
| `environment` | yes |  | production | non-production |
| `deployment_type` | yes |  | cloud_run (container from Dockerfile) | cloud_run_source (serverless app from source, buildpacks) | cloud_function (gen2) |
| `gcp_project_id` | yes |  | Target GCP project id. |
| `region` | yes |  | GCP region, e.g. us-central1. |
| `service_name` | yes |  | Cloud Run service or Cloud Function name. |
| `github_environment` | no |  | GitHub Environment used for approvals/secrets. Defaults to the environment value. |
| `wif_provider` | yes |  | Full Workload Identity Provider resource name (projects/<NUMBER>/locations/global/workloadIdentityPools/<POOL>/providers/<ID>). |
| `deployer_service_account` | yes |  | Service account impersonated by CI through WIF to deploy. |
| `runtime_service_account` | no |  | Identity the service/function runs as (recommended: one per app). |
| `artifact_registry` | cloud_run |  | Docker repository, e.g. us-central1-docker.pkg.dev/<project>/<repo>. |
| `runtime` | cloud_function |  | Functions runtime, e.g. python312, nodejs20, go122, java21. |
| `entry_point` | cloud_function |  | Function entry point (exported function name). |
| `trigger_type` | no | `http` | http (default) | topic | bucket (functions). |
| `trigger_value` | topic/bucket |  | Pub/Sub topic name or GCS bucket for event-triggered functions. |
| `memory` | no | `512Mi` | Memory limit, e.g. 512Mi, 1Gi. |
| `cpu` | no | `1` | vCPU count, e.g. 1, 2. |
| `min_instances` | no | `0` | Minimum instances (0 = scale to zero). |
| `max_instances` | no | `10` | Maximum instances. |
| `allow_unauthenticated` | no | `False` | true makes the HTTP endpoint public. Default false. |
| `env_vars` | no |  | Plain environment variables KEY=VALUE;KEY2=VALUE2. Never put secrets here. |
| `secret_env` | no |  | Secret Manager references KEY=secret-name:latest;KEY2=other:3. |
| `newrelic_app_name` | no |  | New Relic APM application name used for post-deploy health checks. |
| `newrelic_account_id` | with NR |  | New Relic account id (number). |
| `newrelic_synthetic_monitor` | no |  | Optional Synthetics monitor name used for availability. |
| `health_gate` | no | `standard` | strict (HEALTHY only) | standard (HEALTHY or DEGRADED) | off. |
| `health_max_error_rate` | no | `5.0` | Max error rate % (default 5). |
| `health_max_response_ms` | no | `2000.0` | Max average response time in ms (default 2000). |
| `health_min_throughput` | no | `1.0` | Min transactions in the check window; below this = NOT_REPORTING (default 1). |
| `health_min_availability` | no | `99.0` | Min availability % (default 99). |
| `health_wait_seconds` | no | `120` | Seconds to wait after deploy before the first health check (default 120). |
| `auto_rollback` | no | `True` | Roll back traffic automatically when deploy or health gate fails (default true). |
| `approval_required` | no | `True` | Require GitHub Environment approval (must be true for production). |
| `smoke_path` | no |  | HTTP path probed right after deploy, e.g. /healthz. |
| `owner_team` | no |  | Owning team. |
| `poc_email` | no |  | Point of contact e-mail (deployment notifications go here). |
| `mail_cc` | no |  | Extra recipients for deployment e-mails, separated by ';'. |
| `enabled` | no | `True` | false keeps the row but blocks deployments (default true). |

## 5.4 Validation rules (excerpt)

* Required columns, known column names only, typed values (booleans, ints, floats).
* Formats: project id, region, service name (≤ 49 chars, lowercase), full WIF provider name, service
  account e-mails, Artifact Registry path, memory (`512Mi`/`1Gi`), e-mail.
* Uniqueness: `app_name + environment`, `project + region + service`, `repository + branch + app_name`.
* `cloud_run` requires `artifact_registry`; `cloud_run_source` needs none (Cloud Build uses
  `cloud-run-source-deploy`); functions require `runtime` and `entry_point`; event triggers require `trigger_value`.
* `env_vars` keys that look secret are rejected; `secret_env` must be `KEY=secret:version`.
* Values in `env_vars` / `secret_env` must not contain `@` (used as the gcloud list delimiter).
* New Relic: `newrelic_account_id` is required with `newrelic_app_name`.

An invalid sheet blocks **all** deployments (fail closed). The `ci` workflow validates it on every pull request.

## 5.5 Sample sheet

The shipped sheet contains ten example rows: container Cloud Run, source-deployed Cloud Run
(`status-web`), Cloud Functions, production and non-production, a `release/*` staging row, a
Pub/Sub-triggered function and one disabled application.
Replace the project ids, project numbers, service accounts and New Relic ids with yours.
