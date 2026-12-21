"""Exercise the CI deploy scripts exactly as the workflow calls them, with CDP_DRY_RUN=true
(and stub gcloud/docker binaries that fail loudly if a real command were attempted)."""
import json
import os
import subprocess
import sys

import pytest

from conftest import ROOT

DEPLOY = ROOT / "deploy"


@pytest.fixture()
def gha(tmp_path):
    """Simulated GitHub Actions environment with stub cloud CLIs."""
    bindir = tmp_path / "bin"
    bindir.mkdir()
    for tool in ("gcloud", "docker"):
        stub = bindir / tool
        stub.write_text("#!/bin/sh\necho \"STUB $0 $*\" >&2\nexit 99\n")
        stub.chmod(0o755)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CDP_", "GITHUB_"))}
    env.update(PATH=f"{bindir}:{env['PATH']}", GITHUB_OUTPUT=str(tmp_path / "out"), GITHUB_STEP_SUMMARY=str(tmp_path / "sum"),
               GITHUB_SHA="0123456789abcdef0123456789abcdef01234567", GITHUB_RUN_ID="4242", GITHUB_RUN_ATTEMPT="1",
               GITHUB_ACTOR="Paras-Dev", GITHUB_REPOSITORY="acme-org/orders-api", GITHUB_REF_NAME="main",
               GITHUB_SERVER_URL="https://github.com", CDP_DRY_RUN="true", CDP_TARGET_ENV=str(tmp_path / "target.env"))
    (tmp_path / "out").write_text("")

    def run(args, **extra):
        e = {**env, **extra}
        p = subprocess.run(args, cwd=tmp_path, env=e, capture_output=True, text=True)
        outputs = {}
        for line in (tmp_path / "out").read_text().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                outputs[k] = v
        return p, outputs

    run.tmp = tmp_path
    return run


def resolve(gha, repo, branch, event="push", extra=()):
    return gha([sys.executable, str(DEPLOY / "resolve_target.py"), "--repository", repo, "--branch", branch,
                "--event", event, "--github-output", "--env-file", str(gha.tmp / "target.env"), *extra])


def test_resolve_outputs_and_env_file(gha):
    p, out = resolve(gha, "acme-org/orders-api", "main")
    assert p.returncode == 0, p.stdout + p.stderr
    assert out["matched"] == "true" and out["mode"] == "deploy"
    assert out["environment"] == "production" and out["github_environment"] == "production"
    assert out["concurrency_key"] == "cdp-acme-orders-prod-us-central1-orders-api"
    assert json.loads(out["target_json"])["service_name"] == "orders-api"
    env = (gha.tmp / "target.env").read_text()
    assert "CDP_ENV_VARS='LOG_LEVEL=info;APP_ENV=production'" in env
    assert "CDP_AUTO_ROLLBACK=true" in env


def test_resolve_pull_request_validates_only(gha):
    _, out = resolve(gha, "acme-org/orders-api", "develop", event="pull_request")
    assert out["mode"] == "validate"


def test_resolve_no_match_skips(gha):
    p, out = resolve(gha, "acme-org/orders-api", "feature/new-ui")
    assert p.returncode == 0 and out["matched"] == "false" and out["mode"] == "skip"


def test_resolve_disabled_fails(gha):
    p, _ = resolve(gha, "acme-org/reports-api", "develop")
    assert p.returncode == 3 and "disabled" in p.stdout


def test_cloud_run_dry_run(gha, tmp_path):
    resolve(gha, "acme-org/orders-api", "main")
    (tmp_path / "Dockerfile").write_text("FROM scratch\n")
    p, out = gha(["bash", str(DEPLOY / "deploy-cloud-run.sh")], SOURCE_DIR=".")
    assert p.returncode == 0, p.stderr
    log = p.stderr
    assert "STUB" not in log
    assert "docker push us-central1-docker.pkg.dev/acme-orders-prod/apps/orders-api:0123456789abcdef" in log
    assert "gcloud run deploy orders-api --project acme-orders-prod --region us-central1" in log
    assert "--set-env-vars ^@^LOG_LEVEL=info@APP_ENV=production@NEW_RELIC_APP_NAME=orders-api-prod" in log
    assert "--set-secrets ^@^NEW_RELIC_LICENSE_KEY=newrelic-license-key:latest" in log
    assert "allow-unauthenticated" not in log and "--service-account orders-api-runtime@" in log
    assert "cdp-actor=paras-dev" in log
    assert "update-traffic orders-api" in log and "--to-latest" in log
    assert out["revision"] == "orders-api-dryrun" and out["image"].endswith(":0123456789abcdef0123456789abcdef01234567")


def test_cloud_run_requires_dockerfile(gha):
    resolve(gha, "acme-org/orders-api", "main")
    p, _ = gha(["bash", str(DEPLOY / "deploy-cloud-run.sh")])
    assert p.returncode != 0 and "Dockerfile not found" in p.stderr


def test_cloud_function_topic_dry_run(gha):
    resolve(gha, "acme-org/notifications-function", "develop")
    p, out = gha(["bash", str(DEPLOY / "deploy-cloud-function.sh")])
    assert p.returncode == 0, p.stderr
    log = p.stderr
    assert "gcloud functions deploy notifications-fn --gen2 --project acme-notify-nonprod --region us-central1" in log
    assert "--runtime nodejs20 --entry-point onMessage" in log
    assert "--trigger-topic order-events" in log and "--trigger-http" not in log
    assert out["service_url"].endswith("/notifications-fn")


def test_cloud_function_http_dry_run(gha):
    resolve(gha, "acme-org/payments-function", "main")
    p, _ = gha(["bash", str(DEPLOY / "deploy-cloud-function.sh")])
    assert p.returncode == 0, p.stderr
    assert "--trigger-http" in p.stderr and "allow-unauthenticated" not in p.stderr


def test_rollback_dry_run(gha):
    resolve(gha, "acme-org/orders-api", "main")
    p, out = gha(["bash", str(DEPLOY / "rollback.sh")], ROLLBACK_REVISION="orders-api-00041-abc")
    assert p.returncode == 0, p.stderr
    assert "--to-revisions orders-api-00041-abc=100" in p.stderr
    assert out["revision"] == "orders-api-00041-abc"


def test_health_gate_dry_run_and_skip(gha):
    resolve(gha, "acme-org/orders-api", "main")
    p, out = gha([sys.executable, str(DEPLOY / "health_gate.py")], SERVICE_URL="https://x.a.run.app")
    assert p.returncode == 0, p.stdout + p.stderr
    assert out["health_passed"] == "true" and out["health_status"] == "HEALTHY"
    record = json.loads((gha.tmp / "health.json").read_text())
    assert record["gate"] == "strict" and record["passed"] is True


def test_health_gate_fails_unhealthy(gha):
    resolve(gha, "acme-org/notifications-function", "develop")
    p, out = gha([sys.executable, str(DEPLOY / "health_gate.py")], CDP_HEALTH_ATTEMPTS="2")
    assert p.returncode == 1 and out["health_status"] == "UNHEALTHY" and out["health_passed"] == "false"


def test_health_gate_missing_key_fails_closed(gha):
    resolve(gha, "acme-org/orders-api", "main")
    p, out = gha([sys.executable, str(DEPLOY / "health_gate.py")], CDP_DRY_RUN="false",
                 CDP_HEALTH_ATTEMPTS="1", SERVICE_URL="")
    assert p.returncode == 1 and out["health_status"] == "UNKNOWN"


@pytest.mark.parametrize("deploy,health,rollback,expected", [
    ("success", "success", "", "SUCCEEDED"),
    ("success", "failure", "success", "ROLLED_BACK"),
    ("success", "failure", "skipped", "FAILED"),
    ("failure", "skipped", "success", "ROLLED_BACK"),
    ("failure", "skipped", "", "FAILED"),
    ("success", "cancelled", "", "CANCELLED"),
])
def test_report_final_status(deploy, health, rollback, expected):
    sys.path.insert(0, str(DEPLOY))
    from report import final_status

    assert final_status(deploy, health, rollback, False)[0] == expected


def test_cloud_run_source_dry_run(gha):
    resolve(gha, "acme-org/status-web", "main")
    p, out = gha(["bash", str(DEPLOY / "deploy-cloud-run-source.sh")])
    assert p.returncode == 0, p.stderr
    log = p.stderr
    assert "gcloud run deploy status-web --project acme-orders-prod --region us-central1 --platform managed --source ." in log
    assert "docker" not in log and "--image" not in log
    assert "--min-instances 1" in log and "update-traffic status-web" in log
    assert out["revision"] == "status-web-dryrun"


def test_report_record(gha):
    """report.py writes a complete deployment record (used for the e-mail and the artifact)."""
    resolve(gha, "acme-org/orders-api", "main")
    gha([sys.executable, str(DEPLOY / "health_gate.py")])
    p, out = gha([sys.executable, str(DEPLOY / "report.py"), "--phase", "finish"],
                 DEPLOY_OUTCOME="success", HEALTH_OUTCOME="success", NEW_REVISION="orders-api-00007-zz",
                 PREVIOUS_REVISION="orders-api-00006-yy", SERVICE_URL="https://orders.a.run.app", IMAGE="img:1")
    assert p.returncode == 0, p.stdout + p.stderr
    assert out["final_status"] == "SUCCEEDED"
    rec = json.loads((gha.tmp / "deployment-record.json").read_text())
    assert rec["status"] == "SUCCEEDED" and rec["revision"] == "orders-api-00007-zz"
    assert rec["health"]["status"] == "HEALTHY" and rec["workflow_url"].endswith("/actions/runs/4242")
