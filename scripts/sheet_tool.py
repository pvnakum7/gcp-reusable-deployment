#!/usr/bin/env python3
"""Convert the management sheet between CSV (runtime source of truth) and XLSX (for editing in Excel).

    python scripts/sheet_tool.py to-xlsx  [--csv config/deploy-targets.csv] [--xlsx config/deploy-targets.xlsx]
    python scripts/sheet_tool.py to-csv   [--xlsx config/deploy-targets.xlsx] [--csv config/deploy-targets.csv]
    python scripts/sheet_tool.py columns  # print the column reference as a Markdown table

CI and the platform read the CSV. After editing the XLSX, run ``to-csv`` and commit both files.
"""
from __future__ import annotations

import argparse
import csv
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from cdp.core.sheet import COLUMNS, load_and_validate, load_rows  # noqa: E402

HELP = {
    "app_name": ("yes", "Logical application name (lowercase, 3-63 chars). Unique together with environment."),
    "repository": ("yes", "GitHub repository as owner/name."),
    "branch": ("yes", "Branch that deploys to this row: exact (main) or glob (release/*). Production: main/master only."),
    "environment": ("yes", "production | non-production"),
    "deployment_type": ("yes", "cloud_run (container from Dockerfile) | cloud_run_source (serverless app from source, buildpacks) | cloud_function (gen2)"),
    "gcp_project_id": ("yes", "Target GCP project id."),
    "region": ("yes", "GCP region, e.g. us-central1."),
    "service_name": ("yes", "Cloud Run service or Cloud Function name."),
    "github_environment": ("no", "GitHub Environment used for approvals/secrets. Defaults to the environment value."),
    "wif_provider": ("yes", "Full Workload Identity Provider resource name (projects/<NUMBER>/locations/global/workloadIdentityPools/<POOL>/providers/<ID>)."),
    "deployer_service_account": ("yes", "Service account impersonated by CI through WIF to deploy."),
    "runtime_service_account": ("no", "Identity the service/function runs as (recommended: one per app)."),
    "artifact_registry": ("cloud_run", "Docker repository, e.g. us-central1-docker.pkg.dev/<project>/<repo>."),
    "runtime": ("cloud_function", "Functions runtime, e.g. python312, nodejs20, go122, java21."),
    "entry_point": ("cloud_function", "Function entry point (exported function name)."),
    "trigger_type": ("no", "http (default) | topic | bucket (functions)."),
    "trigger_value": ("topic/bucket", "Pub/Sub topic name or GCS bucket for event-triggered functions."),
    "memory": ("no", "Memory limit, e.g. 512Mi, 1Gi."),
    "cpu": ("no", "vCPU count, e.g. 1, 2."),
    "min_instances": ("no", "Minimum instances (0 = scale to zero)."),
    "max_instances": ("no", "Maximum instances."),
    "allow_unauthenticated": ("no", "true makes the HTTP endpoint public. Default false."),
    "env_vars": ("no", "Plain environment variables KEY=VALUE;KEY2=VALUE2. Never put secrets here."),
    "secret_env": ("no", "Secret Manager references KEY=secret-name:latest;KEY2=other:3."),
    "newrelic_app_name": ("no", "New Relic APM application name used for post-deploy health checks."),
    "newrelic_account_id": ("with NR", "New Relic account id (number)."),
    "newrelic_synthetic_monitor": ("no", "Optional Synthetics monitor name used for availability."),
    "health_gate": ("no", "strict (HEALTHY only) | standard (HEALTHY or DEGRADED) | off."),
    "health_max_error_rate": ("no", "Max error rate %% (default 5)."),
    "health_max_response_ms": ("no", "Max average response time in ms (default 2000)."),
    "health_min_throughput": ("no", "Min transactions in the check window; below this = NOT_REPORTING (default 1)."),
    "health_min_availability": ("no", "Min availability %% (default 99)."),
    "health_wait_seconds": ("no", "Seconds to wait after deploy before the first health check (default 120)."),
    "auto_rollback": ("no", "Roll back traffic automatically when deploy or health gate fails (default true)."),
    "approval_required": ("no", "Require GitHub Environment approval (must be true for production)."),
    "smoke_path": ("no", "HTTP path probed right after deploy, e.g. /healthz."),
    "owner_team": ("no", "Owning team."),
    "poc_email": ("no", "Point of contact e-mail (deployment notifications go here)."),
    "mail_cc": ("no", "Extra recipients for deployment e-mails, separated by ';'."),
    "enabled": ("no", "false keeps the row but blocks deployments (default true)."),
}


def to_xlsx(csv_path: Path, xlsx_path: Path) -> None:
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Font, PatternFill
    from openpyxl.utils import get_column_letter
    from openpyxl.worksheet.datavalidation import DataValidation

    rows = load_rows(csv_path)
    wb = Workbook()
    ws = wb.active
    ws.title = "applications"
    cols = list(COLUMNS)
    ws.append(cols)
    for r in rows:
        ws.append([r.get(c) for c in cols])
    head = PatternFill("solid", fgColor="1F3A5F")
    for i, c in enumerate(cols, start=1):
        cell = ws.cell(row=1, column=i)
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = head
        cell.alignment = Alignment(horizontal="center")
        width = max(len(c), *(len(str(r.get(c) or "")) for r in rows)) if rows else len(c)
        ws.column_dimensions[get_column_letter(i)].width = min(max(width + 2, 10), 60)
    ws.freeze_panes = "B2"
    ws.auto_filter.ref = ws.dimensions
    last = max(len(rows) + 1, 200)
    lists = {
        "environment": '"production,non-production"',
        "deployment_type": '"cloud_run,cloud_function"',
        "health_gate": '"strict,standard,off"',
        "trigger_type": '"http,topic,bucket"',
    }
    for c in ("allow_unauthenticated", "auto_rollback", "approval_required", "enabled"):
        lists[c] = '"true,false"'
    for c, formula in lists.items():
        dv = DataValidation(type="list", formula1=formula, allow_blank=True)
        col = get_column_letter(cols.index(c) + 1)
        dv.add(f"{col}2:{col}{last}")
        ws.add_data_validation(dv)

    guide = wb.create_sheet("column-guide")
    guide.append(["column", "required", "default", "description"])
    for c in cols:
        req, desc = HELP.get(c, ("", ""))
        default = COLUMNS[c]
        guide.append([c, req, "" if default in ("", None) else str(default), desc.replace("%%", "%")])
    for i, w in enumerate((28, 14, 12, 110), start=1):
        guide.column_dimensions[get_column_letter(i)].width = w
    for cell in guide[1]:
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = head
    xlsx_path.parent.mkdir(parents=True, exist_ok=True)
    wb.save(xlsx_path)
    print(f"wrote {xlsx_path} ({len(rows)} rows)")


def to_csv(xlsx_path: Path, csv_path: Path) -> None:
    rows = load_rows(xlsx_path)
    report = load_and_validate(xlsx_path)
    if not report.ok:
        print("refusing to write CSV, the XLSX has errors:", *report.errors, sep="\n  ")
        raise SystemExit(1)

    def fmt(v):
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, float) and v.is_integer():
            return str(int(v))
        return "" if v is None else str(v)

    with csv_path.open("w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh, lineterminator="\n")
        w.writerow(list(COLUMNS))
        for r in rows:
            w.writerow([fmt(r.get(c)) for c in COLUMNS])
    print(f"wrote {csv_path} ({len(rows)} rows)")


def columns_md() -> None:
    print("| Column | Required | Default | Description |\n|---|---|---|---|")
    for c, default in COLUMNS.items():
        req, desc = HELP.get(c, ("", ""))
        d = "" if default in ("", None) else f"`{default}`"
        print(f"| `{c}` | {req} | {d} | {desc.replace('%%', '%')} |")


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("action", choices=["to-xlsx", "to-csv", "columns"])
    p.add_argument("--csv", default=str(ROOT / "config" / "deploy-targets.csv"))
    p.add_argument("--xlsx", default=str(ROOT / "config" / "deploy-targets.xlsx"))
    a = p.parse_args()
    if a.action == "to-xlsx":
        to_xlsx(Path(a.csv), Path(a.xlsx))
    elif a.action == "to-csv":
        to_csv(Path(a.xlsx), Path(a.csv))
    else:
        columns_md()


if __name__ == "__main__":
    main()
