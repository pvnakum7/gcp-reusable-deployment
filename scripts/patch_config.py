#!/usr/bin/env python3
"""Repository inventory (config/repositories.csv) and e-mail configuration (config/email-config.json).

  python3 scripts/patch_config.py validate [--check-remote]   # exit 1 on errors
  python3 scripts/patch_config.py matrix [--only repo1,repo2] # JSON for a GitHub Actions matrix
  python3 scripts/patch_config.py row <repository_name>        # one row as JSON

Standard library only. Secrets never live in these files: tokens and ACS keys come from the environment.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
REPOS_CSV = ROOT / "config" / "repositories.csv"
EMAIL_JSON = ROOT / "config" / "email-config.json"

COLUMNS = {  # name -> default ("" = required)
    "repository_name": "",
    "repository_owner": "",
    "repository_url": None,          # default https://github.com/<owner>/<name>.git
    "default_branch": "auto",        # main | master | auto (read from the remote HEAD)
    "level": None,                   # patch | minor | major (blank = run default)
    "only": None,                    # node,python,maven,dotnet
    "include": None,                 # app folder globs, comma separated
    "exclude": None,
    "exclude_deps": None,            # dependency globs never to update
    "run_tests": "false",            # run app tests in the sandbox before accepting updates
    "reviewers": None,               # GitHub logins, comma separated
    "poc_name": "",
    "poc_email": "",
    "mail_cc": None,                 # extra recipients, ';' or ',' separated
    "enabled": "true",
}
LEVELS = ("patch", "minor", "major")
RE_NAME = re.compile(r"^[A-Za-z0-9_.-]{1,100}$")
RE_EMAIL = re.compile(r"^[A-Za-z0-9.!#$%&'*+/=?^_`{|}~-]+@[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?"
                      r"(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)+$")
SENSITIVE = re.compile(r"(token|password|secret|key)=|ghp_|github_pat_|x-access-token", re.I)


# --------------------------------------------------------------------------- e-mail addresses
def split_emails(value) -> list[str]:
    if not value:
        return []
    if isinstance(value, (list, tuple)):
        items = []
        for v in value:
            items += split_emails(v)
        return items
    return [x.strip() for x in re.split(r"[;,\s]+", str(value)) if x.strip()]


def normalize_recipients(to, cc=None, bcc=None) -> tuple[list[str], list[str], list[str], list[str]]:
    """Lowercase, de-duplicate (keeping order), drop empty/invalid, remove To from CC and To/CC from BCC.
    Returns (to, cc, bcc, rejected)."""
    rejected: list[str] = []

    def clean(values, exclude):
        out = []
        for v in split_emails(values):
            e = v.lower()
            if not RE_EMAIL.match(e):
                rejected.append(v)
                continue
            if e not in out and e not in exclude:
                out.append(e)
        return out

    t = clean(to, set())
    c = clean(cc, set(t))
    b = clean(bcc, set(t) | set(c))
    return t, c, b, rejected


# --------------------------------------------------------------------------- loading / validation
def as_bool(v) -> bool:
    return str(v).strip().lower() in ("true", "yes", "y", "1", "on")


def load_repos(path: Path = REPOS_CSV) -> list[dict]:
    with open(path, newline="", encoding="utf-8-sig") as fh:
        reader = csv.DictReader(fh)
        rows = []
        for i, raw in enumerate(reader, start=2):
            if not any((v or "").strip() for v in raw.values() if isinstance(v, str)):
                continue
            row = {k.strip().lower(): (v or "").strip() for k, v in raw.items() if k}
            row["_row"] = i
            for col, default in COLUMNS.items():
                if not row.get(col) and default not in ("", None):
                    row[col] = default
            if not row.get("repository_url") and row.get("repository_owner") and row.get("repository_name"):
                row["repository_url"] = "https://github.com/%s/%s.git" % (row["repository_owner"], row["repository_name"])
            row["enabled"] = as_bool(row.get("enabled", "true"))
            row["run_tests"] = as_bool(row.get("run_tests", "false"))
            rows.append(row)
    return rows


def load_email_config(path: Path = EMAIL_JSON) -> dict:
    cfg = json.loads(Path(path).read_text(encoding="utf-8"))
    cfg.setdefault("subject_prefix", "[Auto Patch]")
    cfg.setdefault("send_repository_emails", True)
    cfg.setdefault("send_failure_emails", True)
    cfg.setdefault("send_summary_email", True)
    cfg.setdefault("send_deployment_emails", True)
    cfg.setdefault("manager_to", [])
    cfg.setdefault("all_mail_cc", [])
    cfg.setdefault("reply_to", [])
    return cfg


def validate(rows: list[dict], email_cfg: dict | None, check_remote: bool = False) -> tuple[list[str], list[str]]:
    errors, warnings = [], []
    unknown = set()
    for r in rows:
        unknown |= {k for k in r if not k.startswith("_") and k not in COLUMNS}
    if unknown:
        errors.append("unknown column(s) in repositories.csv: %s" % ", ".join(sorted(unknown)))
    seen_name, seen_url = {}, {}
    poc_emails = {}
    for r in rows:
        where = "row %s (%s)" % (r["_row"], r.get("repository_name") or "?")
        for col, default in COLUMNS.items():
            if default == "" and not r.get(col):
                errors.append("%s: '%s' is required" % (where, col))
        name = r.get("repository_name", "")
        if name and not RE_NAME.match(name):
            errors.append("%s: invalid repository_name" % where)
        if r.get("repository_owner") and not RE_NAME.match(r["repository_owner"]):
            errors.append("%s: invalid repository_owner" % where)
        url = r.get("repository_url", "")
        if url and not re.match(r"^(https://[^\s@]+|git@[^\s]+:[^\s]+|file://\S+|/\S+)$", url):
            errors.append("%s: repository_url must be https://..., git@host:org/repo.git or a local path" % where)
        if SENSITIVE.search(url) or re.search(r"https://[^/]*@", url):
            errors.append("%s: repository_url must not contain credentials (tokens come from GH_TOKEN)" % where)
        if r.get("default_branch") not in ("main", "master", "auto"):
            errors.append("%s: default_branch must be main, master or auto (patches are generated from main/master only)" % where)
        if r.get("level") and r["level"] not in LEVELS:
            errors.append("%s: level must be one of %s" % (where, ", ".join(LEVELS)))
        if r.get("only"):
            bad = [x for x in r["only"].split(",") if x.strip() not in ("node", "python", "maven", "dotnet")]
            if bad:
                errors.append("%s: only accepts node,python,maven,dotnet (got %s)" % (where, ",".join(bad)))
        poc = (r.get("poc_email") or "").lower()
        if poc and not RE_EMAIL.match(poc):
            errors.append("%s: poc_email %r is not a valid e-mail address" % (where, r["poc_email"]))
        for cc in split_emails(r.get("mail_cc")):
            if not RE_EMAIL.match(cc.lower()):
                errors.append("%s: mail_cc entry %r is not a valid e-mail address" % (where, cc))
            elif cc.lower() == poc:
                warnings.append("%s: mail_cc repeats poc_email %s (it will be sent once)" % (where, cc))
        if len(split_emails(r.get("mail_cc"))) != len({x.lower() for x in split_emails(r.get("mail_cc"))}):
            warnings.append("%s: duplicate addresses in mail_cc (they will be de-duplicated)" % where)
        key = name.lower()
        if key in seen_name:
            errors.append("%s: duplicate repository_name (also row %s)" % (where, seen_name[key]))
        seen_name.setdefault(key, r["_row"])
        ukey = url.lower().rstrip("/")
        if ukey.endswith(".git"):
            ukey = ukey[:-4]
        if ukey in seen_url:
            errors.append("%s: duplicate repository_url (also row %s)" % (where, seen_url[ukey]))
        seen_url.setdefault(ukey, r["_row"])
        if poc:
            poc_emails.setdefault(poc, []).append(name)
        if not r["enabled"]:
            warnings.append("%s: disabled (onboarding not complete) - will be skipped" % where)
        if check_remote and r["enabled"] and url:
            p = subprocess.run(["git", "ls-remote", "--symref", url, "HEAD"], capture_output=True, text=True, timeout=60,
                               env=git_env())
            if p.returncode != 0:
                errors.append("%s: repository not reachable: %s" % (where, (p.stderr.strip().splitlines() or ["?"])[-1]))
            else:
                m = re.search(r"ref: refs/heads/(\S+)\s+HEAD", p.stdout)
                head = m.group(1) if m else None
                if r["default_branch"] != "auto" and head and head != r["default_branch"]:
                    warnings.append("%s: configured default_branch %s but the remote HEAD is %s" % (where, r["default_branch"], head))
                if r["default_branch"] == "auto" and head not in ("main", "master"):
                    errors.append("%s: remote default branch is %r - only main/master are allowed" % (where, head))
    if email_cfg is not None:
        to, cc, _, rejected = normalize_recipients(email_cfg.get("manager_to"), email_cfg.get("all_mail_cc"))
        if not to:
            errors.append("email-config.json: manager_to needs at least one valid address")
        for bad in rejected:
            errors.append("email-config.json: invalid address %r" % bad)
        raw = [x.lower() for x in split_emails(email_cfg.get("all_mail_cc"))]
        if len(raw) != len(set(raw)):
            warnings.append("email-config.json: duplicate addresses in all_mail_cc (they will be de-duplicated)")
        if set(raw) & set(to):
            warnings.append("email-config.json: manager_to addresses also in all_mail_cc (removed from CC when sending)")
        if SENSITIVE.search(json.dumps(email_cfg)):
            errors.append("email-config.json must not contain secrets (ACS key/host come from ACS_HOST / ACS_KEY)")
    return errors, warnings


def git_env() -> dict:
    """git environment that authenticates https remotes with GH_TOKEN without writing it anywhere."""
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token:
        env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="credential.helper",
                   GIT_CONFIG_VALUE_0="!f() { echo username=x-access-token; echo password=$GH_TOKEN; }; f",
                   GH_TOKEN=token)
    return env


HELP = {
    "repository_name": "GitHub repository name (unique)", "repository_owner": "GitHub organisation / user",
    "repository_url": "clone URL; blank = https://github.com/<owner>/<name>.git (never put tokens here)",
    "default_branch": "main | master | auto (read from the remote); patches come only from main/master",
    "level": "patch | minor | major; blank = the run's level", "only": "node,python,maven,dotnet (blank = all)",
    "include": "application folder globs to include, ';' separated", "exclude": "application folder globs to skip",
    "exclude_deps": "dependencies never to update, ';' separated, globs allowed", "run_tests": "true = run app tests before accepting updates",
    "reviewers": "GitHub logins requested as PR reviewers, ';' separated", "poc_name": "repository point of contact",
    "poc_email": "receives the repository e-mail (To)", "mail_cc": "CC for the repository e-mail, ';' separated",
    "enabled": "false = onboarding not complete, skipped",
}


def to_xlsx(csv_path: Path, xlsx_path: Path) -> int:
    from openpyxl import Workbook
    from openpyxl.styles import Font, PatternFill
    from openpyxl.worksheet.datavalidation import DataValidation

    with open(csv_path, newline="", encoding="utf-8-sig") as fh:
        data = list(csv.reader(fh))
    wb = Workbook()
    ws = wb.active
    ws.title = "repositories"
    for r in data:
        ws.append(r)
    for c in ws[1]:
        c.font, c.fill = Font(bold=True, color="FFFFFF"), PatternFill("solid", fgColor="1F3A5F")
    for col, opts in (("default_branch", '"main,master,auto"'), ("level", '"patch,minor,major"'),
                      ("run_tests", '"true,false"'), ("enabled", '"true,false"')):
        idx = data[0].index(col) + 1
        dv = DataValidation(type="list", formula1=opts, allow_blank=True)
        letter = ws.cell(row=1, column=idx).column_letter
        dv.add("%s2:%s500" % (letter, letter))
        ws.add_data_validation(dv)
    ws.freeze_panes = "B2"
    g = wb.create_sheet("column-guide")
    g.append(["column", "description"])
    for k in COLUMNS:
        g.append([k, HELP.get(k, "")])
    wb.save(xlsx_path)
    print("wrote %s" % xlsx_path)
    return 0


def to_csv(xlsx_path: Path, csv_path: Path) -> int:
    from openpyxl import load_workbook

    ws = load_workbook(xlsx_path, read_only=True, data_only=True)["repositories"]
    data = [["" if v is None else (str(v).lower() if isinstance(v, bool) else str(v)) for v in r] for r in ws.iter_rows(values_only=True)]
    data = [r for r in data if any(x.strip() for x in r)]
    tmp = csv_path.with_suffix(".tmp.csv")
    with open(tmp, "w", newline="", encoding="utf-8") as fh:
        csv.writer(fh, lineterminator="\n").writerows(data)
    errors, _ = validate(load_repos(tmp), None)
    if errors:
        tmp.unlink()
        print("refusing to write %s:\n  %s" % (csv_path, "\n  ".join(errors)), file=sys.stderr)
        return 1
    tmp.replace(csv_path)
    print("wrote %s" % csv_path)
    return 0


def public(row: dict) -> dict:
    return {k: v for k, v in row.items() if not k.startswith("_")}


def main(argv=None) -> int:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    v = sub.add_parser("validate")
    v.add_argument("--repos", default=str(REPOS_CSV))
    v.add_argument("--email-config", default=str(EMAIL_JSON))
    v.add_argument("--check-remote", action="store_true", help="also check each repository is reachable (git ls-remote)")
    m = sub.add_parser("matrix")
    m.add_argument("--repos", default=str(REPOS_CSV))
    m.add_argument("--only", default="", help="comma separated repository names")
    x = sub.add_parser("to-xlsx", help="write config/repositories.xlsx from the CSV (needs openpyxl)")
    x.add_argument("--repos", default=str(REPOS_CSV))
    x.add_argument("--xlsx", default=str(REPOS_CSV.with_suffix(".xlsx")))
    c2 = sub.add_parser("to-csv", help="write the CSV from an edited repositories.xlsx (refuses invalid data)")
    c2.add_argument("--xlsx", default=str(REPOS_CSV.with_suffix(".xlsx")))
    c2.add_argument("--repos", default=str(REPOS_CSV))
    r = sub.add_parser("row")
    r.add_argument("name")
    r.add_argument("--repos", default=str(REPOS_CSV))
    a = p.parse_args(argv)

    if a.cmd == "validate":
        rows = load_repos(Path(a.repos))
        cfg = load_email_config(Path(a.email_config)) if Path(a.email_config).exists() else None
        if cfg is None:
            print("::warning::%s not found - e-mail settings not validated" % a.email_config)
        errors, warnings = validate(rows, cfg, a.check_remote)
        for w in warnings:
            print("::warning title=repositories::%s" % w)
        for e in errors:
            print("::error title=repositories::%s" % e)
        print(json.dumps({"ok": not errors, "repositories": len(rows), "enabled": sum(1 for x in rows if x["enabled"]),
                          "errors": errors, "warnings": warnings}, indent=2))
        return 0 if not errors else 1
    if a.cmd == "to-xlsx":
        return to_xlsx(Path(a.repos), Path(a.xlsx))
    if a.cmd == "to-csv":
        return to_csv(Path(a.xlsx), Path(a.repos))
    rows = load_repos(Path(a.repos))
    if a.cmd == "matrix":
        only = {x.strip().lower() for x in a.only.split(",") if x.strip()}
        names = [x["repository_name"] for x in rows if x["enabled"] and (not only or x["repository_name"].lower() in only)]
        missing = only - {n.lower() for n in names}
        if missing:
            print("unknown or disabled repositories: %s" % ", ".join(sorted(missing)), file=sys.stderr)
            return 1
        print(json.dumps(names))
        return 0
    if a.cmd == "row":
        for x in rows:
            if x["repository_name"].lower() == a.name.lower():
                print(json.dumps(public(x)))
                return 0
        print("repository %s not found in %s" % (a.name, a.repos), file=sys.stderr)
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
