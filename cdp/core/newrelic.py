"""New Relic NerdGraph / NRQL client and health evaluation.

Standard-library only (urllib) so it runs on a bare CI runner.

Health statuses
---------------
HEALTHY        telemetry inside every threshold
DEGRADED       response time above threshold or a WARNING alert is open
UNHEALTHY      error rate / availability out of bounds or a CRITICAL alert is open
NOT_REPORTING  entity not found, entity not reporting, or no transactions in the window
UNKNOWN        the New Relic API could not be queried
SKIPPED        no New Relic application configured for this target
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import time
import urllib.error
import urllib.request
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from typing import Any

ENDPOINTS = {
    "US": "https://api.newrelic.com/graphql",
    "EU": "https://api.eu.newrelic.com/graphql",
}
STATUSES = ("HEALTHY", "DEGRADED", "UNHEALTHY", "NOT_REPORTING", "UNKNOWN", "SKIPPED")
PASSING = {"strict": {"HEALTHY", "SKIPPED"}, "standard": {"HEALTHY", "DEGRADED", "SKIPPED"}}
_SAFE_NAME = re.compile(r"^[A-Za-z0-9 _.:()/\[\]-]{1,255}$")

HEALTH_QUERY = """
query CdpHealth($accountId: Int!, $search: String!, $nrql: Nrql!, $synthetics: Nrql!, $withSynthetics: Boolean!) {
  actor {
    entitySearch(query: $search) {
      results {
        entities {
          guid
          name
          reporting
          alertSeverity
          domain
          type
          ... on ApmApplicationEntityOutline {
            apmSummary { apdexScore errorRate responseTimeAverage throughput }
          }
        }
      }
    }
    account(id: $accountId) {
      telemetry: nrql(query: $nrql, timeout: 30) { results }
      synthetics: nrql(query: $synthetics, timeout: 30) @include(if: $withSynthetics) { results }
    }
  }
}
"""


class NewRelicError(Exception):
    pass


@dataclass
class HealthResult:
    status: str
    message: str
    app_name: str | None = None
    entity_guid: str | None = None
    reporting: bool | None = None
    alert_severity: str | None = None
    availability: float | None = None
    response_time_ms: float | None = None
    error_rate: float | None = None
    throughput: float | None = None
    apdex: float | None = None
    last_seen_at: str | None = None
    checked_at: str = field(default_factory=lambda: datetime.now(timezone.utc).isoformat())
    raw: dict[str, Any] | None = None

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def gate_passes(status: str, gate: str) -> bool:
    if gate == "off":
        return True
    return status in PASSING.get(gate, PASSING["standard"])


def _quote(value: str) -> str:
    if not _SAFE_NAME.match(value):
        raise NewRelicError(f"unsupported characters in New Relic name: {value!r}")
    return "'" + value.replace("\\", "\\\\").replace("'", "\\'") + "'"


def build_nrql(app_name: str, window_minutes: int) -> str:
    return (
        "SELECT count(*) AS throughput, average(duration) * 1000 AS avg_ms, "
        "percentage(count(*), WHERE error IS true) AS error_rate, latest(timestamp) AS last_seen "
        f"FROM Transaction WHERE appName = {_quote(app_name)} SINCE {int(window_minutes)} minutes ago"
    )


def build_synthetics_nrql(monitor: str, window_minutes: int) -> str:
    return (
        "SELECT percentage(count(*), WHERE result = 'SUCCESS') AS availability, count(*) AS checks "
        f"FROM SyntheticCheck WHERE monitorName = {_quote(monitor)} SINCE {int(window_minutes)} minutes ago"
    )


def _num(v: Any) -> float | None:
    try:
        return None if v is None else float(v)
    except (TypeError, ValueError):
        return None


def evaluate(
    *,
    app_name: str,
    entity: dict[str, Any] | None,
    telemetry: dict[str, Any] | None,
    synthetics: dict[str, Any] | None,
    thresholds: dict[str, Any],
    raw: dict[str, Any] | None = None,
) -> HealthResult:
    """Turn NerdGraph data into a HealthResult using the target's thresholds."""
    max_err = float(thresholds.get("max_error_rate", 5.0))
    max_ms = float(thresholds.get("max_response_ms", 2000.0))
    min_tp = float(thresholds.get("min_throughput", 1.0))
    min_av = float(thresholds.get("min_availability", 99.0))

    if not entity:
        return HealthResult("NOT_REPORTING", f"no APM application named '{app_name}' found in New Relic",
                            app_name=app_name, raw=raw)
    res = HealthResult("HEALTHY", "", app_name=app_name, entity_guid=entity.get("guid"),
                       reporting=entity.get("reporting"), alert_severity=entity.get("alertSeverity"), raw=raw)
    summary = entity.get("apmSummary") or {}
    res.apdex = _num(summary.get("apdexScore"))
    t = telemetry or {}
    res.throughput = _num(t.get("throughput"))
    res.response_time_ms = _num(t.get("avg_ms"))
    res.error_rate = _num(t.get("error_rate"))
    last_seen = t.get("last_seen")
    if last_seen:
        try:
            res.last_seen_at = datetime.fromtimestamp(float(last_seen) / 1000, timezone.utc).isoformat()
        except (TypeError, ValueError):
            res.last_seen_at = None
    if synthetics and synthetics.get("checks"):
        res.availability = _num(synthetics.get("availability"))
    elif res.error_rate is not None and (res.throughput or 0) > 0:
        res.availability = round(100.0 - res.error_rate, 3)  # derived from transactions

    problems: list[str] = []
    if entity.get("reporting") is False:
        res.status = "NOT_REPORTING"
        res.message = "entity exists but is not reporting data"
        return res
    if (res.throughput or 0) < min_tp:
        res.status = "NOT_REPORTING"
        res.message = f"throughput {res.throughput or 0:g} below minimum {min_tp:g} in the check window"
        return res

    status = "HEALTHY"
    if res.error_rate is not None and res.error_rate > max_err:
        status = "UNHEALTHY"
        problems.append(f"error rate {res.error_rate:.2f}% > {max_err:g}%")
    if res.availability is not None and res.availability < min_av:
        status = "UNHEALTHY"
        problems.append(f"availability {res.availability:.2f}% < {min_av:g}%")
    if res.response_time_ms is not None and res.response_time_ms > max_ms:
        if status == "HEALTHY":
            status = "DEGRADED"
        problems.append(f"response time {res.response_time_ms:.0f}ms > {max_ms:g}ms")
    sev = (entity.get("alertSeverity") or "").upper()
    if sev == "CRITICAL":
        status = "UNHEALTHY"
        problems.append("CRITICAL alert open")
    elif sev == "WARNING":
        if status == "HEALTHY":
            status = "DEGRADED"
        problems.append("WARNING alert open")
    res.status = status
    res.message = "; ".join(problems) if problems else "all health thresholds met"
    return res


class NewRelicClient:
    def __init__(
        self,
        api_key: str | None,
        region: str = "US",
        *,
        mock: bool = False,
        timeout: int = 40,
        window_minutes: int = 10,
    ) -> None:
        self.api_key = api_key
        self.endpoint = ENDPOINTS.get((region or "US").upper(), ENDPOINTS["US"])
        self.mock = mock
        self.timeout = timeout
        self.window_minutes = window_minutes

    @classmethod
    def from_env(cls) -> "NewRelicClient":
        return cls(
            os.environ.get("NEW_RELIC_API_KEY"),
            os.environ.get("NEW_RELIC_REGION", "US"),
            mock=os.environ.get("CDP_MOCK_MODE", "").lower() in ("1", "true", "yes"),
            window_minutes=int(os.environ.get("NEW_RELIC_WINDOW_MINUTES", "10")),
        )

    @property
    def configured(self) -> bool:
        return self.mock or bool(self.api_key)

    def graphql(self, query: str, variables: dict[str, Any]) -> dict[str, Any]:
        if not self.api_key:
            raise NewRelicError("NEW_RELIC_API_KEY is not set")
        body = json.dumps({"query": query, "variables": variables}).encode()
        req = urllib.request.Request(
            self.endpoint,
            data=body,
            method="POST",
            headers={"Content-Type": "application/json", "API-Key": self.api_key, "User-Agent": "cdp/1.0"},
        )
        last_exc: Exception | None = None
        for attempt in range(3):
            try:
                with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                    payload = json.loads(resp.read().decode())
                if payload.get("errors"):
                    msgs = "; ".join(e.get("message", str(e)) for e in payload["errors"])
                    raise NewRelicError(f"NerdGraph error: {msgs}")
                return payload.get("data") or {}
            except urllib.error.HTTPError as exc:
                last_exc = NewRelicError(f"NerdGraph HTTP {exc.code}")
                if exc.code in (401, 403):
                    raise last_exc from None
            except (urllib.error.URLError, TimeoutError) as exc:
                last_exc = NewRelicError(f"NerdGraph unreachable: {exc}")
            time.sleep(2 * (attempt + 1))
        raise last_exc or NewRelicError("NerdGraph request failed")

    def check(
        self,
        app_name: str | None,
        account_id: int | None,
        thresholds: dict[str, Any],
        synthetic_monitor: str | None = None,
    ) -> HealthResult:
        if not app_name:
            return HealthResult("SKIPPED", "no New Relic application configured")
        if self.mock:
            return self._mock_check(app_name, thresholds)
        if not self.api_key:
            return HealthResult("UNKNOWN", "NEW_RELIC_API_KEY is not configured", app_name=app_name)
        if not account_id:
            return HealthResult("UNKNOWN", "newrelic_account_id is not configured", app_name=app_name)
        try:
            variables = {
                "accountId": int(account_id),
                "search": f"domain = 'APM' AND type = 'APPLICATION' AND name = {_quote(app_name)}",
                "nrql": build_nrql(app_name, self.window_minutes),
                "synthetics": build_synthetics_nrql(synthetic_monitor or "none", max(self.window_minutes, 30)),
                "withSynthetics": bool(synthetic_monitor),
            }
            data = self.graphql(HEALTH_QUERY, variables)
        except NewRelicError as exc:
            return HealthResult("UNKNOWN", str(exc), app_name=app_name)
        actor = data.get("actor") or {}
        entities = (((actor.get("entitySearch") or {}).get("results") or {}).get("entities")) or []
        entity = next((e for e in entities if e.get("name") == app_name), None)
        account = actor.get("account") or {}
        telemetry = ((account.get("telemetry") or {}).get("results") or [None])[0]
        synthetics = ((account.get("synthetics") or {}).get("results") or [None])[0] if synthetic_monitor else None
        return evaluate(app_name=app_name, entity=entity, telemetry=telemetry, synthetics=synthetics,
                        thresholds=thresholds, raw={"entity": entity, "telemetry": telemetry, "synthetics": synthetics})

    # Deterministic fake data for local demos and tests (CDP_MOCK_MODE=true).
    def _mock_check(self, app_name: str, thresholds: dict[str, Any]) -> HealthResult:
        bucket = int(time.time() // 300)
        seed = int(hashlib.sha256(f"{app_name}:{bucket}".encode()).hexdigest()[:8], 16)
        lowered = app_name.lower()
        entity = {"guid": "MOCK-" + hashlib.md5(app_name.encode()).hexdigest()[:16], "name": app_name,
                  "reporting": True, "alertSeverity": "NOT_ALERTING", "apmSummary": {"apdexScore": 0.95}}
        telemetry = {"throughput": 200 + seed % 800, "avg_ms": 80 + seed % 300,
                     "error_rate": (seed % 8) / 100.0, "last_seen": time.time() * 1000}
        if "silent" in lowered or "notreporting" in lowered:
            entity["reporting"] = False
        elif "unhealthy" in lowered or "broken" in lowered:
            telemetry["error_rate"] = 12.5 + seed % 10
            entity["alertSeverity"] = "CRITICAL"
        elif "slow" in lowered:
            telemetry["avg_ms"] = float(thresholds.get("max_response_ms", 2000)) * 1.5
        return evaluate(app_name=app_name, entity=entity, telemetry=telemetry, synthetics=None,
                        thresholds=thresholds, raw={"mock": True})
