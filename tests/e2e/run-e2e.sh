#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables are read inside the eval'd check expressions
# End-to-end test of the multi-repository patch pipeline:
#   local bare git repositories act as GitHub remotes, tests/e2e/stubs/gh records pull requests,
#   tests/acs_mock.py verifies the ACS HMAC signature and records every e-mail.
# Dependency updates use the real npm and PyPI registries (network required).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
T="$(mktemp -d "${TMPDIR:-/tmp}/patch-e2e.XXXXXX")"
PASS=0 FAIL=0
check() { if eval "$2"; then PASS=$((PASS + 1)); printf '  PASS %s\n' "$1"; else FAIL=$((FAIL + 1)); printf '  FAIL %s\n       %s\n' "$1" "$2"; fi; }
cleanup() { [[ -n "${MOCK_PID:-}" ]] && kill "$MOCK_PID" 2>/dev/null; [[ $FAIL -eq 0 ]] && rm -rf "$T"; }
trap cleanup EXIT
export GIT_AUTHOR_NAME=tester GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=tester GIT_COMMITTER_EMAIL=t@example.com NO_COLOR=1

make_remote() { # name branch setup-function
  local name="$1" branch="$2" fn="$3" w="$T/work-$1"
  mkdir -p "$w" && (cd "$w" && git init -q -b "$branch" && "$fn" && git add -A && git commit -qm init) >/dev/null
  git clone -q --bare "$w" "$T/remotes/$name.git"
  git -C "$T/remotes/$name.git" symbolic-ref HEAD "refs/heads/$branch"
}
repo2() {
  mkdir -p web api
  printf '{\n  "name": "web",\n  "version": "1.0.0",\n  "dependencies": {\n    "dayjs": "1.10.0"\n  }\n}\n' > web/package.json
  (cd web && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null 2>&1)
  printf 'six==1.15.0\nrequests==2.25.0\n' > api/requirements.txt
  printf '# Repo-2\n' > README.md
}
repo3() { printf 'requests==2.25.0\n' > requirements.txt; }
repo5() { printf 'six==1.15.0\n' > requirements.txt; }
mkdir -p "$T/remotes"
make_remote Repo-2 main repo2
make_remote Repo-3 master repo3
make_remote Repo-5 develop repo5

cat > "$T/repositories.csv" <<CSV
repository_name,repository_owner,repository_url,default_branch,level,only,include,exclude,exclude_deps,run_tests,reviewers,poc_name,poc_email,mail_cc,enabled
Repo-2,acme-org,file://$T/remotes/Repo-2.git,main,,,,,,false,orders-lead,Asha Patel,Asha.Patel@Acme.example,orders-team@acme.example;ASHA.PATEL@acme.example;qa@acme.example,true
Repo-3,acme-org,file://$T/remotes/Repo-3.git,auto,,,,,,false,,Rahul Mehta,rahul.mehta@acme.example,,true
Repo-5,acme-org,file://$T/remotes/Repo-5.git,auto,,,,,,false,,Neha Shah,neha.shah@acme.example,,true
Repo-6,acme-org,file://$T/remotes/does-not-exist.git,main,,,,,,false,,Vikram Rao,vikram.rao@acme.example,,true
CSV
cat > "$T/email-config.json" <<JSON
{"subject_prefix": "[Auto Patch]", "manager_to": ["ConsumerX_Lead@accenture.com"],
 "all_mail_cc": ["lead@acme.example", "LEAD@acme.example", "consumerx_lead@accenture.com", "", "manager@acme.example"]}
JSON

PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
KEY="$(python3 -c 'import base64,os; print(base64.b64encode(os.urandom(32)).decode())')"
python3 "$ROOT/tests/acs_mock.py" "$PORT" "$KEY" "$T/mails.jsonl" & MOCK_PID=$!
sleep 1
export ACS_HOST="http://127.0.0.1:$PORT" ACS_KEY="$KEY" ACS_FROM="DoNotReply@test.azurecomm.net"
export GH_STUB_DB="$T/gh.json" PATH="$HERE/stubs:$PATH" GH_TOKEN="" PATCH_EXECUTION_ID="run-1001"
mails() { [[ -f "$T/mails.jsonl" ]] && wc -l < "$T/mails.jsonl" | tr -d ' ' || echo 0; }
pr_count() { python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["prs"]))' "$GH_STUB_DB"; }
q() { python3 -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }
py() { T="$T" D="$(date +%d-%m-%Y)" GH_STUB_DB="$GH_STUB_DB" python3 -c "
import json, os, sys, zipfile
T, D = os.environ['T'], os.environ['D']
def jl(p): return json.load(open(p))
def mails(f='mails.jsonl'): return [json.loads(l)['message'] for l in open(os.path.join(T, f))]
def addrs(m, k): return [r['address'] for r in m['recipients'][k]]
sys.exit(0 if ($1) else 1)"; }
c_reviewers() { py "'orders-lead' in jl(os.environ['GH_STUB_DB'])['prs'][0]['reviewers']"; }
c_excel() { py "__import__('openpyxl').load_workbook(T + '/out/summary/summary-patch-version-update-report.xlsx').sheetnames == ['Repository Summary', 'Package Details', 'Execution Summary']"; }
c_summary_rcpt() { py "addrs(mails()[6], 'to') == ['consumerx_lead@accenture.com'] and addrs(mails()[6], 'cc') == ['lead@acme.example', 'manager@acme.example']"; }
c_summary_att() { py "sorted(a['name'].rsplit('.', 1)[1] for a in mails()[6]['attachments']) == ['txt', 'xlsx', 'zip']"; }
c_repo_mail() { py "addrs(mails()[0], 'to') == ['asha.patel@acme.example'] and addrs(mails()[0], 'cc') == ['orders-team@acme.example', 'qa@acme.example'] and [a['name'] for a in mails()[0]['attachments']] == ['Repo-2-patch-updated-report-%s.txt' % D]"; }
c_big() { py "jl(T + '/big.json')['dropped_attachments'] == ['big.zip'] and jl(T + '/big.json')['status'] == 'Succeeded'"; }
c_excel_rows() { py "[r[0].value for r in __import__('openpyxl').load_workbook(T + '/out/summary/summary-patch-version-update-report.xlsx')['Repository Summary'].iter_rows(min_row=2)] == ['Repo-2', 'Repo-3', 'Repo-5', 'Repo-6']"; }

echo "== run 1: patch level, 4 repositories (2 good, 1 develop default branch, 1 unreachable)"
bash "$ROOT/scripts/patch-all.sh" --repos "$T/repositories.csv" --email-config "$T/email-config.json" --out "$T/out" --level patch \
  > "$T/run1.log" 2>&1; RC=$?
check "exit 1 because two repositories failed" '[[ $RC == 1 ]]'
check "Repo-2 SUCCESS with PR" '[[ $(q "$T/out/results/Repo-2.json" "d[\"status\"]") == SUCCESS && -n $(q "$T/out/results/Repo-2.json" "d[\"pr_url\"]") ]]'
check "Repo-3 (master) SUCCESS" '[[ $(q "$T/out/results/Repo-3.json" "d[\"status\"]+d[\"default_branch\"]") == SUCCESSmaster ]]'
check "Repo-5 rejected: default branch develop" '[[ $(q "$T/out/results/Repo-5.json" "d[\"status\"]") == ERROR ]] && grep -q "main/master only" "$T/out/results/Repo-5.json"'
check "Repo-6 unreachable -> ERROR, others continued" '[[ $(q "$T/out/results/Repo-6.json" "d[\"status\"]") == ERROR ]]'
check "patch branch pushed, main untouched" '[[ $(git -C "$T/remotes/Repo-2.git" rev-list --count main..security_version_fix_patch) == 1 && $(git -C "$T/remotes/Repo-2.git" rev-list --count main) == 1 ]]'
check "only manifest/lock files in the patch commit" '[[ "$(git -C "$T/remotes/Repo-2.git" diff --name-only main security_version_fix_patch | sort | tr "\n" " ")" == "api/requirements.txt web/package-lock.json web/package.json " ]]'
check "patch level honoured (dayjs 1.10.x, six 1.15.x)" 'git -C "$T/remotes/Repo-2.git" show security_version_fix_patch:web/package.json | grep -q "\"dayjs\": \"1.10." && git -C "$T/remotes/Repo-2.git" show security_version_fix_patch:api/requirements.txt | grep -q "^six==1.15."'
check "2 pull requests, against main and master" '[[ $(pr_count) == 2 ]] && [[ $(q "$GH_STUB_DB" "\",\".join(sorted(p[\"base\"] for p in d[\"prs\"]))") == main,master ]]'
check "reviewers requested" c_reviewers
check "PR body has dependency details" '[[ $(q "$GH_STUB_DB" "\"dayjs\" in d[\"prs\"][0][\"body\"]") == True ]]'
D="$(date +%d-%m-%Y)"
check "repo TXT report named Repo-2-patch-updated-report-$D.txt" '[[ -s "$T/out/reports/Repo-2/Repo-2-patch-updated-report-$D.txt" ]] && grep -q "Pull Request URL" "$T/out/reports/Repo-2/Repo-2-patch-updated-report-$D.txt"'
check "failure report for an errored repo" 'grep -q "FAILURE DETAILS" "$T/out/reports/Repo-6/Repo-6-patch-updated-report-$D.txt"'
check "consolidated TXT summary" '[[ -s "$T/out/summary/All-repo-auto-patch-update-summery-$D.txt" ]] && grep -q "Total repository count        : 4" "$T/out/summary/All-repo-auto-patch-update-summery-$D.txt"'
check "consolidated TXT has no per-repository dependency details" '! grep -q "dayjs" "$T/out/summary/All-repo-auto-patch-update-summery-$D.txt"'
check "Excel with 3 worksheets" c_excel
check "Excel Repository Summary has every repository" c_excel_rows
check "ZIP keeps reports/<Repo>/ structure" 'python3 -c "import zipfile,sys; n=zipfile.ZipFile(sys.argv[1]).namelist(); sys.exit(0 if len(n)==4 and all(x.startswith(\"reports/Repo-\") for x in n) else 1)" "$T/out/artifacts/repository-reports.zip"'
check "7 e-mails accepted (signature verified): 2 repo + 2x(repo+failure) + 1 summary" '[[ $(mails) == 7 ]]'
check "summary: To=consumerx_lead only, CC lowercased, de-duplicated, To removed, empty dropped" c_summary_rcpt
check "summary attachments: Excel, TXT, ZIP" c_summary_att
check "Repo-2 e-mail: To POC, CC without the POC duplicate, report attached" c_repo_mail
check "separate FAILURE e-mail for failed repositories" '[[ $(grep -c "\[FAILURE\]" "$T/mails.jsonl") == 2 ]]'
check "delivery status recorded in results" '[[ $(q "$T/out/results/Repo-2.json" "d[\"email\"][\"repo\"][\"status\"]") == Succeeded ]]'

echo "== run 2: re-run of the same execution (retry) - no duplicates anywhere"
P2_BEFORE="$(git -C "$T/remotes/Repo-2.git" rev-parse security_version_fix_patch)"
bash "$ROOT/scripts/patch-all.sh" --repos "$T/repositories.csv" --email-config "$T/email-config.json" --out "$T/out" --level patch \
  > "$T/run2.log" 2>&1
check "no duplicate pull requests" '[[ $(pr_count) == 2 ]]'
check "existing PR updated instead" '[[ $(q "$GH_STUB_DB" "d[\"prs\"][0][\"edits\"]") -ge 1 ]]'
check "branch not pushed again (same changes)" '[[ $(git -C "$T/remotes/Repo-2.git" rev-parse security_version_fix_patch) == "$P2_BEFORE" ]] && grep -q "not pushing again" "$T/out/reports/Repo-2/patch-run.log"'
check "no duplicate e-mails for the same execution" '[[ $(mails) == 7 ]] && grep -q DUPLICATE_SKIPPED "$T/out/artifacts/execution-results.json"'

echo "== run 3: main moved on -> branch rebuilt from the new main"
w="$T/work-Repo-2"; (cd "$w" && echo "change" >> README.md && git commit -qam "feature" && git push -q "$T/remotes/Repo-2.git" main)
PATCH_EXECUTION_ID=run-1002 bash "$ROOT/scripts/patch-all.sh" --repos "$T/repositories.csv" --email-config "$T/email-config.json" \
  --out "$T/out3" --level patch --only Repo-2 > "$T/run3.log" 2>&1
check "patch branch rebased on the new main (1 commit ahead, contains feature)" '[[ $(git -C "$T/remotes/Repo-2.git" rev-list --count main..security_version_fix_patch) == 1 && $(git -C "$T/remotes/Repo-2.git" rev-list --count security_version_fix_patch..main) == 0 ]]'
check "still one PR for Repo-2" '[[ $(pr_count) == 2 ]]'
check "new execution -> new e-mails (repo + summary)" '[[ $(mails) == 9 ]]'

echo "== run 4: dry run - nothing pushed, e-mail previews only"
SHA_BEFORE="$(git -C "$T/remotes/Repo-3.git" rev-parse security_version_fix_patch 2>/dev/null)"
PATCH_EXECUTION_ID=run-1003 bash "$ROOT/scripts/patch-all.sh" --repos "$T/repositories.csv" --email-config "$T/email-config.json" \
  --out "$T/out4" --level minor --only Repo-3 --dry-run --email-dry-run > "$T/run4.log" 2>&1; RC=$?
check "dry run OK" '[[ $RC == 0 && $(q "$T/out4/results/Repo-3.json" "d[\"status\"]") == DRY_RUN ]]'
check "remote untouched" '[[ -n "$SHA_BEFORE" && $(git -C "$T/remotes/Repo-3.git" rev-parse security_version_fix_patch) == "$SHA_BEFORE" ]]'
check "planned updates reported" '[[ $(q "$T/out4/results/Repo-3.json" "d[\"counts\"][\"planned\"]") -ge 1 ]]'
check "e-mail previews written, nothing sent" '[[ $(mails) == 9 && -s "$T/out4/email-preview/run-1003_Repo-3_repo.json" ]]'

echo "== e-mail client: retries, wrong key, missing config"
kill "$MOCK_PID"; wait "$MOCK_PID" 2>/dev/null
python3 "$ROOT/tests/acs_mock.py" "$PORT" "$KEY" "$T/mails2.jsonl" 2 & MOCK_PID=$!; sleep 1
python3 "$ROOT/scripts/acs_email.py" --to a@b.example --subject retry --text t > "$T/retry.json" 2>&1
check "503 + Retry-After retried until Succeeded" '[[ $(q "$T/retry.json" "d[\"status\"]") == Succeeded ]]'
ACS_KEY="$(python3 -c 'import base64,os; print(base64.b64encode(os.urandom(32)).decode())')" python3 "$ROOT/scripts/acs_email.py" --to a@b.example --subject x --text t > "$T/bad.txt" 2>&1
check "wrong access key -> clear credential error" '[[ $? != 0 ]] && grep -q "rejected the credentials" "$T/bad.txt"'
(unset ACS_HOST ACS_KEY; python3 "$ROOT/scripts/notify.py" --email-config "$T/email-config.json" repo --result "$T/out/results/Repo-3.json" > "$T/nocfg.txt" 2>&1)
check "missing ACS settings -> warning, NOT_CONFIGURED, exit 0" '[[ $? == 0 ]] && grep -q "ACS_HOST, ACS_KEY and ACS_FROM" "$T/nocfg.txt"'
python3 -c "open('$T/big.zip','wb').write(__import__('os').urandom(8*1024*1024))"
python3 "$ROOT/scripts/acs_email.py" --to a@b.example --subject big --text t --attach "$T/big.zip" --attach "$T/out/summary/All-repo-auto-patch-update-summery-$D.txt" > "$T/big.json" 2>&1
check "oversized attachment dropped and noted, message still sent" c_big
python3 "$ROOT/scripts/acs_email.py" --to a@b.example --subject x --text t --attach "$ROOT/README.md" > "$T/type.txt" 2>&1
check "disallowed attachment type rejected before sending" 'grep -q "not in the allowed list" "$T/type.txt"'

echo
echo "passed: $PASS  failed: $FAIL  (work: $T)"
[[ $FAIL -eq 0 ]]
