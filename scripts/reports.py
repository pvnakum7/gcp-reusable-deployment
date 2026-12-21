#!/usr/bin/env python3
"""Patch run results and reports.

  reports.py result ...              (used by patch-repo.sh) write results/<repo>.json
  reports.py repo --result R --out D write D/<Repo>-patch-updated-report-DD-MM-YYYY.txt
  reports.py pr-body ...             pull request description
  reports.py consolidate --out DIR   summary/All-repo-auto-patch-update-summery-DD-MM-YYYY.txt,
                                     summary/summary-patch-version-update-report.xlsx,
                                     artifacts/repository-reports.zip, artifacts/execution-results.json

Dates use the local time zone of the process (set TZ, e.g. TZ=Asia/Kolkata, in CI).
Excel output needs openpyxl (pip install openpyxl); everything else is standard library.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path

NOT_RUN = "NOT_RUN"
PENDING = "PENDING_PR_CHECKS"


def today() -> str:
    return datetime.now().strftime("%d-%m-%Y")


def now_utc() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def jload(path, default=None):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default


def jdump(obj, path):
    Path(path).parent.mkdir(parents=True, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(obj, fh, indent=2)
        fh.write("\n")


def workflow_info() -> tuple[str | None, str | None]:
    run_id = os.environ.get("GITHUB_RUN_ID")
    if not run_id:
        return None, None
    return run_id, "%s/%s/actions/runs/%s" % (os.environ.get("GITHUB_SERVER_URL", "https://github.com"),
                                              os.environ.get("GITHUB_REPOSITORY", ""), run_id)


# ------------------------------------------------------------------------------ result
def build_result(a) -> dict:
    row = json.loads(a.row)
    summary = jload(a.dep_summary, {}) or {}
    run = summary.get("run") or {}
    deps = []
    for d in summary.get("dependencies") or []:
        deps.append({
            "application": d.get("application"), "technology": d.get("technology"),
            "package_manager": next((x.get("package_manager") for x in summary.get("applications", [])
                                     if x.get("path") == d.get("application")), None),
            "manifest": d.get("manifest"), "section": d.get("section"), "name": d.get("name"),
            "old_version": d.get("current"), "new_version": d.get("updated") or d.get("target"),
            "latest_version": d.get("latest"), "update_type": d.get("update_type"), "status": d.get("status"),
            "detail": d.get("reason") or d.get("note") or d.get("lockstep"),
        })
    counted = [d for d in deps if d["status"] != "SKIP" or d.get("detail") != "local/workspace reference"]
    counts = {
        "total": len(counted),
        "updated": sum(1 for d in counted if d["status"] == "UPGRADE"),
        "planned": sum(1 for d in counted if d["status"] == "PLANNED"),
        "failed": sum(1 for d in counted if d["status"] == "FAILED"),
        "skipped": sum(1 for d in counted if d["status"] == "SKIP"),
    }
    failures = []
    if a.status == "ERROR":
        failures.append("[%s] %s" % (a.stage, a.message))
    for app in summary.get("applications") or []:
        if app.get("error"):
            failures.append("%s: %s" % (app.get("path"), app["error"]))
    for d in deps:
        if d["status"] == "FAILED":
            failures.append("%s / %s %s -> %s: %s" % (d["application"], d["name"], d["old_version"],
                                                      d.get("new_version") or "?", d.get("detail") or "failed"))
    has_pr = bool(a.pr_url)
    tests_run = a.run_tests == "true" and a.dry_run != "true" and bool(summary)
    tests_failed = any("tests failed" in (d.get("detail") or "") for d in deps)
    run_id, wf_url = workflow_info()
    result = {
        "repository_name": row.get("repository_name"), "repository_owner": row.get("repository_owner"),
        "repository_url": row.get("repository_url"), "poc_name": row.get("poc_name"), "poc_email": row.get("poc_email"),
        "mail_cc": row.get("mail_cc"), "default_branch": a.base or row.get("default_branch"),
        "patch_branch": a.patch_branch, "patch_type": a.level, "dry_run": a.dry_run == "true",
        "status": a.status, "stage": a.stage, "message": a.message,
        "commit_sha": a.commit or None, "pr_number": a.pr_number or None, "pr_url": a.pr_url or None,
        "pr_action": a.pr_action, "pushed": a.pushed == "true",
        "workflow_run_id": run_id, "workflow_url": wf_url,
        "execution_start": a.started, "execution_end": now_utc(), "execution_date": today(),
        "dependency_update": {"exit_code": int(a.dep_rc) if a.dep_rc not in ("", None) else None,
                              "overall": run.get("overall"), "totals": run.get("totals"),
                              "applications": [{k: x.get(k) for k in ("path", "technology", "package_manager", "status",
                                                                      "counts", "changed_files", "error")}
                                               for x in summary.get("applications") or []],
                              "unsupported": summary.get("unsupported") or []},
        "counts": counts, "dependencies": deps,
        "build_status": PENDING if has_pr else NOT_RUN,
        "unit_test_status": ("FAILED" if tests_failed else "PASSED") if tests_run else (PENDING if has_pr else NOT_RUN),
        "code_coverage_status": PENDING if has_pr else NOT_RUN,
        "sonarqube_status": PENDING if has_pr else NOT_RUN,
        "quality_gate_status": PENDING if has_pr else NOT_RUN,
        "deployment_status": "AFTER_MERGE" if has_pr else "NOT_APPLICABLE",
        "deployment_environment": "production (via the repository deploy pipeline after merge)" if has_pr else None,
        "failure_details": failures,
        "email": {},
    }
    return result


# ------------------------------------------------------------------------------ TXT reports
def table(rows, cols):
    widths = [len(h) for h, _ in cols]
    data = []
    for r in rows:
        vals = []
        for i, (_, f) in enumerate(cols):
            v = f(r)
            v = "" if v is None else str(v)
            v = v if len(v) <= 70 else v[:67] + "..."
            widths[i] = max(widths[i], len(v))
            vals.append(v)
        data.append(vals)
    out = ["  ".join(h.ljust(widths[i]) for i, (h, _) in enumerate(cols)), "  ".join("-" * w for w in widths)]
    out += ["  ".join(v.ljust(widths[i]) for i, v in enumerate(vals)) for vals in data]
    return "\n".join(out)


def repo_text(r: dict) -> str:
    c = r.get("counts", {})
    f = [
        ("Repository name", r.get("repository_name")), ("Repository owner", r.get("repository_owner")),
        ("Repository URL", r.get("repository_url")), ("Default branch", r.get("default_branch")),
        ("Patch branch", r.get("patch_branch")), ("POC name", r.get("poc_name")), ("POC email", r.get("poc_email")),
        ("Execution date", r.get("execution_date")), ("Patch type", r.get("patch_type")),
        ("Mode", "DRY RUN (nothing pushed)" if r.get("dry_run") else "apply"),
        ("Workflow run ID", r.get("workflow_run_id") or "local run"), ("Workflow URL", r.get("workflow_url") or "-"),
        ("Commit SHA", r.get("commit_sha") or "-"), ("Pull Request ID", r.get("pr_number") or "-"),
        ("Pull Request URL", r.get("pr_url") or "-"), ("Execution status", r.get("status")),
        ("Packages", "total=%s updated=%s failed=%s skipped=%s%s" % (
            c.get("total", 0), c.get("updated", 0), c.get("failed", 0), c.get("skipped", 0),
            " planned=%s" % c.get("planned") if c.get("planned") else "")),
        ("Build status", r.get("build_status")), ("Unit test status", r.get("unit_test_status")),
        ("Code coverage status", r.get("code_coverage_status")), ("SonarQube analysis status", r.get("sonarqube_status")),
        ("SonarQube Quality Gate", r.get("quality_gate_status")), ("Deployment status", r.get("deployment_status")),
        ("Deployment environment", r.get("deployment_environment") or "-"),
        ("Execution start", r.get("execution_start")), ("Execution completion", r.get("execution_end")),
    ]
    w = max(len(k) for k, _ in f)
    lines = ["REPOSITORY PATCH UPDATE REPORT", "=" * 100] + ["%s : %s" % (k.ljust(w), "-" if v in (None, "") else v) for k, v in f]
    if r.get("message"):
        lines.append("%s : %s" % ("Message".ljust(w), r["message"]))
    lines += ["", "Note: build, unit test, coverage and SonarQube results come from the pull request checks of the",
              "repository (status %s until they finish); deployment happens through the repository's" % PENDING,
              "deployment pipeline after the pull request is approved and merged.", ""]
    apps = (r.get("dependency_update") or {}).get("applications") or []
    if apps:
        lines += ["APPLICATIONS", table(apps, [("Folder", lambda x: x["path"]), ("Technology", lambda x: x["technology"]),
                                             ("Package manager", lambda x: x["package_manager"]),
                                             ("Status", lambda x: x["status"]),
                                             ("Changed files", lambda x: ", ".join(x.get("changed_files") or []) or x.get("error"))]), ""]
    deps = r.get("dependencies") or []
    if deps:
        lines += ["DEPENDENCIES (upgraded, failed and skipped)",
                  table(deps, [("Application", lambda d: d["application"]), ("Dependency/package", lambda d: d["name"]),
                               ("Old version", lambda d: d["old_version"]), ("New version", lambda d: d["new_version"]
                                                                              if d["status"] in ("UPGRADE", "PLANNED", "FAILED") else ""),
                               ("Type", lambda d: d.get("update_type")), ("Update status", lambda d: d["status"]),
                               ("Detail", lambda d: d.get("detail"))]), ""]
    unsup = (r.get("dependency_update") or {}).get("unsupported") or []
    if unsup:
        lines.append("Not supported (left untouched): " + ", ".join("%s (%s)" % (u["path"], u["technology"]) for u in unsup))
    lines += ["", "FAILURE DETAILS"] + (["  - " + x for x in r.get("failure_details") or []] or ["  none"])
    return "\n".join(lines) + "\n"


def repo_report_path(r: dict, out: Path) -> Path:
    return out / ("%s-patch-updated-report-%s.txt" % (r["repository_name"], r.get("execution_date") or today()))


# ------------------------------------------------------------------------------ PR body
def pr_body(a) -> str:
    row = json.loads(a.row)
    summary = Path(a.dep_summary).read_text(encoding="utf-8") if Path(a.dep_summary).exists() else ""
    run_id, wf_url = workflow_info()
    head = [
        "Automated **%s** security / dependency patch from `%s`, generated by the central patch pipeline." % (a.level, a.base),
        "",
        "* Point of contact: %s <%s>" % (row.get("poc_name") or "-", row.get("poc_email") or "-"),
        "* Every update was resolved by the application's own package manager in a sandbox; only existing manifest",
        "  and lock files were changed. Failed or incompatible updates are listed below and were left unchanged.",
        "* Merge only after the build, unit test, coverage and SonarQube checks of this repository have passed.",
    ]
    if wf_url:
        head.append("* Workflow run: %s" % wf_url)
    return "\n".join(head) + "\n\n" + summary[:58000]


# ------------------------------------------------------------------------------ consolidated
def consolidate(results_dir: Path, reports_dir: Path, out: Path, level: str | None) -> dict:
    results = [jload(p) for p in sorted(glob.glob(str(results_dir / "*.json")))]
    results = [r for r in results if r]
    summary_dir, artifacts = out / "summary", out / "artifacts"
    summary_dir.mkdir(parents=True, exist_ok=True)
    artifacts.mkdir(parents=True, exist_ok=True)
    tot = {k: sum((r.get("counts") or {}).get(k, 0) for r in results) for k in ("total", "updated", "failed", "skipped", "planned")}
    ok_status = ("SUCCESS", "NO_CHANGES", "DRY_RUN")
    agg = {
        "execution_date": today(),
        "patch_type": level or ",".join(sorted({r.get("patch_type") or "?" for r in results})) or "-",
        "total_repositories": len(results),
        "successful_repositories": sum(1 for r in results if r.get("status") in ok_status),
        "partial_repositories": sum(1 for r in results if r.get("status") == "PARTIAL"),
        "failed_repositories": sum(1 for r in results if r.get("status") in ("FAILED", "ERROR")),
        "total_pull_requests": sum(1 for r in results if r.get("pr_url")),
        "total_packages": tot["total"], "updated_packages": tot["updated"], "failed_packages": tot["failed"],
        "skipped_packages": tot["skipped"], "planned_packages": tot["planned"],
        "successful_deployments": 0, "failed_deployments": 0,  # deployments run after merge in each repository
        "dry_run": any(r.get("dry_run") for r in results),
    }
    agg["overall_status"] = ("SUCCESS" if agg["failed_repositories"] == 0 and agg["partial_repositories"] == 0
                             else ("FAILED" if agg["successful_repositories"] == 0 else "PARTIAL"))
    # ---- consolidated TXT (overall details only, no per-repository dependency details)
    txt = summary_dir / ("All-repo-auto-patch-update-summery-%s.txt" % agg["execution_date"])
    lines = ["ALL REPOSITORIES - AUTO PATCH UPDATE SUMMARY", "=" * 60,
             "Execution date                : %s" % agg["execution_date"],
             "Patch type                    : %s%s" % (agg["patch_type"], " (dry run)" if agg["dry_run"] else ""),
             "Total repository count        : %d" % agg["total_repositories"],
             "Total Pull Request count      : %d" % agg["total_pull_requests"],
             "Total library/package count   : %d" % agg["total_packages"],
             "Total updated library/package : %d" % agg["updated_packages"],
             "Total failed library/package  : %d" % agg["failed_packages"],
             "Total skipped library/package : %d" % agg["skipped_packages"],
             "Overall execution status      : %s" % agg["overall_status"]]
    if agg["dry_run"]:
        lines.append("Planned library/package (dry run): %d" % agg["planned_packages"])
    txt.write_text("\n".join(lines) + "\n", encoding="utf-8")
    # ---- ZIP of every repository TXT report, keeping reports/<Repo>/ structure
    zpath = artifacts / "repository-reports.zip"
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
        for f in sorted(glob.glob(str(reports_dir / "*" / "*-patch-updated-report-*.txt"))):
            z.write(f, arcname=str(Path("reports") / Path(f).parent.name / Path(f).name))
    jdump({"summary": agg, "repositories": results}, artifacts / "execution-results.json")
    xlsx = summary_dir / "summary-patch-version-update-report.xlsx"
    write_excel(xlsx, agg, results)
    return {"summary": agg, "txt": str(txt), "xlsx": str(xlsx), "zip": str(zpath),
            "results": str(artifacts / "execution-results.json")}


def write_excel(path: Path, agg: dict, results: list[dict]) -> None:
    try:
        from openpyxl import Workbook
        from openpyxl.styles import Font, PatternFill
        from openpyxl.utils import get_column_letter
    except ImportError:
        raise SystemExit("openpyxl is required for the Excel report: pip install openpyxl")
    wb = Workbook()
    head = PatternFill("solid", fgColor="1F3A5F")

    def sheet(ws, header, rows):
        ws.append(header)
        for r in rows:
            ws.append(r)
        for cell in ws[1]:
            cell.font = Font(bold=True, color="FFFFFF")
            cell.fill = head
        for i, h in enumerate(header, start=1):
            width = max([len(str(h))] + [len(str(r[i - 1])) for r in rows if r[i - 1] is not None] or [10])
            ws.column_dimensions[get_column_letter(i)].width = min(max(width + 2, 10), 70)
        ws.freeze_panes = "A2"
        if rows:
            ws.auto_filter.ref = ws.dimensions

    ws = wb.active
    ws.title = "Repository Summary"
    sheet(ws, ["Repository name", "Repository URL", "POC name", "POC email", "Total package/library count",
               "Updated package/library count", "Failed package/library count", "Skipped package/library count",
               "Pull Request ID", "Pull Request URL", "Build status", "SonarQube status", "Deployment status",
               "Deployment environment", "Execution status", "Execution date"],
          [[r.get("repository_name"), r.get("repository_url"), r.get("poc_name"), r.get("poc_email"),
            r["counts"]["total"], r["counts"]["updated"], r["counts"]["failed"], r["counts"]["skipped"],
            r.get("pr_number"), r.get("pr_url"), r.get("build_status"), r.get("sonarqube_status"),
            r.get("deployment_status"), r.get("deployment_environment"), r.get("status"), r.get("execution_date")]
           for r in results])
    sheet(wb.create_sheet("Package Details"),
          ["Repository name", "Application", "Technology", "Package manager", "Package/library name", "Old version",
           "New version", "Update type", "Update status", "Error details"],
          [[r.get("repository_name"), d.get("application"), d.get("technology"), d.get("package_manager"), d.get("name"),
            d.get("old_version"), d.get("new_version") if d.get("status") in ("UPGRADE", "PLANNED", "FAILED") else None,
            d.get("update_type"), d.get("status"), d.get("detail") if d.get("status") in ("FAILED", "SKIP") else None]
           for r in results for d in r.get("dependencies") or []])
    sheet(wb.create_sheet("Execution Summary"), ["Metric", "Value"], [
        ["Execution date", agg["execution_date"]], ["Patch type", agg["patch_type"]],
        ["Total managed repositories", agg["total_repositories"]],
        ["Total successfully processed repositories", agg["successful_repositories"]],
        ["Total partially processed repositories", agg["partial_repositories"]],
        ["Total failed repositories", agg["failed_repositories"]], ["Total Pull Request count", agg["total_pull_requests"]],
        ["Total package/library count", agg["total_packages"]], ["Total updated package/library count", agg["updated_packages"]],
        ["Total failed package/library count", agg["failed_packages"]],
        ["Total skipped package/library count", agg["skipped_packages"]],
        ["Total successful deployments", agg["successful_deployments"]], ["Total failed deployments", agg["failed_deployments"]],
        ["Overall execution status", agg["overall_status"]]])
    path.parent.mkdir(parents=True, exist_ok=True)
    wb.save(path)


# ------------------------------------------------------------------------------ CLI
def main(argv=None) -> int:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("result")
    for opt in ("out", "row", "status", "stage", "message", "base", "patch-branch", "level", "dry-run", "commit",
                "pr-number", "pr-url", "pr-action", "pushed", "dep-rc", "dep-summary", "run-tests", "started", "log"):
        r.add_argument("--" + opt, default="")
    rp = sub.add_parser("repo")
    rp.add_argument("--result", required=True)
    rp.add_argument("--out", required=True)
    pb = sub.add_parser("pr-body")
    for opt in ("row", "level", "base", "dep-summary"):
        pb.add_argument("--" + opt, default="")
    c = sub.add_parser("consolidate")
    c.add_argument("--output", default="output", help="directory containing results/ and reports/")
    c.add_argument("--level")
    a = p.parse_args(argv)
    if a.cmd == "result":
        jdump(build_result(a), a.out)
    elif a.cmd == "repo":
        res = jload(a.result)
        if not res:
            print("result file missing: %s" % a.result, file=sys.stderr)
            return 1
        out = Path(a.out)
        out.mkdir(parents=True, exist_ok=True)
        path = repo_report_path(res, out)
        path.write_text(repo_text(res), encoding="utf-8")
        res["report_file"] = str(path)
        jdump(res, a.result)
        print(path)
    elif a.cmd == "pr-body":
        sys.stdout.write(pr_body(a))
    elif a.cmd == "consolidate":
        base = Path(a.output)
        info = consolidate(base / "results", base / "reports", base, a.level)
        print(json.dumps(info, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
