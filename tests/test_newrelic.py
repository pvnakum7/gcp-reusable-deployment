import io
import json

import pytest

from cdp.core import newrelic as nr

T = {"max_error_rate": 5, "max_response_ms": 1000, "min_throughput": 1, "min_availability": 99}
ENTITY = {"guid": "G1", "name": "app", "reporting": True, "alertSeverity": "NOT_ALERTING", "apmSummary": {"apdexScore": 0.9}}


def ev(entity=ENTITY, telemetry=None, synthetics=None):
    tel = {"throughput": 100, "avg_ms": 200, "error_rate": 0.5, "last_seen": 1766000000000}
    tel.update(telemetry or {})
    return nr.evaluate(app_name="app", entity=entity, telemetry=tel, synthetics=synthetics, thresholds=T)


def test_healthy():
    r = ev()
    assert r.status == "HEALTHY" and r.availability == 99.5 and r.apdex == 0.9 and r.last_seen_at


def test_not_found_and_not_reporting():
    assert ev(entity=None).status == "NOT_REPORTING"
    assert ev(entity={**ENTITY, "reporting": False}).status == "NOT_REPORTING"
    assert ev(telemetry={"throughput": 0}).status == "NOT_REPORTING"


def test_unhealthy_and_degraded():
    assert ev(telemetry={"error_rate": 7}).status == "UNHEALTHY"
    assert ev(telemetry={"avg_ms": 1500}).status == "DEGRADED"
    assert ev(entity={**ENTITY, "alertSeverity": "CRITICAL"}).status == "UNHEALTHY"
    assert ev(entity={**ENTITY, "alertSeverity": "WARNING"}).status == "DEGRADED"
    assert ev(synthetics={"availability": 90, "checks": 10}).status == "UNHEALTHY"


def test_gate():
    assert nr.gate_passes("DEGRADED", "standard")
    assert not nr.gate_passes("DEGRADED", "strict")
    assert not nr.gate_passes("NOT_REPORTING", "standard")
    assert nr.gate_passes("UNHEALTHY", "off")
    assert nr.gate_passes("SKIPPED", "strict")


def test_nrql_injection_rejected():
    assert "appName = 'my-app (prod)'" in nr.build_nrql("my-app (prod)", 10)
    with pytest.raises(nr.NewRelicError):
        nr.build_nrql("x' OR 1=1 --;", 10)


def test_skipped_and_unconfigured():
    c = nr.NewRelicClient(None)
    assert c.check(None, None, T).status == "SKIPPED"
    assert c.check("app", 1, T).status == "UNKNOWN"


def test_client_parses_nerdgraph_response(monkeypatch):
    captured = {}
    payload = {"data": {"actor": {
        "entitySearch": {"results": {"entities": [
            {"guid": "OTHER", "name": "app-other", "reporting": True},
            {"guid": "G9", "name": "orders-api-prod", "reporting": True, "alertSeverity": "NOT_ALERTING",
             "apmSummary": {"apdexScore": 0.97, "errorRate": 0.001}}]}},
        "account": {"telemetry": {"results": [{"throughput": 420, "avg_ms": 88.5, "error_rate": 0.2,
                                               "last_seen": 1766000000000}]},
                    "synthetics": {"results": [{"availability": 100.0, "checks": 6}]}}}}}

    class Resp(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    def fake_urlopen(req, timeout):
        captured["url"] = req.full_url
        captured["headers"] = dict(req.headers)
        captured["body"] = json.loads(req.data)
        return Resp(json.dumps(payload).encode())

    monkeypatch.setattr(nr.urllib.request, "urlopen", fake_urlopen)
    c = nr.NewRelicClient("NRAK-TEST", "EU")
    r = c.check("orders-api-prod", 1234567, T, synthetic_monitor="orders-ping")
    assert captured["url"] == "https://api.eu.newrelic.com/graphql"
    assert captured["headers"]["Api-key"] == "NRAK-TEST"
    v = captured["body"]["variables"]
    assert v["accountId"] == 1234567 and v["withSynthetics"] is True
    assert "FROM Transaction WHERE appName = 'orders-api-prod'" in v["nrql"]
    assert "FROM SyntheticCheck WHERE monitorName = 'orders-ping'" in v["synthetics"]
    assert r.status == "HEALTHY" and r.entity_guid == "G9" and r.availability == 100.0 and r.throughput == 420


def test_client_graphql_errors(monkeypatch):
    class Resp(io.BytesIO):
        def __enter__(self):
            return self

        def __exit__(self, *a):
            return False

    monkeypatch.setattr(nr.urllib.request, "urlopen",
                        lambda req, timeout: Resp(json.dumps({"errors": [{"message": "Invalid API key"}]}).encode()))
    monkeypatch.setattr(nr.time, "sleep", lambda s: None)
    r = nr.NewRelicClient("bad").check("app", 1, T)
    assert r.status == "UNKNOWN" and "Invalid API key" in r.message


def test_mock_mode_keywords():
    c = nr.NewRelicClient(None, mock=True)
    assert c.check("svc-broken", 1, T).status == "UNHEALTHY"
    assert c.check("svc-silent", 1, T).status == "NOT_REPORTING"
    assert c.check("svc-slow", 1, T).status == "DEGRADED"
    assert c.check("svc", 1, T).status == "HEALTHY"
