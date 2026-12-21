# Setup: prerequisites, GitHub, secrets, onboarding

## 1. Prerequisites

| Where | Tools |
|---|---|
| GitHub-hosted runners | provided by the workflows (setup-node + corepack, setup-python + poetry/uv, setup-java, setup-dotnet, gcloud) |
| Local patch runs | `git` 2.31+, `gh` 2.40+, `python3` 3.8+ (+ `pip install openpyxl`), bash 3.2+ (Linux/macOS), the package managers your repositories use |
| GCP bootstrap | `gcloud` with Owner / IAM Admin on each target project (once) |
| E-mail | an Azure Communication Services resource with a connected email domain ([email-acs.md](email-acs.md)) |

## 2. Central repository

1. Create `acme-org/central-patch-deploy` (private or internal) and push this repository.
2. *Settings → Actions → General → Access*: **Accessible from repositories in the organization** (lets
   application repositories call the reusable workflows).
3. Protect `main` (required review + the `ci` checks). Changes to `config/` are then reviewed and validated.
4. Optional `CODEOWNERS`: `/config/ @acme-org/platform-team`.

## 3. GitHub App (cross-repository access)

Create an organisation GitHub App (no webhook) with repository permissions:

| Permission | Access | Why |
|---|---|---|
| Contents | Read and write | clone, push `security_version_fix_patch`, read the central repo from app workflows |
| Pull requests | Read and write | create / update the patch PR |
| Metadata | Read | repository lookup |

Install it on the central repository and every repository in `repositories.csv`. Pushes made with its token
trigger the target repositories' PR workflows (pushes made with `GITHUB_TOKEN` do not).

## 4. Secrets and variables

| Name | Type | Where | Used by |
|---|---|---|---|
| `CDP_APP_ID`, `CDP_APP_PRIVATE_KEY` | secret | org (central + app repos) | central-patch, reusable workflows |
| `ACS_HOST`, `ACS_KEY`, `ACS_FROM` | secret | org | e-mails (patch + deployments) |
| `NEW_RELIC_API_KEY` | secret | app repos, per GitHub Environment | health gate (optional) |
| `NEW_RELIC_REGION` | variable | org | `US` (default) / `EU` |

No GCP secrets: deployments use Workload Identity Federation ([gcp-setup.md](gcp-setup.md)).
Nothing secret is stored in `config/`; validation rejects URLs with credentials and secret-looking settings.

## 5. GitHub Environments in application repositories

| Environment | Protection |
|---|---|
| `production` | required reviewers, prevent self-review, deployment branches `main`/`master` only |
| `non-production` | deployment branches `develop` (reviewers optional) |

## 6. Onboard a repository (checklist)

- [ ] **Patch pipeline:** add a row to `config/repositories.csv` (POC, Mail_CC, `enabled=true`); run
      `python3 scripts/patch_config.py validate --check-remote`.
- [ ] GitHub App installed on the repository; `main`/`master` protected with required checks.
- [ ] **Deployments:** add rows to `config/deploy-targets.csv` (one per environment) and validate with
      `python3 deploy/validate_sheet.py`.
- [ ] GCP: `infra/gcp/setup-project.sh` (once per project; `--enable-source-deploy` for `cloud_run_source`) and
      `infra/gcp/grant-repository.sh` (per repository and project).
- [ ] Copy the matching template's `.github/workflows/` (deploy, rollback, optional dependency-update).
- [ ] GitHub Environments + `NEW_RELIC_API_KEY` (if used).
- [ ] First runs: `deploy` with `dry_run: true`, a real non-production deployment, the `rollback` workflow, then
      `central-patch` with `dry_run: true` for this repository only.

No common script is copied into the repository: everything runs from the central repository.
