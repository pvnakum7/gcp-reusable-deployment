# Cloud Run source-deploy template (serverless app, no Dockerfile)

`gcloud run deploy --source` uploads this folder, Cloud Build builds it with Google Cloud buildpacks
(Python detected from `requirements.txt`, start command from `Procfile`) and Cloud Run serves it.
Register it in `config/deploy-targets.csv` with `deployment_type=cloud_run_source`.

Local: `pip install -r requirements.txt pytest && pytest -q && python main.py`.
