#!/usr/bin/env python3
"""Validate the deploy targets sheet (stdlib only). Exit 1 on errors. Used by platform CI on every PR."""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from cdp.core.sheet import load_and_validate  # noqa: E402

path = sys.argv[1] if len(sys.argv) > 1 else str(ROOT / "config" / "deploy-targets.csv")
report = load_and_validate(path)
for w in report.warnings:
    print(f"::warning title=Deploy targets sheet::{w}")
for e in report.errors:
    print(f"::error title=Deploy targets sheet::{e}")
print(json.dumps(report.to_dict(), indent=2))
sys.exit(0 if report.ok else 1)
