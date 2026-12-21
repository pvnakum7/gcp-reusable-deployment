# Central Patch & Deploy (Repo-1)

One central GitHub repository that provides:

1. **Automated dependency/security patches for a list of repositories.** Every repository in
   `config/repositories.csv` gets its applications detected (Node.js, React, Angular, Python, Java Maven, .NET),
   its dependencies updated from main/master onto `security_version_fix_patch`, one pull request, a
   repository report, and an e-mail. Managers get a consolidated Excel / TXT / ZIP report.
2. **Reusable GCP deployment** for **Cloud Run containers**, **Cloud Run source-based serverless apps**
   (buildpacks) and **Cloud Functions (gen2)**. It has keyless WIF authentication, approvals, an optional
   New Relic health gate, automatic and manual rollback, and deployment e-mails.
3. **E-mail notifications through Azure Communication Services**, configured with `ACS_HOST`, `ACS_KEY` and
   `ACS_FROM`.

Application repositories only contain their code and a ~30-line workflow that calls this repository. No common
logic is duplicated.

```
                     config/repositories.csv                         config/deploy-targets.csv
                               │                                                │
 central-patch.yml ── patch-repo.sh × N ── PR (security_version_fix_patch) ──► app repo checks ──► merge
       │                       │                                                │
       │                 reports + POC e-mail (ACS)                    app deploy.yml ─► reusable-deploy.yml
       ▼                                                                         │
 consolidated Excel / TXT / ZIP ─► manager e-mail (ACS)        Cloud Run (image | source) / Cloud Functions
                                                                         └─► deployment e-mail (ACS)
```

## Quick start

```bash
# 1. dependency updates for ONE local repository (no GitHub needed), dry run first
tools/dep-update/dep-update.sh ~/src/my-repo
tools/dep-update/dep-update.sh --level patch --apply ~/src/my-repo

# 2. patch every repository in config/repositories.csv from your machine
export GH_TOKEN=$(gh auth token) TZ=Asia/Kolkata
export ACS_HOST=myacs.india.communication.azure.com ACS_KEY='<access key>' ACS_FROM='DoNotReply@<domain>'
pip install openpyxl
scripts/patch-all.sh --dry-run --email-dry-run       # preview: nothing pushed, e-mails written to output/email-preview/
scripts/patch-all.sh --level patch                   # real run

# 3. test the e-mail settings
python3 scripts/acs_email.py --to you@acme.com --subject "ACS test" --text "hello"
```

In GitHub: *Actions → central-patch → Run workflow* (weekly schedule built in). Deployments run from each
application repository's `deploy` workflow.

## Repository layout

```
.github/workflows/
  central-patch.yml               multi-repository patch pipeline (validate → patch matrix → consolidate + e-mail)
  reusable-deploy.yml             Cloud Run (container | source) / Cloud Functions deployment, called by app repos
  reusable-rollback.yml           manual traffic rollback, called by app repos
  reusable-dependency-update.yml  single-repository self-service dependency PR (optional)
  ci.yml                          validation, lint, unit tests, end-to-end suites
config/
  repositories.csv / .xlsx        repository inventory for patching (CSV is the runtime source)
  email-config.json               manager_to, all_mail_cc, switches (no secrets)
  deploy-targets.csv / .xlsx      deployment targets: repo + branch → environment, project, region, type, WIF, POC
scripts/
  patch-repo.sh                   patch one repository (clone → update → push → PR → report)
  patch-all.sh                    patch all repositories locally + consolidated reports + e-mails
  patch_config.py                 inventory validation, matrix, CSV ↔ XLSX
  reports.py                      repository TXT, consolidated TXT, Excel, ZIP, PR body
  notify.py                       repository / failure / summary / deployment e-mails (dedup + ledger)
  acs_email.py                    Azure Communication Services e-mail client (HMAC auth, attachments, polling)
  sheet_tool.py                   deploy-targets CSV ↔ XLSX
deploy/                           resolve_target.py, deploy-cloud-run.sh, deploy-cloud-run-source.sh,
                                  deploy-cloud-function.sh, health_gate.py, rollback.sh, report.py
cdp/core/                         deploy-targets parsing/validation, New Relic client (stdlib only)
tools/dep-update/                 dep-update.sh: detection + dependency updates (see its README)
templates/                        cloud-run-service, cloud-run-source-app, cloud-function (workflows + sample app)
infra/gcp/                        setup-project.sh, grant-repository.sh (WIF + least-privilege IAM)
tests/                            pytest (91), e2e/run-e2e.sh (git remotes + gh stub + ACS mock)
docs/                             setup, patch pipeline, deployment, e-mail, GCP, deploy targets, New Relic
```

## Documentation

| Guide | |
|---|---|
| [docs/setup.md](docs/setup.md) | prerequisites, GitHub App, secrets, environments, onboarding checklist |
| [docs/patch-pipeline.md](docs/patch-pipeline.md) | multi-repository patching: flow, inventory columns, running it, outputs, idempotency |
| [tools/dep-update/README.md](tools/dep-update/README.md) | dependency updater: technologies, package-manager detection, levels, safety, reports |
| [docs/deployment.md](docs/deployment.md) | Cloud Run container / source and Cloud Functions deployment, templates, rollback |
| [docs/deploy-targets.md](docs/deploy-targets.md) | deploy targets sheet columns, production vs non-production rules |
| [docs/email-acs.md](docs/email-acs.md) | Azure Communication Services setup, notifications, de-duplication, troubleshooting |
| [docs/gcp-setup.md](docs/gcp-setup.md) | Workload Identity Federation, IAM matrix, source-deploy permissions |
| [docs/newrelic.md](docs/newrelic.md) | optional post-deployment health gate |

## Secrets

| Secret | Purpose |
|---|---|
| `CDP_APP_ID`, `CDP_APP_PRIVATE_KEY` | GitHub App: clone/push/PR across repositories, read this repo from app workflows |
| `ACS_HOST`, `ACS_KEY`, `ACS_FROM` | Azure Communication Services e-mail |
| `NEW_RELIC_API_KEY` (optional) | health gate |

GCP uses Workload Identity Federation, so there are no JSON keys. Configuration files contain no secrets (validated).

## Verification status

Executed and passing in the build environment:

* `pytest`: 91 tests. They cover ACS HMAC signing against the documented algorithm, the client against a mock
  server that re-verifies every signature, retries, repeatability and size limits, recipient normalisation,
  inventory validation, the repository / consolidated / Excel / ZIP reports, all notification types, the
  deploy-targets rules, dry-runs of all three deploy scripts (including `cloud_run_source`), and the workflow wiring.
* `tests/e2e/run-e2e.sh`: 40 checks. Four repositories run as local git remotes, with real npm/PyPI
  updates, a stand-in `gh` and the ACS mock. They cover:
  * pushes to the patch branch only, main untouched, only manifest/lock files committed
  * one PR per repository, updated on re-runs
  * rejection of a non-main/master default branch and isolation of an unreachable repository
  * all reports and attachments, correct recipients and CC de-duplication, a separate failure e-mail
  * no duplicate pushes, PRs or e-mails on a re-run, and a rebuild when main moves
  * dry run, retry on 503, a wrong key, and oversized or disallowed attachments
* `tools/dep-update/tests/run-tests.sh`: 68 checks with real npm, pnpm, Yarn, pip, Poetry and uv, plus test
  doubles for Maven and .NET.
* shellcheck and yamllint are clean.

Not executed here, because they need your accounts: a real ACS resource (the HMAC scheme was checked against
Microsoft's documented algorithm, not the live service), the GitHub API and Actions runs, GCP deployments and
WIF, New Relic, and Maven Central / NuGet. Start with a dry run: `scripts/patch-all.sh --dry-run --email-dry-run`,
then the `central-patch` workflow with `dry_run: true` and one repository, then `acs_email.py` with your settings.
