#!/usr/bin/env python3
"""E-mail notifications through Azure Communication Services (see acs_email.py for ACS_* settings).

  notify.py repo       --result output/results/Repo-2.json          # POC (To) + Mail_CC, repo TXT attached
                                                                     # + a separate FAILURE e-mail when something failed
  notify.py summary    --output output                               # manager_to (To) + all_mail_cc (CC):
                                                                     # Excel + consolidated TXT + ZIP attached
  notify.py deployment --record deployment-record.json --target target.env [--health health.json]

Common options:
  --email-config config/email-config.json   recipients and switches
  --ledger output/email-ledger.json         sent-message ledger: the same notification for the same execution
                                            is never sent twice (workflow re-runs, retries)
  --dry-run                                 build the messages and write previews only (output/email-preview/)

Recipients are lowercased, de-duplicated, invalid/empty ones dropped, and To addresses removed from CC.
Exit code is 0 unless --require is given and a message could not be sent (notifications never break a
pipeline by default); the delivery status is recorded in the result file and the ledger.
"""
from __future__ import annotations

import argparse
import html
import json
import os
import shlex
import sys
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

from acs_email import AcsEmailClient, AcsError, attachment  # noqa: E402
from patch_config import EMAIL_JSON, load_email_config, normalize_recipients  # noqa: E402

OK_SENT = {"Succeeded", "Running", "NotStarted"}


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def jload(p, default=None):
    try:
        return json.loads(Path(p).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def execution_id() -> str:
    """Stable per pipeline execution (shared by re-runs of the same workflow run)."""
    return os.environ.get("PATCH_EXECUTION_ID") or os.environ.get("GITHUB_RUN_ID") or datetime.now().strftime("local-%Y%m%d")


class Notifier:
    def __init__(self, cfg: dict, ledger_path: Path | None, dry_run: bool, preview_dir: Path):
        self.cfg = cfg
        self.ledger_path = ledger_path
        self.ledger = jload(ledger_path, {}) if ledger_path else {}
        self.dry_run = dry_run
        self.preview_dir = preview_dir
        self.client = None
        if not dry_run:
            try:
                self.client = AcsEmailClient.from_env()
            except AcsError as exc:
                self.config_error = str(exc)
        self.config_error = getattr(self, "config_error", None)

    def _save_ledger(self):
        if self.ledger_path:
            self.ledger_path.parent.mkdir(parents=True, exist_ok=True)
            self.ledger_path.write_text(json.dumps(self.ledger, indent=2), encoding="utf-8")

    def send(self, key: str, to, cc, subject: str, text: str, html_body: str, files=()) -> dict:
        to, cc, _, rejected = normalize_recipients(to, cc)
        rec = {"key": key, "to": to, "cc": cc, "subject": subject, "rejected_addresses": rejected,
               "attachments": [Path(f).name for f in files if f and Path(f).exists()], "at": now_utc()}
        if not to:
            rec.update(status="NO_RECIPIENTS", error="no valid To address")
            print("[email] %s: no valid recipients - not sent" % key, file=sys.stderr)
            return rec
        prev = self.ledger.get(key)
        if prev and prev.get("status") in OK_SENT:
            rec.update(status="DUPLICATE_SKIPPED", message_id=prev.get("message_id"), first_sent=prev.get("at"))
            print("[email] %s: already sent at %s - skipped (no duplicates)" % (key, prev.get("at")), file=sys.stderr)
            return rec
        if self.dry_run or self.client is None:
            self.preview_dir.mkdir(parents=True, exist_ok=True)
            prev_file = self.preview_dir / ("%s.json" % key.replace(":", "_").replace("/", "_"))
            prev_file.write_text(json.dumps(dict(rec, text=text, html=html_body), indent=2), encoding="utf-8")
            rec.update(status="PREVIEW" if self.dry_run else "NOT_CONFIGURED", preview=str(prev_file),
                       error=None if self.dry_run else self.config_error)
            print("[email] %s: %s -> %s (%s)" % (key, rec["status"], ", ".join(to), prev_file), file=sys.stderr)
            return rec
        try:
            atts = [attachment(f) for f in files if f and Path(f).exists()]
            res = self.client.send(to, subject, text, html_body, cc, attachments=atts,
                                   reply_to=self.cfg.get("reply_to") or None, idempotency_key=key)
            rec.update(status=res["status"], message_id=res["id"], error=res.get("error"),
                       dropped_attachments=res.get("dropped_attachments") or [])
        except AcsError as exc:
            rec.update(status="FAILED", error=str(exc))
        print("[email] %s: %s -> %s%s" % (key, rec["status"], ", ".join(to + cc), (" (%s)" % rec["error"]) if rec.get("error") else ""),
              file=sys.stderr)
        self.ledger[key] = {k: rec.get(k) for k in ("status", "message_id", "at", "to", "cc", "subject")}
        self._save_ledger()
        return rec


# ------------------------------------------------------------------------------ message bodies
def kv_html(rows) -> str:
    cells = "".join("<tr><td style='padding:4px 12px 4px 0;color:#555'>%s</td><td style='padding:4px 0'><b>%s</b></td></tr>"
                    % (html.escape(k), v if str(v).startswith("<a ") else html.escape(str(v if v not in (None, "") else "-")))
                    for k, v in rows)
    return "<table style='border-collapse:collapse;font-family:Segoe UI,Arial,sans-serif;font-size:14px'>%s</table>" % cells


def link(url) -> str:
    return "<a href='%s'>%s</a>" % (html.escape(url, quote=True), html.escape(url)) if url else "-"


def dep_table_html(deps) -> str:
    if not deps:
        return ""
    head = "".join("<th style='text-align:left;padding:4px 8px;background:#1f3a5f;color:#fff'>%s</th>" % h
                   for h in ("Application", "Package", "Old", "New", "Status", "Detail"))
    rows = "".join("<tr>%s</tr>" % "".join("<td style='padding:3px 8px;border-bottom:1px solid #ddd'>%s</td>" % html.escape(str(x or ""))
                                          for x in (d["application"], d["name"], d["old_version"],
                                                    d.get("new_version") if d["status"] != "SKIP" else "", d["status"],
                                                    d.get("detail") if d["status"] == "FAILED" else ""))
                   for d in deps)
    return "<table style='border-collapse:collapse;font-family:Segoe UI,Arial,sans-serif;font-size:13px'><tr>%s</tr>%s</table>" % (head, rows)


def wrap(title, body) -> str:
    return ("<div style='font-family:Segoe UI,Arial,sans-serif;font-size:14px;color:#222'><h2 style='margin:0 0 12px'>%s</h2>%s"
            "<p style='color:#888;font-size:12px;margin-top:24px'>Sent automatically by the central patch pipeline.</p></div>"
            % (html.escape(title), body))


def repo_messages(r: dict, cfg: dict):
    c = r["counts"]
    prefix = cfg["subject_prefix"]
    name = r["repository_name"]
    pr = r.get("pr_url")
    changed = c["updated"] or c.get("planned", 0)
    summary_rows = [
        ("Repository", name), ("Execution status", r["status"]), ("Patch type", r.get("patch_type")),
        ("Branch", "%s -> %s" % (r.get("patch_branch"), r.get("default_branch"))),
        ("Dependencies", "%d total, %d updated%s, %d failed, %d skipped" % (
            c["total"], c["updated"], (", %d planned" % c["planned"]) if c.get("planned") else "", c["failed"], c["skipped"])),
        ("Pull Request", link(pr) if pr else "-"), ("Pull Request ID", r.get("pr_number") or "-"),
        ("Build status", r.get("build_status")), ("SonarQube status", r.get("sonarqube_status")),
        ("Deployment status", r.get("deployment_status")), ("Workflow", link(r.get("workflow_url")) if r.get("workflow_url") else "local run"),
    ]
    text_rows = "\n".join("%-18s %s" % (k + ":", v.split("'>")[-1].replace("</a>", "") if isinstance(v, str) and v.startswith("<a ") else v)
                          for k, v in summary_rows)
    failures = r.get("failure_details") or []
    changes = [d for d in r.get("dependencies") or [] if d["status"] in ("UPGRADE", "PLANNED", "FAILED")]
    text = "Hello %s,\n\nThe automated dependency patch for %s finished.\n\n%s\n" % (r.get("poc_name") or "team", name, text_rows)
    if r.get("message"):
        text += "\n%s\n" % r["message"]
    if failures:
        text += "\nFailures:\n" + "\n".join("  - " + f for f in failures) + "\n"
    text += "\nAction: review and merge the pull request after its checks pass.\n" if pr else ""
    text += "\nThe full report is attached.\n"
    body = kv_html(summary_rows)
    if r.get("message"):
        body += "<p>%s</p>" % html.escape(r["message"])
    if changes:
        body += "<h3>Changes</h3>" + dep_table_html(changes)
    if failures:
        body += "<h3 style='color:#b91c1c'>Failures</h3><ul>%s</ul>" % "".join("<li>%s</li>" % html.escape(f) for f in failures)
    subject = "%s %s: %s - %d updated, %d failed%s" % (prefix, name, r["status"], changed, c["failed"],
                                                       (" (PR #%s)" % r["pr_number"]) if r.get("pr_number") else "")
    msgs = [("repo", subject, text, wrap("Dependency patch: %s" % name, body))]
    failed = r["status"] in ("FAILED", "ERROR", "PARTIAL") or c["failed"] > 0
    if failed and cfg.get("send_failure_emails", True):
        ftext = ("FAILURE NOTIFICATION\n\nRepository: %s\nStatus: %s\nStage: %s\n\nWhat failed:\n%s\n\n"
                 "Nothing that failed was merged or deployed. Fix the cause (or exclude the dependency in "
                 "config/repositories.csv) and re-run the pipeline; re-runs are safe.\n%s"
                 % (name, r["status"], r.get("stage"), "\n".join("  - " + f for f in failures) or "  - see report",
                    ("Workflow: %s\n" % r["workflow_url"]) if r.get("workflow_url") else ""))
        fbody = kv_html([("Repository", name), ("Status", r["status"]), ("Stage", r.get("stage")),
                         ("Workflow", link(r.get("workflow_url")) if r.get("workflow_url") else "local run")])
        fbody += "<ul>%s</ul><p>Nothing that failed was merged or deployed. Re-runs are safe.</p>" % "".join(
            "<li>%s</li>" % html.escape(f) for f in failures or ["see the attached report"])
        msgs.append(("failure", "%s[FAILURE] %s: %s at %s" % (prefix, name, r["status"], r.get("stage")), ftext,
                     wrap("Patch failure: %s" % name, fbody)))
    return msgs


# ------------------------------------------------------------------------------ commands
def cmd_repo(a, n: Notifier) -> int:
    r = jload(a.result)
    if not r:
        print("result file not found: %s" % a.result, file=sys.stderr)
        return 1
    cfg = n.cfg
    if not cfg.get("send_repository_emails", True):
        print("[email] repository e-mails disabled in email-config.json", file=sys.stderr)
        return 0
    statuses = {}
    rc = 0
    report = r.get("report_file")
    for kind, subject, text, body in repo_messages(r, cfg):
        key = "%s:%s:%s" % (execution_id(), r["repository_name"], kind)
        rec = n.send(key, [r.get("poc_email")], [r.get("mail_cc")], subject, text, body, [report] if report else [])
        statuses[kind] = rec
        if rec["status"] not in OK_SENT | {"PREVIEW", "DUPLICATE_SKIPPED"}:
            rc = 1
    r.setdefault("email", {}).update(statuses)
    Path(a.result).write_text(json.dumps(r, indent=2), encoding="utf-8")
    return rc if a.require else 0


def cmd_summary(a, n: Notifier) -> int:
    base = Path(a.output)
    data = jload(base / "artifacts" / "execution-results.json")
    if not data:
        print("run 'reports.py consolidate' first (execution-results.json missing)", file=sys.stderr)
        return 1
    cfg, s = n.cfg, data["summary"]
    if not cfg.get("send_summary_email", True):
        return 0
    repos = data["repositories"]
    rows = [("Execution date", s["execution_date"]), ("Patch type", s["patch_type"] + (" (dry run)" if s.get("dry_run") else "")),
            ("Overall execution status", s["overall_status"]), ("Total repositories", s["total_repositories"]),
            ("Successful / partial / failed", "%d / %d / %d" % (s["successful_repositories"], s["partial_repositories"], s["failed_repositories"])),
            ("Total Pull Requests", s["total_pull_requests"]), ("Total packages/libraries", s["total_packages"]),
            ("Successfully updated packages", s["updated_packages"]), ("Failed packages", s["failed_packages"]),
            ("Skipped packages", s["skipped_packages"])]
    text = "Hello,\n\nConsolidated dependency patch summary:\n\n" + "\n".join("%-32s %s" % (k + ":", v) for k, v in rows)
    text += "\n\nRepositories:\n" + "\n".join("  %-30s %-12s updated=%-4s failed=%-4s %s" % (
        r["repository_name"], r["status"], r["counts"]["updated"], r["counts"]["failed"], r.get("pr_url") or "")
        for r in repos)
    text += "\n\nAttached: consolidated Excel report, consolidated TXT summary, ZIP of all repository reports.\n"
    repo_rows = "".join("<tr>%s</tr>" % "".join("<td style='padding:3px 8px;border-bottom:1px solid #ddd'>%s</td>" % v for v in (
        html.escape(r["repository_name"]), html.escape(r["status"]), r["counts"]["updated"], r["counts"]["failed"],
        link(r.get("pr_url")) if r.get("pr_url") else "-")) for r in repos)
    body = kv_html(rows) + ("<h3>Repositories</h3><table style='border-collapse:collapse;font-size:13px'><tr>%s</tr>%s</table>" % (
        "".join("<th style='text-align:left;padding:4px 8px;background:#1f3a5f;color:#fff'>%s</th>" % h
                for h in ("Repository", "Status", "Updated", "Failed", "Pull Request")), repo_rows))
    summary_dir = base / "summary"
    files = [summary_dir / "summary-patch-version-update-report.xlsx",
             summary_dir / ("All-repo-auto-patch-update-summery-%s.txt" % s["execution_date"]),
             base / "artifacts" / "repository-reports.zip"]
    subject = "%s Consolidated patch summary %s - %s (%d repos, %d updated, %d failed)" % (
        cfg["subject_prefix"], s["execution_date"], s["overall_status"], s["total_repositories"], s["updated_packages"],
        s["failed_packages"])
    rec = n.send("%s:summary" % execution_id(), cfg.get("manager_to"), cfg.get("all_mail_cc"), subject, text,
                 wrap("Consolidated dependency patch summary", body), [str(f) for f in files])
    data["summary"]["email"] = rec
    (base / "artifacts" / "execution-results.json").write_text(json.dumps(data, indent=2), encoding="utf-8")
    ok = rec["status"] in OK_SENT | {"PREVIEW", "DUPLICATE_SKIPPED"}
    return 0 if ok or not a.require else 1


def load_env_file(path) -> dict:
    out = {}
    for line in Path(path).read_text(encoding="utf-8").splitlines():
        if "=" in line and not line.startswith("#"):
            k, v = line.split("=", 1)
            parts = shlex.split(v)
            out[k] = parts[0] if parts else ""
    return out


def cmd_deployment(a, n: Notifier) -> int:
    rec = jload(a.record)
    if not rec:
        print("deployment record not found: %s" % a.record, file=sys.stderr)
        return 1
    t = load_env_file(a.target)
    cfg = n.cfg
    if not cfg.get("send_deployment_emails", True):
        return 0
    health = (jload(a.health) or {}).get("result") if a.health else None
    status = rec.get("status", "UNKNOWN")
    app = "%s (%s)" % (rec.get("app_name"), rec.get("environment"))
    rows = [("Application", app), ("Status", status), ("Type", t.get("CDP_DEPLOYMENT_TYPE")),
            ("Project / region", "%s / %s" % (t.get("CDP_GCP_PROJECT_ID"), t.get("CDP_REGION"))),
            ("Service", t.get("CDP_SERVICE_NAME")), ("New revision", rec.get("revision")),
            ("Previous revision", rec.get("previous_revision")), ("Service URL", link(rec.get("service_url")) if rec.get("service_url") else "-"),
            ("Commit", (rec.get("commit_sha") or "")[:12]), ("Branch", rec.get("branch")), ("Triggered by", rec.get("triggered_by")),
            ("Health check", ("%s - %s" % (health.get("status"), health.get("message"))) if health else "-"),
            ("Workflow", link(rec.get("workflow_url")) if rec.get("workflow_url") else "-")]
    text = "Deployment %s: %s\n\n" % (status, app) + "\n".join(
        "%-18s %s" % (k + ":", rec.get("service_url") if k == "Service URL" else (rec.get("workflow_url") if k == "Workflow" else v))
        for k, v in rows)
    if rec.get("error_message"):
        text += "\n\nError: %s\n" % rec["error_message"]
    body = kv_html(rows) + ("<p style='color:#b91c1c'><b>Error:</b> %s</p>" % html.escape(rec["error_message"])
                            if rec.get("error_message") else "")
    subject = "[Deploy] %s %s: %s%s" % (rec.get("app_name"), rec.get("environment"), status,
                                        (" - " + rec.get("revision")) if rec.get("revision") else "")
    key = "deploy:%s:%s:%s:%s" % (rec.get("workflow_run_id") or execution_id(), rec.get("workflow_run_attempt") or 1,
                                  rec.get("app_name"), rec.get("environment"))
    files = [f for f in (a.record, a.health) if f and Path(f).exists()]
    res = n.send(key, [t.get("CDP_POC_EMAIL")], [t.get("CDP_MAIL_CC"), cfg.get("deployment_cc")], subject, text,
                 wrap("Deployment %s" % status, body), files)
    return 0 if res["status"] in OK_SENT | {"PREVIEW", "DUPLICATE_SKIPPED"} or not a.require else 1


def main(argv=None) -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--email-config", default=str(EMAIL_JSON))
    p.add_argument("--ledger", default="")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--require", action="store_true", help="exit 1 when a message could not be sent")
    p.add_argument("--preview-dir", default="")
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("repo")
    r.add_argument("--result", required=True)
    s = sub.add_parser("summary")
    s.add_argument("--output", default="output")
    d = sub.add_parser("deployment")
    d.add_argument("--record", required=True)
    d.add_argument("--target", required=True)
    d.add_argument("--health", default="")
    a = p.parse_args(argv)
    cfg = load_email_config(Path(a.email_config))
    out_base = Path(getattr(a, "output", None) or (Path(a.result).parent.parent if a.cmd == "repo" else "."))
    ledger = Path(a.ledger) if a.ledger else out_base / "email-ledger.json"
    preview = Path(a.preview_dir) if a.preview_dir else out_base / "email-preview"
    n = Notifier(cfg, ledger, a.dry_run, preview)
    if n.client is None and not a.dry_run:
        print("::warning::e-mail not sent: %s (set ACS_HOST, ACS_KEY, ACS_FROM)" % n.config_error, file=sys.stderr)
    return {"repo": cmd_repo, "summary": cmd_summary, "deployment": cmd_deployment}[a.cmd](a, n)


if __name__ == "__main__":
    sys.exit(main())
