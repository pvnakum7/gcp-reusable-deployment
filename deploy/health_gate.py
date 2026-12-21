#!/usr/bin/env python3
"""Post-deployment verification: optional HTTP smoke test + New Relic health gate.

Environment:
  CDP_TARGET_ENV        target.env from resolve_target.py
  SERVICE_URL           deployed URL (from the deploy step)
  ID_TOKEN              optional identity token for private services (smoke test)
  NEW_RELIC_API_KEY     NerdGraph user key (NRAK-...)
  NEW_RELIC_REGION      US (default) | EU
  CDP_HEALTH_ATTEMPTS   number of New Relic checks before giving up (default 5)
  CDP_HEALTH_INTERVAL   seconds between attempts (default 30)
  CDP_MOCK_MODE         true = simulated New Relic data
  CDP_DRY_RUN           true = no waiting, no network
Writes health.json and $GITHUB_OUTPUT: health_status, health_passed, health_message.
Exit code 1 when the gate fails.
"""
from __future__ import annotations

import json
import os
import shlex
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from cdp.core.newrelic import HealthResult, NewRelicClient, gate_passes  # noqa: E402


def load_env_file(path: str) -> dict[str, str]:
    out = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        parts = shlex.split(v)
        out[k] = parts[0] if parts else ""
    return out


def out(key: str, value: str) -> None:
    value = str(value).replace("\n", " ")
    if os.environ.get("GITHUB_OUTPUT"):
        with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as fh:
            fh.write(f"{key}={value}\n")
    print(f"[cdp] output {key}={value}")


def smoke(url: str, path: str, token: str | None, attempts: int = 6) -> tuple[bool, str]:
    full = url.rstrip("/") + path
    headers = {"User-Agent": "cdp-smoke/1.0"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    last = ""
    for i in range(attempts):
        try:
            with urllib.request.urlopen(urllib.request.Request(full, headers=headers), timeout=20) as r:
                if 200 <= r.status < 400:
                    return True, f"GET {path} -> {r.status}"
                last = f"GET {path} -> {r.status}"
        except urllib.error.HTTPError as exc:
            last = f"GET {path} -> HTTP {exc.code}"
            if exc.code in (401, 403) and not token:
                last += " (private service: grant roles/run.invoker to the deployer and pass an ID token)"
        except (urllib.error.URLError, TimeoutError) as exc:
            last = f"GET {path} failed: {exc}"
        time.sleep(5 * (i + 1))
    return False, last


def main() -> int:
    env = load_env_file(os.environ.get("CDP_TARGET_ENV", "target.env"))
    dry = os.environ.get("CDP_DRY_RUN", "false") == "true"
    url = os.environ.get("SERVICE_URL", "")
    gate = env.get("CDP_HEALTH_GATE", "standard")
    thresholds = {
        "gate": gate,
        "max_error_rate": float(env.get("CDP_HEALTH_MAX_ERROR_RATE") or 5),
        "max_response_ms": float(env.get("CDP_HEALTH_MAX_RESPONSE_MS") or 2000),
        "min_throughput": float(env.get("CDP_HEALTH_MIN_THROUGHPUT") or 1),
        "min_availability": float(env.get("CDP_HEALTH_MIN_AVAILABILITY") or 99),
    }
    wait = 0 if dry else int(env.get("CDP_HEALTH_WAIT_SECONDS") or 120)
    attempts = max(1, int(os.environ.get("CDP_HEALTH_ATTEMPTS", "5")))
    interval = 0 if dry else int(os.environ.get("CDP_HEALTH_INTERVAL", "30"))
    record: dict = {"gate": gate, "thresholds": thresholds, "smoke": None, "checks": []}

    smoke_path = env.get("CDP_SMOKE_PATH")
    if smoke_path and url and not dry:
        ok, msg = smoke(url, smoke_path, os.environ.get("ID_TOKEN") or None)
        record["smoke"] = {"ok": ok, "message": msg}
        print(f"[cdp] smoke test: {msg}")
        if not ok and gate != "off":
            res = HealthResult("UNHEALTHY", f"smoke test failed: {msg}", app_name=env.get("CDP_NEWRELIC_APP_NAME"))
            return finish(record, res, False)

    client = NewRelicClient(os.environ.get("NEW_RELIC_API_KEY") or None, os.environ.get("NEW_RELIC_REGION", "US"),
                            mock=os.environ.get("CDP_MOCK_MODE", "").lower() == "true" or dry,
                            window_minutes=int(os.environ.get("NEW_RELIC_WINDOW_MINUTES", "5")))
    app = env.get("CDP_NEWRELIC_APP_NAME") or None
    if gate == "off" or not app:
        res = HealthResult("SKIPPED", "health gate off" if gate == "off" else "no newrelic_app_name configured",
                           app_name=app)
        return finish(record, res, True)
    if not client.configured:
        res = HealthResult("UNKNOWN", "NEW_RELIC_API_KEY secret is not available to this job", app_name=app)
        return finish(record, res, False)

    if wait:
        print(f"[cdp] waiting {wait}s for New Relic telemetry from the new revision")
        time.sleep(wait)
    acct = env.get("CDP_NEWRELIC_ACCOUNT_ID")
    res = None
    for i in range(1, attempts + 1):
        res = client.check(app, int(acct) if acct else None, thresholds, env.get("CDP_NEWRELIC_SYNTHETIC_MONITOR") or None)
        record["checks"].append(res.to_dict() | {"raw": None})
        print(f"[cdp] health attempt {i}/{attempts}: {res.status} - {res.message}")
        if gate_passes(res.status, gate):
            return finish(record, res, True)
        if i < attempts:
            time.sleep(interval)
    return finish(record, res, False)


def finish(record: dict, res: HealthResult, passed: bool) -> int:
    record["result"] = res.to_dict() | {"raw": None}
    record["passed"] = passed
    Path("health.json").write_text(json.dumps(record, indent=2), encoding="utf-8")
    out("health_status", res.status)
    out("health_passed", "true" if passed else "false")
    out("health_message", res.message[:500])
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as fh:
            fh.write(f"### Post-deployment health: {res.status} ({'passed' if passed else 'FAILED'})\n\n{res.message}\n\n"
                     f"| Error rate % | Avg ms | Throughput | Availability % |\n|---|---|---|---|\n"
                     f"| {res.error_rate} | {res.response_time_ms} | {res.throughput} | {res.availability} |\n\n")
    if not passed:
        print(f"::error title=Health gate failed::{res.status}: {res.message}")
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
