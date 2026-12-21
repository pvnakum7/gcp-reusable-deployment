#!/usr/bin/env python3
"""Build the deployment record (deployment-record.json, uploaded as a workflow artifact and used
for the deployment e-mail notification).

Usage:
  report.py --phase start
  report.py --phase finish   (reads step outcomes from the environment, see below)

Environment:
  CDP_TARGET_ENV, GITHUB_* (standard),
  DEPLOY_OUTCOME, HEALTH_OUTCOME, ROLLBACK_OUTCOME   success|failure|skipped|cancelled|''
  PREVIOUS_REVISION, NEW_REVISION, SERVICE_URL, IMAGE, HEALTH_FILE (default health.json)
  IS_ROLLBACK=true for the manual rollback workflow, ROLLBACK_FROM
"""
from __future__ import annotations

import argparse
import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from health_gate import load_env_file  # noqa: E402


def now() -> str:
    return datetime.now(timezone.utc).isoformat()


def final_status(deploy: str, health: str, rollback: str, is_rollback: bool) -> tuple[str, str | None]:
    if "cancelled" in (deploy, health, rollback):
        return "CANCELLED", "workflow was cancelled"
    if is_rollback:
        return ("SUCCEEDED", None) if deploy == "success" else ("FAILED", "rollback command failed")
    if deploy == "failure":
        if rollback == "success":
            return "ROLLED_BACK", "deployment failed; traffic restored to the previous revision"
        return "FAILED", "deployment step failed (see workflow logs)"
    if health == "failure":
        if rollback == "success":
            return "ROLLED_BACK", "post-deployment health gate failed; traffic restored to the previous revision"
        return "FAILED", "post-deployment health gate failed" + (" and rollback failed" if rollback == "failure" else "")
    if deploy == "success":
        return "SUCCEEDED", None
    return "FAILED", f"unexpected step outcomes deploy={deploy} health={health}"


def build(phase: str) -> dict:
    env = load_env_file(os.environ.get("CDP_TARGET_ENV", "target.env"))
    g = os.environ.get
    server, repo, run_id = g("GITHUB_SERVER_URL", "https://github.com"), g("GITHUB_REPOSITORY", ""), g("GITHUB_RUN_ID")
    is_rb = g("IS_ROLLBACK", "false") == "true"
    rec: dict = {
        "app_name": env["CDP_APP_NAME"],
        "environment": env["CDP_ENVIRONMENT"],
        "repository": repo,
        "commit_sha": g("GITHUB_SHA"),
        "branch": g("GITHUB_REF_NAME"),
        "triggered_by": g("GITHUB_ACTOR"),
        "workflow_run_id": run_id,
        "workflow_run_attempt": int(g("GITHUB_RUN_ATTEMPT", "1") or 1),
        "workflow_url": f"{server}/{repo}/actions/runs/{run_id}" if run_id else None,
        "is_rollback": is_rb,
        "details": {"deployment_type": env.get("CDP_DEPLOYMENT_TYPE"), "gcp_project_id": env.get("CDP_GCP_PROJECT_ID"),
                    "region": env.get("CDP_REGION"), "service_name": env.get("CDP_SERVICE_NAME"),
                    "workflow": g("GITHUB_WORKFLOW"), "event": g("GITHUB_EVENT_NAME")},
        "events": [],
    }
    if phase == "start":
        rec.update(status="IN_PROGRESS", started_at=now(),
                   events=[{"stage": "approval", "status": "SUCCEEDED", "message": f"environment {env.get('CDP_GITHUB_ENVIRONMENT')}"},
                           {"stage": "deploy", "status": "STARTED", "message": None}])
        return rec

    deploy, health, rollback = g("DEPLOY_OUTCOME", ""), g("HEALTH_OUTCOME", ""), g("ROLLBACK_OUTCOME", "")
    status, err = final_status(deploy, health, rollback, is_rb)
    rec.update(status=status, error_message=err, finished_at=now(),
               previous_revision=g("PREVIOUS_REVISION") or None, revision=g("NEW_REVISION") or None,
               service_url=g("SERVICE_URL") or None, version=g("IMAGE") or None,
               rolled_back=status == "ROLLED_BACK")
    if is_rb:
        rec["previous_revision"] = g("ROLLBACK_FROM") or None
    o2s = {"success": "SUCCEEDED", "failure": "FAILED", "skipped": "SKIPPED", "cancelled": "CANCELLED"}
    rec["events"].append({"stage": "rollback" if is_rb else "deploy", "status": o2s.get(deploy, "SKIPPED"),
                          "message": g("NEW_REVISION") or None})
    if not is_rb:
        rec["events"].append({"stage": "health_check", "status": o2s.get(health, "SKIPPED"),
                              "message": g("HEALTH_MESSAGE") or None})
        if rollback:
            rec["events"].append({"stage": "rollback", "status": o2s.get(rollback, "SKIPPED"),
                                  "message": f"traffic -> {g('PREVIOUS_REVISION')}" if rollback == "success" else None})
    hf = Path(g("HEALTH_FILE", "health.json"))
    if hf.exists():
        try:
            h = json.loads(hf.read_text(encoding="utf-8")).get("result") or {}
            allowed = {"status", "message", "entity_guid", "reporting", "alert_severity", "availability",
                       "response_time_ms", "error_rate", "throughput", "apdex", "last_seen_at", "checked_at"}
            rec["health"] = {k: v for k, v in h.items() if k in allowed}
            rec["health_status"] = h.get("status")
        except (ValueError, OSError):
            pass
    return rec


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--phase", choices=["start", "finish"], required=True)
    p.add_argument("--output", default="deployment-record.json")
    a = p.parse_args()
    rec = build(a.phase)
    Path(a.output).write_text(json.dumps(rec, indent=2), encoding="utf-8")
    print(json.dumps({k: rec.get(k) for k in ("app_name", "environment", "status", "revision", "error_message")}))
    if a.phase == "finish" and os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as fh:
            fh.write(f"final_status={rec['status']}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
