"""Deployment targets sheet (config/deploy-targets.csv): load, validate and resolve targets.

This module is deliberately **standard-library only** so the CI/CD deploy scripts can
import it on a bare GitHub runner without installing the platform's dependencies.
XLSX support is optional and only used when ``openpyxl`` is installed.

One row of the sheet = one deployable application in one environment.
A target repository is matched by ``repository`` (owner/name) and ``branch``
(exact name or glob such as ``release/*``).
"""
from __future__ import annotations

import csv
import fnmatch
import json
import re
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Iterable

ENVIRONMENTS = ("production", "non-production")
DEPLOYMENT_TYPES = ("cloud_run", "cloud_run_source", "cloud_function")
HEALTH_GATES = ("strict", "standard", "off")
TRIGGER_TYPES = ("http", "topic", "bucket")
PRODUCTION_BRANCHES = ("main", "master")

# Column name -> default value ("" means required / no default).
COLUMNS: dict[str, Any] = {
    "app_name": "",
    "repository": "",
    "branch": "",
    "environment": "",
    "deployment_type": "",
    "gcp_project_id": "",
    "region": "",
    "service_name": "",
    "github_environment": None,  # defaults to environment
    "wif_provider": "",
    "deployer_service_account": "",
    "runtime_service_account": None,
    "artifact_registry": None,  # required for cloud_run
    "runtime": None,  # required for cloud_function (python312, nodejs20, ...)
    "entry_point": None,  # required for cloud_function
    "trigger_type": "http",
    "trigger_value": None,
    "memory": "512Mi",
    "cpu": "1",
    "min_instances": 0,
    "max_instances": 10,
    "allow_unauthenticated": False,
    "env_vars": None,
    "secret_env": None,
    "newrelic_app_name": None,
    "newrelic_account_id": None,
    "newrelic_synthetic_monitor": None,
    "health_gate": "standard",
    "health_max_error_rate": 5.0,
    "health_max_response_ms": 2000.0,
    "health_min_throughput": 1.0,
    "health_min_availability": 99.0,
    "health_wait_seconds": 120,
    "auto_rollback": True,
    "approval_required": True,
    "smoke_path": None,
    "owner_team": None,
    "poc_email": None,
    "mail_cc": None,
    "enabled": True,
}
REQUIRED = [k for k, v in COLUMNS.items() if v == ""]
BOOL_COLUMNS = {"allow_unauthenticated", "auto_rollback", "approval_required", "enabled"}
INT_COLUMNS = {"min_instances", "max_instances", "health_wait_seconds", "newrelic_account_id"}
FLOAT_COLUMNS = {
    "health_max_error_rate",
    "health_max_response_ms",
    "health_min_throughput",
    "health_min_availability",
}

RE_REPOSITORY = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
RE_PROJECT = re.compile(r"^[a-z][a-z0-9-]{4,28}[a-z0-9]$")
RE_REGION = re.compile(r"^[a-z]+-[a-z]+\d+$")
RE_SERVICE = re.compile(r"^[a-z]([-a-z0-9]{0,47}[a-z0-9])?$")
RE_WIF = re.compile(
    r"^projects/\d+/locations/global/workloadIdentityPools/[a-z0-9-]+/providers/[a-z0-9-]+$"
)
RE_SA = re.compile(r"^[a-z][a-z0-9-]{4,28}[a-z0-9]@[a-z0-9-]+\.iam\.gserviceaccount\.com$")
RE_EMAIL = re.compile(r"^[^@\s]+@[^@\s]+\.[A-Za-z]{2,}$")
RE_APP = re.compile(r"^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$")
RE_AR = re.compile(r"^[a-z0-9-]+-docker\.pkg\.dev/[a-z][a-z0-9-]{4,28}[a-z0-9]/[a-z0-9-]+$")
RE_ENV_KEY = re.compile(r"^[A-Z_][A-Z0-9_]*$")
RE_SECRET_REF = re.compile(r"^[A-Za-z0-9_-]+:(latest|\d+)$")
SENSITIVE_KEY = re.compile(r"(PASSWORD|SECRET|TOKEN|LICENSE|API_?KEY|PRIVATE)", re.I)
RE_MEMORY = re.compile(r"^\d+(Mi|Gi)$")


class SheetError(Exception):
    """Raised when the sheet cannot be read at all."""


@dataclass
class Target:
    """A validated deployment target (one sheet row)."""

    app_name: str
    repository: str
    branch: str
    environment: str
    deployment_type: str
    gcp_project_id: str
    region: str
    service_name: str
    github_environment: str
    wif_provider: str
    deployer_service_account: str
    runtime_service_account: str | None = None
    artifact_registry: str | None = None
    runtime: str | None = None
    entry_point: str | None = None
    trigger_type: str = "http"
    trigger_value: str | None = None
    memory: str = "512Mi"
    cpu: str = "1"
    min_instances: int = 0
    max_instances: int = 10
    allow_unauthenticated: bool = False
    env_vars: str | None = None
    secret_env: str | None = None
    newrelic_app_name: str | None = None
    newrelic_account_id: int | None = None
    newrelic_synthetic_monitor: str | None = None
    health_gate: str = "standard"
    health_max_error_rate: float = 5.0
    health_max_response_ms: float = 2000.0
    health_min_throughput: float = 1.0
    health_min_availability: float = 99.0
    health_wait_seconds: int = 120
    auto_rollback: bool = True
    approval_required: bool = True
    smoke_path: str | None = None
    owner_team: str | None = None
    poc_email: str | None = None
    mail_cc: str | None = None
    enabled: bool = True
    row_number: int = field(default=0, compare=False)

    @property
    def key(self) -> str:
        return f"{self.app_name}:{self.environment}"

    def matches_branch(self, branch: str) -> bool:
        return branch == self.branch or fnmatch.fnmatchcase(branch, self.branch)

    def to_dict(self) -> dict[str, Any]:
        d = asdict(self)
        d.pop("row_number", None)
        return d

    def thresholds(self) -> dict[str, Any]:
        return {
            "gate": self.health_gate,
            "max_error_rate": self.health_max_error_rate,
            "max_response_ms": self.health_max_response_ms,
            "min_throughput": self.health_min_throughput,
            "min_availability": self.health_min_availability,
        }


@dataclass
class ValidationReport:
    targets: list[Target]
    errors: list[str]
    warnings: list[str]

    @property
    def ok(self) -> bool:
        return not self.errors

    def to_dict(self) -> dict[str, Any]:
        return {
            "ok": self.ok,
            "target_count": len(self.targets),
            "enabled_count": sum(1 for t in self.targets if t.enabled),
            "errors": self.errors,
            "warnings": self.warnings,
        }


# --------------------------------------------------------------------------- loading
def _clean(value: Any) -> Any:
    if value is None:
        return None
    if isinstance(value, str):
        value = value.strip()
        return value or None
    return value


def load_rows(path: str | Path) -> list[dict[str, Any]]:
    """Read raw rows from a CSV (primary) or XLSX management sheet."""
    p = Path(path)
    if not p.exists():
        raise SheetError(f"management sheet not found: {p}")
    suffix = p.suffix.lower()
    if suffix == ".csv":
        with p.open(newline="", encoding="utf-8-sig") as fh:
            reader = csv.DictReader(fh)
            if not reader.fieldnames:
                raise SheetError("management sheet has no header row")
            rows = []
            for raw in reader:
                if not any((v or "").strip() for v in raw.values() if isinstance(v, str)):
                    continue  # blank line
                rows.append({(k or "").strip().lower(): _clean(v) for k, v in raw.items()})
            return rows
    if suffix in (".xlsx", ".xlsm"):
        try:
            import openpyxl  # type: ignore
        except ImportError as exc:  # pragma: no cover - depends on env
            raise SheetError("openpyxl is required to read .xlsx sheets") from exc
        wb = openpyxl.load_workbook(p, read_only=True, data_only=True)
        ws = wb["applications"] if "applications" in wb.sheetnames else wb.worksheets[0]
        it = ws.iter_rows(values_only=True)
        try:
            header = [str(h or "").strip().lower() for h in next(it)]
        except StopIteration:
            raise SheetError("management sheet has no header row") from None
        rows = []
        for values in it:
            if values is None or all(v in (None, "") for v in values):
                continue
            rows.append({h: _clean(v) for h, v in zip(header, values) if h})
        wb.close()
        return rows
    raise SheetError(f"unsupported sheet format: {suffix} (use .csv or .xlsx)")


def _to_bool(value: Any) -> bool:
    if isinstance(value, bool):
        return value
    s = str(value).strip().lower()
    if s in ("true", "yes", "y", "1", "on"):
        return True
    if s in ("false", "no", "n", "0", "off"):
        return False
    raise ValueError(f"not a boolean: {value!r}")


def parse_kv(value: str | None) -> dict[str, str]:
    """Parse ``KEY=VAL;KEY2=VAL2`` (semicolon separated so it survives CSV)."""
    out: dict[str, str] = {}
    if not value:
        return out
    for part in str(value).split(";"):
        part = part.strip()
        if not part:
            continue
        if "=" not in part:
            raise ValueError(f"expected KEY=VALUE, got {part!r}")
        k, v = part.split("=", 1)
        out[k.strip()] = v.strip()
    return out


# --------------------------------------------------------------------------- validation
def _coerce_row(raw: dict[str, Any], row_no: int, errors: list[str]) -> dict[str, Any] | None:
    unknown = set(raw) - set(COLUMNS)
    if unknown:
        errors.append(f"row {row_no}: unknown column(s): {', '.join(sorted(unknown))}")
    data: dict[str, Any] = {}
    ok = True
    for col, default in COLUMNS.items():
        val = raw.get(col)
        if val is None:
            if default == "":
                errors.append(f"row {row_no}: '{col}' is required")
                ok = False
                continue
            data[col] = default
            continue
        try:
            if col in BOOL_COLUMNS:
                val = _to_bool(val)
            elif col in INT_COLUMNS:
                val = int(float(val))
            elif col in FLOAT_COLUMNS:
                val = float(val)
            else:
                val = str(val).strip()
                if isinstance(raw.get(col), float) and raw[col].is_integer():
                    val = str(int(raw[col]))  # xlsx numbers such as cpu=1.0
        except (TypeError, ValueError):
            errors.append(f"row {row_no}: '{col}' has invalid value {raw.get(col)!r}")
            ok = False
            continue
        data[col] = val
    return data if ok else None


def _validate_target(t: Target, errors: list[str], warnings: list[str]) -> None:
    r = f"row {t.row_number} ({t.app_name}/{t.environment})"

    def err(msg: str) -> None:
        errors.append(f"{r}: {msg}")

    if not RE_APP.match(t.app_name):
        err("app_name must be 3-63 chars of lowercase letters, digits and '-'")
    if not RE_REPOSITORY.match(t.repository):
        err(f"repository must be 'owner/name', got {t.repository!r}")
    if t.environment not in ENVIRONMENTS:
        err(f"environment must be one of {ENVIRONMENTS}")
    if t.deployment_type not in DEPLOYMENT_TYPES:
        err(f"deployment_type must be one of {DEPLOYMENT_TYPES}")
    if not RE_PROJECT.match(t.gcp_project_id):
        err(f"gcp_project_id {t.gcp_project_id!r} is not a valid GCP project id")
    if not RE_REGION.match(t.region):
        err(f"region {t.region!r} is not a valid GCP region")
    if not RE_SERVICE.match(t.service_name):
        err("service_name must be lowercase letters, digits, '-' (max 49 chars, start with a letter)")
    if not RE_WIF.match(t.wif_provider):
        err(
            "wif_provider must be the full resource name "
            "projects/<NUMBER>/locations/global/workloadIdentityPools/<POOL>/providers/<PROVIDER>"
        )
    if not RE_SA.match(t.deployer_service_account):
        err("deployer_service_account must be a service account e-mail (...iam.gserviceaccount.com)")
    if t.runtime_service_account and not RE_SA.match(t.runtime_service_account):
        err("runtime_service_account must be a service account e-mail")
    if t.health_gate not in HEALTH_GATES:
        err(f"health_gate must be one of {HEALTH_GATES}")
    if not RE_MEMORY.match(t.memory):
        err("memory must look like 512Mi or 1Gi")
    if t.min_instances < 0 or t.max_instances < 1 or t.min_instances > t.max_instances:
        err("min_instances/max_instances are inconsistent")
    if not 0 <= t.health_max_error_rate <= 100:
        err("health_max_error_rate is a percentage between 0 and 100")
    if not 0 <= t.health_min_availability <= 100:
        err("health_min_availability is a percentage between 0 and 100")
    if t.health_wait_seconds < 0 or t.health_wait_seconds > 1800:
        err("health_wait_seconds must be between 0 and 1800")
    if t.poc_email and not RE_EMAIL.match(t.poc_email):
        err(f"poc_email {t.poc_email!r} is not a valid e-mail address")
    for cc in [x.strip() for x in re.split(r"[;,]", t.mail_cc or "") if x.strip()]:
        if not RE_EMAIL.match(cc):
            err(f"mail_cc entry {cc!r} is not a valid e-mail address")
    if t.smoke_path and not t.smoke_path.startswith("/"):
        err("smoke_path must start with '/'")

    if t.deployment_type == "cloud_run":
        if not t.artifact_registry:
            err("artifact_registry is required for cloud_run (e.g. us-central1-docker.pkg.dev/<project>/<repo>)")
        elif not RE_AR.match(t.artifact_registry):
            err("artifact_registry must look like <region>-docker.pkg.dev/<project>/<repository>")
    if t.deployment_type == "cloud_function":
        if not t.runtime:
            err("runtime is required for cloud_function (e.g. python312, nodejs20)")
        if not t.entry_point:
            err("entry_point is required for cloud_function")
        if t.trigger_type not in TRIGGER_TYPES:
            err(f"trigger_type must be one of {TRIGGER_TYPES}")
        if t.trigger_type in ("topic", "bucket") and not t.trigger_value:
            err(f"trigger_value is required when trigger_type={t.trigger_type}")
        if len(t.service_name) > 49:
            err("cloud function names must be at most 49 characters for gen2 functions")

    try:
        env = parse_kv(t.env_vars)
        for k in env:
            if not RE_ENV_KEY.match(k):
                err(f"env_vars key {k!r} must be UPPER_SNAKE_CASE")
            if SENSITIVE_KEY.search(k):
                err(f"env_vars key {k!r} looks sensitive: move it to secret_env (Secret Manager reference)")
    except ValueError as exc:
        err(f"env_vars: {exc}")
    try:
        for k, ref in parse_kv(t.secret_env).items():
            if not RE_ENV_KEY.match(k):
                err(f"secret_env key {k!r} must be UPPER_SNAKE_CASE")
            if not RE_SECRET_REF.match(ref):
                err(f"secret_env {k} must reference a Secret Manager secret as <secret-name>:<version|latest>")
    except ValueError as exc:
        err(f"secret_env: {exc}")

    # Production guard rails.
    if t.environment == "production":
        if t.branch not in PRODUCTION_BRANCHES:
            err(f"production deployments are only allowed from {PRODUCTION_BRANCHES}, got {t.branch!r}")
        if not t.approval_required:
            err("approval_required must be true for production")
        if t.allow_unauthenticated:
            warnings.append(f"{r}: production service allows unauthenticated access")
        if t.health_gate == "off":
            warnings.append(f"{r}: health gate is off for a production service")
    if t.newrelic_app_name and not t.newrelic_account_id:
        err("newrelic_account_id is required when newrelic_app_name is set")
    if not t.newrelic_app_name and t.health_gate != "off":
        warnings.append(f"{r}: no newrelic_app_name, post-deployment health check will be SKIPPED")
    if not t.poc_email:
        warnings.append(f"{r}: no poc_email")


def validate_rows(rows: Iterable[dict[str, Any]]) -> ValidationReport:
    errors: list[str] = []
    warnings: list[str] = []
    targets: list[Target] = []
    for idx, raw in enumerate(rows, start=2):  # row 1 is the header
        data = _coerce_row(raw, idx, errors)
        if data is None:
            continue
        if not data.get("github_environment"):
            data["github_environment"] = data["environment"]
        t = Target(**data, row_number=idx)
        _validate_target(t, errors, warnings)
        targets.append(t)

    # Duplicates and ambiguity.
    seen_keys: dict[str, int] = {}
    seen_service: dict[tuple, int] = {}
    seen_route: dict[tuple, int] = {}
    for t in targets:
        if t.key in seen_keys:
            errors.append(f"row {t.row_number}: duplicate app_name/environment {t.key} (also row {seen_keys[t.key]})")
        seen_keys.setdefault(t.key, t.row_number)
        svc = (t.gcp_project_id, t.region, t.service_name)
        if svc in seen_service:
            errors.append(
                f"row {t.row_number}: service {'/'.join(svc)} already used by row {seen_service[svc]}"
            )
        seen_service.setdefault(svc, t.row_number)
        route = (t.repository.lower(), t.branch, t.app_name)
        if route in seen_route:
            errors.append(f"row {t.row_number}: repository/branch/app combination duplicated (row {seen_route[route]})")
        seen_route.setdefault(route, t.row_number)
    return ValidationReport(targets=targets, errors=errors, warnings=warnings)


def load_and_validate(path: str | Path) -> ValidationReport:
    return validate_rows(load_rows(path))


# --------------------------------------------------------------------------- resolution
class ResolutionError(Exception):
    pass


def resolve(
    targets: Iterable[Target],
    repository: str,
    branch: str | None,
    app_name: str | None = None,
    environment: str | None = None,
) -> Target | None:
    """Pick the single enabled target for repository+branch.

    Returns ``None`` when nothing matches (the branch is simply not deployable).
    Raises :class:`ResolutionError` when the match is ambiguous or disabled.
    ``branch=None`` matches any branch (used by rollbacks, which select by environment).
    """
    repo = repository.lower()
    candidates = [t for t in targets if t.repository.lower() == repo
                  and (branch is None or t.matches_branch(branch))]
    if app_name:
        candidates = [t for t in candidates if t.app_name == app_name]
    if environment:
        candidates = [t for t in candidates if t.environment == environment]
    if not candidates:
        return None
    # An exact branch match wins over a glob match.
    exact = [t for t in candidates if branch is not None and t.branch == branch]
    if exact:
        candidates = exact
    enabled = [t for t in candidates if t.enabled]
    if not enabled:
        raise ResolutionError(
            f"{repository}@{branch} matches only disabled targets: "
            + ", ".join(t.key for t in candidates)
        )
    if len(enabled) > 1:
        raise ResolutionError(
            f"{repository}@{branch} matches several targets ({', '.join(t.key for t in enabled)}); "
            "pass app_name to choose one"
        )
    return enabled[0]


def dumps(obj: Any) -> str:
    return json.dumps(obj, indent=2, sort_keys=True, default=str)
