"""Static checks of the GitHub Actions workflows (complements actionlint in platform CI):
every inputs/secrets/needs/steps reference resolves, and callers match the reusable interface."""
import re

import pytest
import yaml

from conftest import ROOT

REUSABLE = {p.name: p for p in (ROOT / ".github" / "workflows").glob("reusable-*.yml")}
CALLERS = list((ROOT / "templates").glob("*/.github/workflows/*.yml"))
EXPR = re.compile(r"\$\{\{(.*?)\}\}", re.S)


def load(p):
    data = yaml.safe_load(p.read_text())
    data["on"] = data.pop(True, data.get("on"))  # PyYAML parses `on:` as True
    return data


def exprs(node):
    if isinstance(node, dict):
        for v in node.values():
            yield from exprs(v)
    elif isinstance(node, list):
        for v in node:
            yield from exprs(v)
    elif isinstance(node, str):
        yield from EXPR.findall(node)


@pytest.mark.parametrize("name", sorted(REUSABLE))
def test_reusable_references_resolve(name):
    wf = load(REUSABLE[name])
    call = wf["on"]["workflow_call"]
    inputs, secrets = set(call.get("inputs", {})), set(call.get("secrets", {})) | {"GITHUB_TOKEN"}
    jobs = wf["jobs"]
    for job_id, job in jobs.items():
        step_ids = {s["id"] for s in job.get("steps", []) if "id" in s}
        needs = job.get("needs", [])
        needs = [needs] if isinstance(needs, str) else needs
        for e in exprs(job):
            for i in re.findall(r"inputs\.([A-Za-z_]+)", e):
                assert i in inputs, f"{name}/{job_id}: unknown input {i}"
            for s in re.findall(r"secrets\.([A-Za-z_]+)", e):
                assert s in secrets, f"{name}/{job_id}: undeclared secret {s}"
            for j, out in re.findall(r"needs\.([A-Za-z_-]+)\.outputs\.([A-Za-z_]+)", e):
                assert j in needs, f"{name}/{job_id}: needs.{j} without needs"
                assert out in jobs[j].get("outputs", {}), f"{name}/{job_id}: {j} has no output {out}"
            for sid in re.findall(r"steps\.([A-Za-z_-]+)\.", e):
                assert sid in step_ids, f"{name}/{job_id}: unknown step id {sid}"
        if "id-token" in str(job.get("permissions", {})) or any("google-github-actions/auth" in str(s.get("uses", ""))
                                                                 for s in job.get("steps", [])):
            assert job.get("permissions", {}).get("id-token") == "write", f"{name}/{job_id} needs id-token: write"
    for k, v in call.get("outputs", {}).items():
        for j, out in re.findall(r"jobs\.([A-Za-z_-]+)\.outputs\.([A-Za-z_]+)", v["value"]):
            assert out in jobs[j]["outputs"], f"{name}: workflow output {k} -> missing {j}.{out}"


def test_resolve_step_outputs_exist():
    """Outputs the workflows read from the resolve step are produced by resolve_target.py."""
    src = (ROOT / "deploy" / "resolve_target.py").read_text()
    produced = set(re.findall(r'"([a-z_]+)"', src.split("OUTPUT_FIELDS = (")[1].split(")")[0]))
    produced |= {"matched", "mode", "reason", "target_json", "auto_rollback", "concurrency_key"}
    for p in REUSABLE.values():
        for out in re.findall(r"steps\.target\.outputs\.([a-z_]+)", p.read_text()):
            assert out in produced, f"{p.name}: resolve_target.py does not emit {out}"


def test_deploy_step_outputs_exist():
    produced = set()
    for script in ("deploy-cloud-run.sh", "deploy-cloud-function.sh"):
        produced |= set(re.findall(r"set_output ([a-z_]+)", (ROOT / "deploy" / script).read_text()))
    text = REUSABLE["reusable-deploy.yml"].read_text()
    for out in re.findall(r"steps\.deploy\.outputs\.([a-z_]+)", text):
        assert out in produced, f"deploy scripts do not emit {out}"
    health = set(re.findall(r'out\("([a-z_]+)"', (ROOT / "deploy" / "health_gate.py").read_text()))
    for out in re.findall(r"steps\.health\.outputs\.([a-z_]+)", text):
        assert out in health
    rb = set(re.findall(r"set_output ([a-z_]+)", (ROOT / "deploy" / "rollback.sh").read_text()))
    for out in re.findall(r"steps\.rollback\.outputs\.([a-z_]+)", REUSABLE["reusable-rollback.yml"].read_text()):
        assert out in rb


@pytest.mark.parametrize("path", CALLERS, ids=lambda p: f"{p.parent.parent.parent.name}/{p.name}")
def test_callers_match_reusable_interface(path):
    wf = load(path)
    for job in wf["jobs"].values():
        target = job["uses"].split("/.github/workflows/")[1].split("@")[0]
        reusable = load(REUSABLE[target])
        call = reusable["on"]["workflow_call"]
        # the caller must grant at least what the reusable workflow's jobs request
        granted = dict(wf.get("permissions") or {}, **(job.get("permissions") or {}))
        for rjob in reusable["jobs"].values():
            for perm, val in (rjob.get("permissions") or {}).items():
                if val == "write":
                    assert granted.get(perm) == "write", f"{path}: caller must grant {perm}: write for {target}"
        declared = call.get("inputs", {})
        for k in job.get("with", {}):
            assert k in declared, f"{path}: unknown input {k} for {target}"
        for k, spec in declared.items():
            if spec.get("required"):
                assert k in job.get("with", {}), f"{path}: required input {k} missing"
        for k in job.get("secrets", {}):
            assert k in call.get("secrets", {}), f"{path}: secret {k} not declared by {target}"
