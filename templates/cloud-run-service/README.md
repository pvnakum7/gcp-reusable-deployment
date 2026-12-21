# Cloud Run service template

Sample Node.js 20 service (Express + New Relic agent) wired to the central deployment platform.

| File | Purpose |
|---|---|
| `.github/workflows/deploy.yml` | calls `reusable-deploy.yml`; `develop` → non-production, `main` → production (approval) |
| `.github/workflows/rollback.yml` | manual rollback (choose environment, optional revision) |
| `Dockerfile` | production image, runs as non-root, listens on `$PORT` |
| `newrelic.js` | agent config; app name and license key come from the platform |
| `src/app.js` | `/healthz` (used as `smoke_path`) and a sample API |
| `test/app.test.js` | `npm test` (node:test) |

Local: `npm ci && npm test && npm start`. Then follow `docs/04-onboarding.md` of the central repository.
Before the first push, replace `acme-org/central-deploy-platform` in both workflow files.
