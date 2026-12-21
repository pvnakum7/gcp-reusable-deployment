# Cloud Function (gen2) template

Sample Python 3.12 HTTP function (`handle_payment`) with the New Relic agent, wired to the central
deployment platform.

| File | Purpose |
|---|---|
| `.github/workflows/deploy.yml` | calls `reusable-deploy.yml` (tests with `pytest`, then `gcloud functions deploy --gen2`) |
| `.github/workflows/rollback.yml` | manual rollback |
| `main.py` | entry point (`entry_point=handle_payment` in the sheet) |
| `requirements.txt` | runtime dependencies uploaded with the source |
| `test_main.py` | unit tests |
| `.gcloudignore` | keeps tests and CI files out of the upload |

Local: `pip install -r requirements.txt -r requirements-dev.txt && pytest -q && functions-framework --target=handle_payment`.
For a Pub/Sub function set `trigger_type=topic` and `trigger_value=<topic>` in the sheet and use
`@functions_framework.cloud_event`.
