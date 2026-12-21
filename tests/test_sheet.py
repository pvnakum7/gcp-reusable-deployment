import copy

import pytest

from cdp.core.sheet import ResolutionError, load_and_validate, load_rows, resolve, validate_rows
from conftest import ROOT

SHEET = ROOT / "config" / "deploy-targets.csv"


def base_rows():
    return load_rows(SHEET)


def errors_for(mutate):
    rows = base_rows()
    mutate(rows)
    return validate_rows(rows).errors


def test_sample_sheet_is_valid():
    r = load_and_validate(SHEET)
    assert r.ok, r.errors
    assert len(r.targets) == 10
    assert {t.deployment_type for t in r.targets} == {"cloud_run", "cloud_run_source", "cloud_function"}


def test_cloud_run_source_needs_no_registry():
    t = [x for x in load_and_validate(SHEET).targets if x.deployment_type == "cloud_run_source"]
    assert t and all(x.artifact_registry is None for x in t)


def test_mail_cc_validated():
    errs = errors_for(lambda rows: rows[0].__setitem__("mail_cc", "ok@acme.example;not-an-email"))
    assert any("mail_cc entry 'not-an-email'" in e for e in errs)


def test_xlsx_matches_csv():
    csv_t = [t.to_dict() for t in load_and_validate(SHEET).targets]
    xlsx_t = [t.to_dict() for t in load_and_validate(ROOT / "config" / "deploy-targets.xlsx").targets]
    assert csv_t == xlsx_t


@pytest.mark.parametrize("field,value,needle", [
    ("gcp_project_id", "Bad_Project", "not a valid GCP project id"),
    ("region", "mars", "not a valid GCP region"),
    ("wif_provider", "github", "wif_provider must be the full resource name"),
    ("deployer_service_account", "me@gmail.com", "deployer_service_account"),
    ("environment", "prod", "environment must be one of"),
    ("deployment_type", "gke", "deployment_type must be one of"),
    ("poc_email", "not-an-email", "poc_email"),
    ("env_vars", "DB_PASSWORD=hunter2", "looks sensitive"),
    ("secret_env", "API_KEY=plainvalue", "Secret Manager"),
    ("artifact_registry", None, "artifact_registry is required"),
    ("memory", "lots", "memory must look like"),
])
def test_field_validation(field, value, needle):
    def m(rows):
        rows[0][field] = value
    errs = errors_for(m)
    assert any(needle in e for e in errs), errs


def test_required_column_missing():
    errs = errors_for(lambda rows: rows[0].__setitem__("service_name", None))
    assert any("'service_name' is required" in e for e in errs)


def test_production_guard_rails():
    def m(rows):
        rows[0]["branch"] = "develop"
        rows[0]["approval_required"] = "false"
    errs = errors_for(m)
    assert any("only allowed from" in e for e in errs)
    assert any("approval_required must be true" in e for e in errs)


def test_function_requirements():
    def m(rows):
        fn = next(r for r in rows if r["deployment_type"] == "cloud_function")
        fn["runtime"] = None
        fn["entry_point"] = None
    errs = errors_for(m)
    assert any("runtime is required" in e for e in errs)
    assert any("entry_point is required" in e for e in errs)


def test_duplicates_detected():
    def m(rows):
        rows.append(copy.deepcopy(rows[0]))
    errs = errors_for(m)
    assert any("duplicate app_name/environment" in e for e in errs)
    assert any("already used by row" in e for e in errs)


def test_unknown_column_flagged():
    errs = errors_for(lambda rows: rows[0].__setitem__("password", "x"))
    assert any("unknown column" in e for e in errs)


def test_resolve_by_branch():
    targets = load_and_validate(SHEET).targets
    assert resolve(targets, "acme-org/orders-api", "main").environment == "production"
    assert resolve(targets, "ACME-ORG/Orders-API", "develop").environment == "non-production"
    assert resolve(targets, "acme-org/catalog-api", "release/2.4").service_name == "catalog-api-staging"
    assert resolve(targets, "acme-org/orders-api", "feature/x") is None
    assert resolve(targets, "acme-org/unknown", "main") is None


def test_resolve_disabled_raises():
    targets = load_and_validate(SHEET).targets
    with pytest.raises(ResolutionError, match="disabled"):
        resolve(targets, "acme-org/reports-api", "develop")


def test_resolve_ambiguous_and_app_name():
    rows = base_rows()
    extra = copy.deepcopy(rows[1])  # orders-api develop
    extra.update(app_name="orders-worker", service_name="orders-worker")
    rows.append(extra)
    targets = validate_rows(rows).targets
    with pytest.raises(ResolutionError, match="several targets"):
        resolve(targets, "acme-org/orders-api", "develop")
    assert resolve(targets, "acme-org/orders-api", "develop", app_name="orders-worker").service_name == "orders-worker"


def test_resolve_any_branch_for_rollback():
    targets = load_and_validate(SHEET).targets
    t = resolve(targets, "acme-org/orders-api", None, environment="production")
    assert t.branch == "main"
