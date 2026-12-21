# Multi-repository patch pipeline

Updates the dependencies of every repository listed in `config/repositories.csv`, one pull request per
repository, with per-repository and consolidated reports and e-mails.

## 1. Flow per repository (`scripts/patch-repo.sh`)

```mermaid
flowchart TD
    A[row in repositories.csv] --> B{enabled?}
    B -->|no| Z[skipped]
    B -->|yes| C[validate identity: exists, matches owner/name, not archived, token can push]
    C --> D[default branch: configured or remote HEAD; must be main/master]
    D --> E[clone main/master]
    E --> F[tools/dep-update/dep-update.sh --apply<br/>detect apps + package managers, update in a sandbox,<br/>commit only manifest/lock files]
    F -->|no changes| N[NO_CHANGES]
    F --> G{same changes already on<br/>security_version_fix_patch?}
    G -->|yes| H[no push]
    G -->|no| I[push --force-with-lease<br/>branch rebuilt from main/master]
    H & I --> J[pull request: update the open one or create it<br/>body = dependency report, reviewers added]
    J --> K[results/Repo.json + reports/Repo/Repo-patch-updated-report-DD-MM-YYYY.txt]
    K --> L[e-mail POC + Mail_CC, failure e-mail if needed]
```

* Patches are generated **only from main/master**. A repository whose default branch is anything else is
  rejected (`ERROR`) and reported.
* Automated changes **never go to main/master directly**. They go to `security_version_fix_patch`, then through
  the pull request with the repository's own checks and approvals.
* The pull request triggers the repository's build / unit tests / coverage / SonarQube checks, i.e. its normal
  PR workflow, including the `deploy` workflow's validate mode. After approval and merge, the repository's
  `deploy` workflow deploys to production with environment approval.
* Dependency statuses: `UPGRADE` (updated), `FAILED` (attempted, rejected by the package manager or tests;
  left unchanged), `SKIP` (up to date, excluded, or held by the level/policy). `PLANNED` in dry runs.
* Repository statuses: `SUCCESS`, `PARTIAL` (some dependencies failed), `NO_CHANGES`, `DRY_RUN`, `FAILED`, `ERROR`
  (the run stopped at a stage: resolve, clone, dependency-update, push, pull-request).

## 2. Inventory: `config/repositories.csv` (Excel copy: `config/repositories.xlsx`)

| Column | Required | Meaning |
|---|---|---|
| `repository_name` | yes | GitHub repository name |
| `repository_owner` | yes | organisation / user |
| `repository_url` | no | clone URL; blank = `https://github.com/<owner>/<name>.git`. **Never put tokens in it** (rejected) |
| `default_branch` | no | `main`, `master` or `auto` (read from GitHub). Default `auto` |
| `level` | no | `patch` / `minor` / `major`; blank = the run's level |
| `only` | no | `node;python;maven;dotnet` |
| `include` / `exclude` | no | application folder globs, `;` separated (e.g. `services/*`) |
| `exclude_deps` | no | dependencies never to update, `;` separated, globs (`typescript;@types/*`) |
| `run_tests` | no | `true` = run each app's tests in the sandbox; failing tests keep the update out |
| `reviewers` | no | GitHub logins requested on the PR, `;` separated |
| `poc_name`, `poc_email` | yes | repository point of contact (e-mail To) |
| `mail_cc` | no | CC list, `;` separated |
| `enabled` | no | `false` = onboarding not finished, skipped |

Edit in Excel and convert: `python3 scripts/patch_config.py to-csv` (refuses invalid data);
`python3 scripts/patch_config.py to-xlsx` goes the other way. The CSV is what runs.

Validation (`python3 scripts/patch_config.py validate [--check-remote]`, also the first CI job and the first job
of the pipeline): required fields, names, URL format and no credentials, branch rule, levels, e-mail format,
duplicate repositories / URLs, duplicate e-mails, disabled repositories, `email-config.json` recipients and no
secrets; with `--check-remote`, that every enabled repository is reachable and its default branch is main/master.

## 3. Running it

### GitHub Actions (`.github/workflows/central-patch.yml`)

Scheduled weekly (Monday 02:47 IST) and manually (*Actions → central-patch → Run workflow*: level,
repositories, dry run, e-mails). Jobs:

1. `prepare` validates the configuration and builds the repository matrix.
2. `patch` runs one job per repository (4 in parallel, `fail-fast: false`), sends the POC e-mail and uploads `patch-<Repo>`.
3. `report` merges all results and builds the consolidated TXT, Excel and ZIP. It then e-mails `manager_to` / `all_mail_cc` and uploads `patch-summary`.

### Locally

```bash
export GH_TOKEN=$(gh auth token)            # or a GitHub App installation token
export ACS_HOST=... ACS_KEY=... ACS_FROM=...  # optional; without them e-mails are skipped with a warning
export TZ=Asia/Kolkata

scripts/patch-all.sh --dry-run --email-dry-run          # preview everything, nothing pushed or sent
scripts/patch-all.sh --level patch                      # all enabled repositories
scripts/patch-all.sh --level minor --only Repo-2,Repo-3
scripts/patch-repo.sh --repo Repo-2 --level patch       # a single repository (no consolidated report)
```

Needs: `git` 2.31+, `gh` (pull requests), `python3` 3.8+ (`pip install openpyxl` for the Excel report), and
the package managers of the repositories (node/npm, pnpm, yarn, python/pip, poetry, uv, mvn, dotnet). See
`tools/dep-update/README.md`.

## 4. Outputs (`output/`)

```
output/
├── reports/<Repo>/<Repo>-patch-updated-report-DD-MM-YYYY.txt   repository report
├── reports/<Repo>/dep-update/                                  detailed dependency reports, diffs, logs
├── reports/<Repo>/patch-run.log
├── results/<Repo>.json                                         machine-readable result incl. e-mail status
├── summary/summary-patch-version-update-report.xlsx            Repository Summary | Package Details | Execution Summary
├── summary/All-repo-auto-patch-update-summery-DD-MM-YYYY.txt   overall totals only
├── artifacts/repository-reports.zip                            all repository TXT reports (reports/<Repo>/...)
├── artifacts/execution-results.json
└── email-ledger*.json                                          sent e-mails (prevents duplicates)
```

The repository TXT report contains every field of the requirement: repository name/owner/URL, default and
patch branch, POC, execution date, patch type, workflow run id/URL, commit SHA, PR id/URL, every dependency
(old version, new version, status), build / unit test / coverage / SonarQube / Quality Gate / deployment status,
deployment environment, start/end timestamps, failure details.

> Build, coverage, SonarQube and deployment happen **in each repository** after the PR is opened or merged.
> The patch report therefore shows `PENDING_PR_CHECKS` / `AFTER_MERGE` for them (unit tests show
> `PASSED`/`FAILED` when `run_tests=true`). The `deploy` workflow sends its own deployment e-mail.

## 5. Safety, idempotency and retries

| Concern | Handling |
|---|---|
| wrong repository | identity check (GitHub API: full name, archived, push permission) before cloning |
| tokens in logs/files | git authenticates via a credential helper reading `GH_TOKEN` from the environment; URLs with credentials are rejected |
| concurrent runs | workflow `concurrency: central-patch` |
| duplicate branches / commits | branch rebuilt from main/master each run, pushed only when its content changed (`--force-with-lease`) |
| duplicate pull requests | the open PR for `security_version_fix_patch → main/master` is updated |
| duplicate e-mails | ledger + ACS repeatability id per execution (see `email-acs.md`) |
| failed repositories | isolated: other repositories continue, the failure is reported and e-mailed, the job is marked failed |
| re-run | safe at any time ("Re-run failed jobs" included) |
| troubleshooting | `patch-run.log`, `dep-update/commands.log`, `changes.diff` per app, all kept 90 days as artifacts |

## 6. GitHub setup for the central repository

* A **GitHub App** installed on the target repositories with *Contents: read & write*, *Pull requests: read &
  write*, *Metadata: read*. Secrets in the central repository: `CDP_APP_ID`, `CDP_APP_PRIVATE_KEY`. Pushes made
  with the App token trigger the target repositories' PR checks (the default `GITHUB_TOKEN` would not).
* `ACS_HOST`, `ACS_KEY`, `ACS_FROM` as secrets.
* Target repositories: protect `main`/`master` (required reviews + required checks). If
  `security_version_fix_patch` is protected, allow the App to force-push to it.
