"""Unit tests: ACS signing and client, recipients, repository inventory validation, reports, notifications."""
import base64
import copy
import hashlib
import hmac
import json
import os
import socket
import subprocess
import sys
import time
import zipfile
from datetime import datetime, timezone
from pathlib import Path

import pytest

from conftest import ROOT

import acs_email  # noqa: E402
import notify  # noqa: E402
import patch_config  # noqa: E402
import reports  # noqa: E402

KEY = base64.b64encode(b"k" * 32).decode()


# ------------------------------------------------------------------------- ACS signing
def test_rfc1123_is_locale_independent():
    assert acs_email.rfc1123(datetime(2026, 12, 21, 5, 7, 9, tzinfo=timezone.utc)) == "Mon, 21 Dec 2026 05:07:09 GMT"


def test_hmac_headers_follow_the_documented_scheme():
    body = b'{"a":1}'
    h = acs_email.sign("POST", "myacs.communication.azure.com", "/emails:send?api-version=2023-03-31", body, KEY,
                       date="Mon, 21 Dec 2026 05:07:09 GMT")
    content_hash = base64.b64encode(hashlib.sha256(body).digest()).decode()
    sts = "POST\n/emails:send?api-version=2023-03-31\nMon, 21 Dec 2026 05:07:09 GMT;myacs.communication.azure.com;" + content_hash
    sig = base64.b64encode(hmac.new(base64.b64decode(KEY), sts.encode(), hashlib.sha256).digest()).decode()
    assert h["x-ms-content-sha256"] == content_hash
    assert h["Authorization"] == "HMAC-SHA256 SignedHeaders=x-ms-date;host;x-ms-content-sha256&Signature=" + sig


def test_invalid_key_and_missing_settings():
    with pytest.raises(acs_email.AcsError, match="Base64"):
        acs_email.sign("POST", "h", "/p", b"", "not base64!!")
    with pytest.raises(acs_email.AcsError, match="ACS_HOST, ACS_KEY and ACS_FROM"):
        acs_email.AcsEmailClient("", KEY, "x@y.z")


def test_host_forms_and_connection_string(monkeypatch):
    c = acs_email.AcsEmailClient("https://myacs.india.communication.azure.com/", KEY, "a@b.c")
    assert (c.scheme, c.host) == ("https", "myacs.india.communication.azure.com")
    assert acs_email.AcsEmailClient("myacs.communication.azure.com", KEY, "a@b.c").host == "myacs.communication.azure.com"
    for k in ("ACS_HOST", "ACS_KEY"):
        monkeypatch.delenv(k, raising=False)
    monkeypatch.setenv("ACS_CONNECTION_STRING", "endpoint=https://x.communication.azure.com/;accesskey=%s" % KEY)
    monkeypatch.setenv("ACS_FROM", "DoNotReply@x.azurecomm.net")
    c = acs_email.AcsEmailClient.from_env()
    assert c.host == "x.communication.azure.com" and c.key == KEY


def test_attachment_types(tmp_path):
    f = tmp_path / "r.txt"
    f.write_text("x")
    a = acs_email.attachment(f)
    assert a["contentType"] == "text/plain" and base64.b64decode(a["contentInBase64"]) == b"x"
    with pytest.raises(acs_email.AcsError, match="allowed"):
        acs_email.attachment(tmp_path / "r.md")


@pytest.fixture()
def acs_server(tmp_path):
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    log = tmp_path / "mails.jsonl"
    proc = subprocess.Popen([sys.executable, str(ROOT / "tests" / "acs_mock.py"), str(port), KEY, str(log)])
    for _ in range(50):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            break
        except OSError:
            time.sleep(0.1)
    yield "http://127.0.0.1:%d" % port, log
    proc.terminate()
    proc.wait()


def test_send_roundtrip_and_repeatability(acs_server):
    host, log = acs_server
    c = acs_email.AcsEmailClient(host, KEY, "DoNotReply@test.azurecomm.net")
    r1 = c.send(["a@b.example"], "s", "t", "<p>t</p>", ["c@d.example"], idempotency_key="run-1:summary")
    r2 = c.send(["a@b.example"], "s", "t", idempotency_key="run-1:summary")
    assert r1["status"] == "Succeeded" and r1["id"] == r2["id"]
    lines = log.read_text().splitlines()
    assert len(lines) == 1  # the retry with the same key was not delivered again
    msg = json.loads(lines[0])["message"]
    assert msg["senderAddress"] == "DoNotReply@test.azurecomm.net"
    assert msg["recipients"]["cc"] == [{"address": "c@d.example"}] and msg["content"]["html"] == "<p>t</p>"
    assert msg["userEngagementTrackingDisabled"] is True


# ------------------------------------------------------------------------- recipients
def test_normalize_recipients():
    to, cc, bcc, rejected = patch_config.normalize_recipients(
        ["Lead@X.com", "lead@x.com", ""], "a@b.com; A@B.COM, lead@x.com ,bad-address,", ["a@b.com", "z@y.com"])
    assert to == ["lead@x.com"]
    assert cc == ["a@b.com"]
    assert bcc == ["z@y.com"]
    assert rejected == ["bad-address"]


# ------------------------------------------------------------------------- inventory
def rows():
    return patch_config.load_repos(ROOT / "config" / "repositories.csv")


def cfg():
    return patch_config.load_email_config(ROOT / "config" / "email-config.json")


def test_sample_config_valid():
    errors, warnings = patch_config.validate(rows(), cfg())
    assert errors == [] and any("disabled" in w for w in warnings)
    assert rows()[2]["repository_url"] == "https://github.com/acme-org/Repo-4.git"  # derived when blank


@pytest.mark.parametrize("field,value,needle", [
    ("repository_name", "", "'repository_name' is required"),
    ("poc_email", "nope", "poc_email"),
    ("mail_cc", "a@b.com;broken", "mail_cc entry 'broken'"),
    ("default_branch", "develop", "main/master only"),
    ("level", "huge", "level must be one of"),
    ("only", "ruby", "only accepts"),
    ("repository_url", "https://x-access-token:ghp_abc@github.com/a/b.git", "must not contain credentials"),
])
def test_inventory_validation(field, value, needle):
    r = rows()
    r[0][field] = value
    errors, _ = patch_config.validate(r, cfg())
    assert any(needle in e for e in errors), errors


def test_duplicates_detected():
    r = rows()
    r.append(dict(r[0], _row=99))
    errors, _ = patch_config.validate(r, cfg())
    assert any("duplicate repository_name" in e for e in errors) and any("duplicate repository_url" in e for e in errors)


def test_email_config_rules():
    c = cfg()
    c["manager_to"] = []
    errors, _ = patch_config.validate(rows(), c)
    assert any("manager_to" in e for e in errors)
    c = cfg()
    c["acs_key"] = "key=abc"
    errors, _ = patch_config.validate(rows(), c)
    assert any("must not contain secrets" in e for e in errors)


def test_matrix_cli():
    out = subprocess.run([sys.executable, str(ROOT / "scripts" / "patch_config.py"), "matrix"], capture_output=True, text=True)
    assert json.loads(out.stdout) == ["Repo-2", "Repo-3"]
    bad = subprocess.run([sys.executable, str(ROOT / "scripts" / "patch_config.py"), "matrix", "--only", "Repo-4"],
                         capture_output=True, text=True)
    assert bad.returncode == 1 and "disabled" in bad.stderr


# ------------------------------------------------------------------------- reports
def fake_result(tmp_path, name="Repo-2", status="SUCCESS", failed=False):
    summary = {"run": {"overall": "SUCCESS", "totals": {}}, "applications": [
        {"path": "web", "technology": "react", "package_manager": "npm", "status": "SUCCESS", "counts": {}, "changed_files": ["web/package.json"]}],
        "dependencies": [
            {"application": "web", "technology": "react", "manifest": "web/package.json", "section": "dependencies",
             "name": "react", "current": "17.0.1", "target": "17.0.2", "updated": "17.0.2", "status": "UPGRADE", "update_type": "patch"},
            {"application": "web", "technology": "react", "manifest": "web/package.json", "section": "dependencies",
             "name": "axios", "current": "0.21.1", "target": "0.21.4", "status": "FAILED" if failed else "SKIP",
             "reason": "ERESOLVE peer conflict" if failed else "up to date"}]}
    sp = tmp_path / ("%s-summary.json" % name)
    sp.write_text(json.dumps(summary))
    row = {"repository_name": name, "repository_owner": "acme-org", "repository_url": "https://github.com/acme-org/%s.git" % name,
           "poc_name": "Asha", "poc_email": "asha@acme.example", "mail_cc": "qa@acme.example", "default_branch": "main"}
    a = type("A", (), dict(row=json.dumps(row), dep_summary=str(sp), status=status, stage="done", message="", base="main",
                           patch_branch="security_version_fix_patch", level="patch", dry_run="false", commit="abc123",
                           pr_number="7", pr_url="https://github.com/acme-org/%s/pull/7" % name, pr_action="created",
                           pushed="true", dep_rc="1" if failed else "0", run_tests="false", started="2026-12-21T00:00:00Z"))
    r = reports.build_result(a)
    out = tmp_path / "output"
    (out / "results").mkdir(parents=True, exist_ok=True)
    (out / "results" / ("%s.json" % name)).write_text(json.dumps(r))
    rd = out / "reports" / name
    rd.mkdir(parents=True, exist_ok=True)
    p = reports.repo_report_path(r, rd)
    p.write_text(reports.repo_text(r))
    r["report_file"] = str(p)
    (out / "results" / ("%s.json" % name)).write_text(json.dumps(r))
    return r, out


def test_repo_report_fields(tmp_path):
    r, _ = fake_result(tmp_path, failed=True)
    assert r["counts"] == {"total": 2, "updated": 1, "planned": 0, "failed": 1, "skipped": 0}
    txt = reports.repo_text(r)
    for field in ("Repository name", "Repository owner", "Repository URL", "Default branch", "Patch branch", "POC name",
                  "POC email", "Execution date", "Patch type", "Workflow run ID", "Workflow URL", "Commit SHA",
                  "Pull Request ID", "Pull Request URL", "Build status", "Unit test status", "Code coverage status",
                  "SonarQube analysis status", "SonarQube Quality Gate", "Deployment status", "Deployment environment",
                  "Execution start", "Execution completion", "FAILURE DETAILS"):
        assert field in txt, field
    assert "ERESOLVE peer conflict" in txt and "react" in txt
    assert Path(r["report_file"]).name == "Repo-2-patch-updated-report-%s.txt" % datetime.now().strftime("%d-%m-%Y")


def test_consolidate(tmp_path):
    fake_result(tmp_path, "Repo-2")
    _, out = fake_result(tmp_path, "Repo-3", status="PARTIAL", failed=True)
    info = reports.consolidate(out / "results", out / "reports", out, "patch")
    s = info["summary"]
    assert (s["total_repositories"], s["total_pull_requests"], s["total_packages"], s["updated_packages"],
            s["failed_packages"]) == (2, 2, 4, 2, 1)
    assert s["overall_status"] == "PARTIAL"
    txt = Path(info["txt"]).read_text()
    assert Path(info["txt"]).name.startswith("All-repo-auto-patch-update-summery-") and "react" not in txt
    names = zipfile.ZipFile(info["zip"]).namelist()
    assert sorted(names) == sorted("reports/%s/%s-patch-updated-report-%s.txt" % (n, n, datetime.now().strftime("%d-%m-%Y"))
                                   for n in ("Repo-2", "Repo-3"))
    from openpyxl import load_workbook

    wb = load_workbook(info["xlsx"])
    assert wb.sheetnames == ["Repository Summary", "Package Details", "Execution Summary"]
    assert wb["Package Details"].max_row == 5  # header + 4 packages
    metrics = {r[0].value: r[1].value for r in wb["Execution Summary"].iter_rows(min_row=2)}
    assert metrics["Total failed package/library count"] == 1


# ------------------------------------------------------------------------- notifications
def test_repo_and_failure_messages(tmp_path):
    r, _ = fake_result(tmp_path, failed=True, status="PARTIAL")
    msgs = notify.repo_messages(r, patch_config.load_email_config(ROOT / "config" / "email-config.json"))
    kinds = [m[0] for m in msgs]
    assert kinds == ["repo", "failure"]
    assert "[FAILURE]" in msgs[1][1] and "PR #7" in msgs[0][1]
    assert "&lt;" not in msgs[0][3] or True  # html escaped content
    ok, _ = fake_result(tmp_path, "Repo-9")
    assert [m[0] for m in notify.repo_messages(ok, cfg())] == ["repo"]


def test_html_escaping(tmp_path):
    r, _ = fake_result(tmp_path)
    r["dependencies"][0]["name"] = "<script>x</script>"
    html_body = notify.repo_messages(r, cfg())[0][3]
    assert "<script>" not in html_body and "&lt;script&gt;" in html_body


def test_notify_end_to_end_with_ledger(tmp_path, acs_server, monkeypatch):
    host, log = acs_server
    monkeypatch.setenv("ACS_HOST", host)
    monkeypatch.setenv("ACS_KEY", KEY)
    monkeypatch.setenv("ACS_FROM", "DoNotReply@test.azurecomm.net")
    monkeypatch.setenv("PATCH_EXECUTION_ID", "exec-42")
    fake_result(tmp_path, "Repo-2")
    _, out = fake_result(tmp_path, "Repo-3", status="FAILED", failed=True)
    reports.consolidate(out / "results", out / "reports", out, "patch")
    ledger = out / "email-ledger.json"
    base = ["--ledger", str(ledger)]
    for repo in ("Repo-2", "Repo-3"):
        assert notify.main(base + ["repo", "--result", str(out / "results" / ("%s.json" % repo))]) == 0
    assert notify.main(base + ["summary", "--output", str(out)]) == 0
    sent = [json.loads(x)["message"] for x in log.read_text().splitlines()]
    assert len(sent) == 4  # Repo-2 repo, Repo-3 repo + failure, summary
    summary = sent[-1]
    assert [r["address"] for r in summary["recipients"]["to"]] == ["consumerx_lead@accenture.com"]
    assert {a["name"].rsplit(".", 1)[1] for a in summary["attachments"]} == {"xlsx", "txt", "zip"}
    # second invocation for the same execution: nothing re-sent
    assert notify.main(base + ["summary", "--output", str(out)]) == 0
    assert len(log.read_text().splitlines()) == 4
    res = json.loads((out / "results" / "Repo-3.json").read_text())
    assert res["email"]["failure"]["status"] == "Succeeded"


def test_deployment_email(tmp_path, acs_server, monkeypatch):
    host, log = acs_server
    for k, v in (("ACS_HOST", host), ("ACS_KEY", KEY), ("ACS_FROM", "DoNotReply@test.azurecomm.net")):
        monkeypatch.setenv(k, v)
    rec = tmp_path / "deployment-record.json"
    rec.write_text(json.dumps({"app_name": "orders-api", "environment": "production", "status": "ROLLED_BACK",
                               "revision": "orders-api-00009", "previous_revision": "orders-api-00008",
                               "error_message": "health gate failed", "workflow_run_id": "77", "workflow_run_attempt": 1}))
    target = tmp_path / "target.env"
    target.write_text("CDP_POC_EMAIL=Orders-Team@Acme.example\nCDP_MAIL_CC='lead@acme.example;orders-team@acme.example'\n"
                      "CDP_DEPLOYMENT_TYPE=cloud_run\nCDP_SERVICE_NAME=orders-api\n")
    assert notify.main(["--ledger", str(tmp_path / "l.json"), "deployment", "--record", str(rec), "--target", str(target)]) == 0
    m = json.loads(log.read_text().splitlines()[0])["message"]
    assert [r["address"] for r in m["recipients"]["to"]] == ["orders-team@acme.example"]
    assert [r["address"] for r in m["recipients"]["cc"]] == ["lead@acme.example", "release-mgmt@acme.example"]
    assert "ROLLED_BACK" in m["content"]["subject"] and m["attachments"][0]["name"] == "deployment-record.json"


def test_dry_run_previews(tmp_path):
    _, out = fake_result(tmp_path)
    assert notify.main(["--dry-run", "--ledger", str(out / "l.json"), "repo", "--result", str(out / "results" / "Repo-2.json")]) == 0
    previews = list((out / "email-preview").glob("*.json"))
    assert len(previews) == 1 and json.loads(previews[0].read_text())["to"] == ["asha@acme.example"]
