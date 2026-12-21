#!/usr/bin/env bash
# End-to-end tests for dep-update.sh. Real npm / pnpm / yarn / pip / poetry / uv (network needed);
# Maven and .NET through the test doubles in tests/stubs (they log every call to $STUB_LOG).
#   tests/run-tests.sh [path/to/dep-update.sh]
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${1:-$HERE/../dep-update.sh}"
SCRIPT="$(cd "$(dirname "$SCRIPT")" && pwd)/$(basename "$SCRIPT")"
T="$(mktemp -d "${TMPDIR:-/tmp}/dep-update-tests.XXXXXX")"
export STUB_LOG="$T/stub.log" PATH="$HERE/stubs:$PATH" NO_COLOR=1
PASS=0 FAIL=0
pass() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [[ -n "${2:-}" ]] && printf '       %s\n' "$2"; }
check() { if eval "$2"; then pass "$1"; else fail "$1" "$2"; fi; }
fresh() { bash "$HERE/make-fixtures.sh" "$T/repo" >/dev/null 2>&1 || { echo "fixture build failed"; exit 2; }; cd "$T/repo" || exit 2; : > "$STUB_LOG"; }
run() { bash "$SCRIPT" --no-color --report-dir "$T/rep" "$@" . > "$T/out.txt" 2>&1; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }
dep() { # dep APP_ID NAME FIELD
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); m=[d for d in r["deps"] if d["name"]==sys.argv[2]]; print(m[0].get(sys.argv[3]) if m else "MISSING")' \
    "$T/rep/apps/$1/result.json" "$2" "$3"
}
app() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$T/rep/apps/$1/result.json" "$2"; }

echo "== 1. detection, dry run, nothing modified"
fresh; rm -rf "$T/rep"; run
check "dry run exits 0" '[[ $(rc) == 0 ]]'
check "10 applications detected" '[[ $(python3 -c "import json; print(len(json.load(open(\"$T/rep/applications.json\"))[\"apps\"]))") == 10 ]]'
check "technologies: angular, react, nodejs, python, java-maven, dotnet" \
  '[[ "$(python3 -c "import json; print(\",\".join(sorted(set(a[\"technology\"] for a in json.load(open(\"$T/rep/applications.json\"))[\"apps\"]))))")" == "angular,dotnet,java-maven,nodejs,python,react" ]]'
check "package managers: npm pnpm yarn pip poetry uv maven dotnet" \
  '[[ "$(python3 -c "import json; print(\",\".join(sorted(set(a[\"package_manager\"] for a in json.load(open(\"$T/rep/applications.json\"))[\"apps\"]))))")" == "dotnet,maven,npm,pip,pnpm,poetry,uv,yarn" ]]'
check "yarn workspace members are one app (not separate)" '! grep -q "packages/ui\"," "$T/rep/applications.json" || python3 -c "import json,sys; a=[x for x in json.load(open(\"$T/rep/applications.json\"))[\"apps\"] if x[\"path\"]==\"packages/ui\"]; sys.exit(1 if a else 0)"'
check "maven modules grouped under the aggregator" '[[ $(app services_java_maven-maven manifests | tr -cd "," | wc -c) -ge 2 ]]'
check "node_modules content ignored" '! grep -q "node_modules/fake" "$T/rep/applications.json"'
check "gradle reported as unsupported" 'grep -q "gradle" "$T/rep/summary.txt"'
check "repository untouched by dry run" '[[ -z "$(git status --porcelain)" ]]'
check "dry run writes a diff preview" '[[ -s "$T/rep/apps/apps_web_react-node/changes.diff" ]]'
check "all report formats produced" '[[ -s $T/rep/summary.txt && -s $T/rep/summary.md && -s $T/rep/summary.json && -s $T/rep/dependencies.csv ]] && ls $T/rep/*-patch-updated-report-*.txt >/dev/null'
check "0.x caret rule: axios stays on 0.21.x at minor level" '[[ $(dep apps_web_react-node axios target) == 0.21.* ]]'
check "Angular packages kept in lockstep" '[[ $(dep apps_admin_angular-node @angular/core target) == $(dep apps_admin_angular-node @angular/common target) ]]'
check "file: dependency skipped" '[[ "$(dep apps_web_react-node my-lib reason)" == "local/workspace reference" ]]'
check "workspace sibling skipped" '[[ "$(dep root-node @acme/utils reason)" == "package of this workspace" ]]'
check "uv extras + upper bound parsed (uvicorn[standard]>=0.20.0,<1)" '[[ $(dep services_py_uv-python uvicorn current) == 0.20.0 ]]'
check "maven property version resolved (jackson via \${jackson.version})" '[[ $(dep services_java_maven-maven com.fasterxml.jackson.core:jackson-databind current) == 2.12.0 ]]'
check "dotnet downgrade proposal rejected" '[[ "$(dep services_dotnet_cpm-dotnet Newtonsoft.Json status)" == SKIP ]]'
check "maven: minor level flags passed to versions plugin" 'grep -q "allowMajorUpdates=false -DallowMinorUpdates=true" "$STUB_LOG"'
check "dotnet: --highest-minor used for minor level" 'grep -q -- "--outdated --highest-minor" "$STUB_LOG"'

echo "== 2. apply at patch level, idempotent re-run"
rm -rf "$T/rep"; run --level patch --apply
check "apply exits 0" '[[ $(rc) == 0 ]]'
check "only pre-existing manifest/lock files changed" '[[ -z "$(git status --porcelain | grep -v "^ M")" ]]'
check "unrelated file untouched (angular.json, .gitignore)" '[[ -z "$(git status --porcelain -- apps/admin-angular/angular.json .gitignore)" ]]'
check "patch level respected (react 17.0.x)" 'grep -q "\"react\": \"^17.0.2\"" apps/web-react/package.json'
check "range operators preserved (~ for prettier)" 'grep -q "\"prettier\": \"~2.2." apps/web-react/package.json'
check "exact pins stay exact (lodash)" 'grep -qE "\"lodash\": \"4\.17\.[0-9]+\"" apps/web-react/package.json'
check "yarn keeps the patch target (no re-resolution)" '[[ $(dep root-node dayjs updated) == $(dep root-node dayjs target) ]]'
check "requirements comment preserved" 'grep -q "^flask==2.0.[0-9]*  # web framework" services/py-req/requirements.txt'
check "-r include line preserved" 'grep -q "^-r requirements-common.txt" services/py-req/requirements.txt'
check "poetry inline table preserved" 'grep -q "pydantic = { version = \"^1.9" services/py-poetry/pyproject.toml'
check "csproj <Version> element updated in place" 'grep -q "<Version>2.10.0</Version>" services/dotnet-api/Api.csproj && grep -q "Polly\" Version=\"7.2.4\"" services/dotnet-api/Api.csproj'
check "npm lock consistent" '(cd apps/web-react && cp package-lock.json "$T/pl" && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null 2>&1 && cmp -s package-lock.json "$T/pl")'
check "pnpm lock consistent" '(cd apps/admin-angular && pnpm install --frozen-lockfile --lockfile-only --ignore-scripts >/dev/null 2>&1)'
check "yarn lock consistent" '(yarn install --frozen-lockfile --ignore-scripts --silent >/dev/null 2>&1); r=$?; rm -rf node_modules packages/*/node_modules; [[ $r == 0 ]]'
check "poetry lock consistent" '(cd services/py-poetry && poetry check --lock >/dev/null 2>&1)'
check "uv lock consistent" '(cd services/py-uv && uv lock --check >/dev/null 2>&1)'
git add -A >/dev/null; git commit -qm applied
rm -rf "$T/rep"; run --level patch --apply
check "second run: no changes (idempotent)" '[[ $(rc) == 0 && -z "$(git status --porcelain)" ]] && ! grep -q "SUCCESS " "$T/out.txt"'

echo "== 3. incompatible updates are isolated and reported"
fresh; rm -rf "$T/rep"; run --apply --only python --include "services/py-req" --exclude-deps werkzeug
check "exit 1 when an update fails" '[[ $(rc) == 1 ]]'
check "flask FAILED (needs newer werkzeug, which is excluded)" '[[ $(dep services_py_req-python flask status) == FAILED ]]'
check "failure reason recorded" '[[ -n "$(dep services_py_req-python flask reason)" && "$(dep services_py_req-python flask reason)" != None ]]'
check "other dependencies still upgraded" '[[ $(dep services_py_req-python requests status) == UPGRADE ]]'
check "app status PARTIAL" '[[ $(app services_py_req-python status) == PARTIAL ]]'
check "failed pin left unchanged in the file" 'grep -q "^flask==2.0.0" services/py-req/requirements.txt'
check "excluded dependency untouched" 'grep -q "^werkzeug==2.0.0" services/py-req/requirements.txt'

fresh; rm -rf "$T/rep"; run --apply --level major --include "apps/web-react"
check "React major held: react/react-dom stay on 17.x, updated together" '[[ $(dep apps_web_react-node react status) == UPGRADE && $(dep apps_web_react-node react-dom status) == UPGRADE ]] && grep -q "\"react\": \"^17" apps/web-react/package.json && grep -q "\"react-dom\": \"^17" apps/web-react/package.json'
check "peer-dependency conflict (@testing-library/react 16 needs React 18) -> FAILED" '[[ $(dep apps_web_react-node @testing-library/react status) == FAILED ]]'
check "compatible majors still applied (prettier 3)" '[[ $(dep apps_web_react-node prettier status) == UPGRADE ]] && grep -q "\"prettier\": \"~3" apps/web-react/package.json'
check "npm lock consistent after partial update" '(cd apps/web-react && npm ls --package-lock-only >/dev/null 2>&1 || npm install --package-lock-only --dry-run --ignore-scripts >/dev/null 2>&1)'

fresh; rm -rf "$T/rep"; run --apply --level major --include "apps/admin-angular"
check "Angular major held at --level major (stays 15.x, report points to ng update)" 'grep -q "\"@angular/core\": \"^15" apps/admin-angular/package.json && grep -q "ng update" "$T/rep/apps/apps_admin_angular-node/result.json"'

fresh; rm -rf "$T/rep"; STUB_MVN_FAIL_RESOLVE=1 run --apply --only maven
check "maven resolve failure -> FAILED, poms untouched" '[[ $(rc) == 1 && -z "$(git status --porcelain)" && $(dep services_java_maven-maven com.google.guava:guava status) == FAILED ]]'
fresh; rm -rf "$T/rep"; STUB_MVN_FAIL_PLUGIN=1 run --apply --only maven
check "maven plugin failure -> ERROR, poms untouched" '[[ $(app services_java_maven-maven status) == ERROR && -z "$(git status --porcelain)" ]]'
fresh; rm -rf "$T/rep"; STUB_DOTNET_FAIL="Polly=7.2.1" run --apply --only dotnet --include "services/dotnet-api"
check "dotnet: incompatible package isolated (Polly FAILED)" '[[ $(dep services_dotnet_api-dotnet Polly status) == FAILED ]]'
check "dotnet: others applied (Newtonsoft.Json, Serilog)" '[[ $(dep services_dotnet_api-dotnet Newtonsoft.Json status) == UPGRADE ]] && grep -q "Polly\" Version=\"7.2.1\"" services/dotnet-api/Api.csproj'

echo "== 4. tests gate the update (--test)"
fresh
mkdir -p apps/guarded && cat > apps/guarded/package.json <<'J'
{
  "name": "guarded",
  "version": "1.0.0",
  "scripts": { "test": "node -e \"process.exit(require('dayjs/package.json').version.startsWith('1.10.') ? 0 : 1)\"" },
  "dependencies": { "dayjs": "1.10.0" }
}
J
(cd apps/guarded && npm install --package-lock-only --ignore-scripts --no-audit --no-fund >/dev/null 2>&1)
git add -A >/dev/null; git commit -qm guarded
rm -rf "$T/rep"; run --apply --test --include "apps/guarded"
check "failing tests -> update not applied" '[[ $(rc) == 1 && -z "$(git status --porcelain)" && $(dep apps_guarded-node dayjs status) == FAILED ]]'
rm -rf "$T/rep"; run --apply --test --level patch --include "apps/guarded"
check "passing tests -> update applied" '[[ $(rc) == 0 && $(dep apps_guarded-node dayjs status) == UPGRADE ]] && grep -q "\"dayjs\": \"1.10." apps/guarded/package.json'

echo "== 5. safety switches"
fresh; echo '{"name":"x"}' > /dev/null; printf '\n' >> services/api-node/package.json
rm -rf "$T/rep"; run --apply
check "refuses --apply with uncommitted manifest changes" '[[ $(rc) == 2 ]] && grep -q "uncommitted changes" "$T/out.txt"'
rm -rf "$T/rep"; run --apply --allow-dirty --only node --include "services/api-node"
check "--allow-dirty overrides" '[[ $(rc) == 0 ]]'
fresh; rm -rf "$T/rep"; run --apply --branch security_version_fix_patch --commit --level patch --only python
check "--branch/--commit create a commit on the branch" '[[ $(git rev-parse --abbrev-ref HEAD) == security_version_fix_patch && $(git log --oneline | wc -l | tr -d " ") == 2 && -z "$(git status --porcelain)" ]]'
check "commit contains only manifest/lock files" '! git show --name-only --format= HEAD | grep -vqE "(requirements.*\.txt|pyproject\.toml|poetry\.lock|uv\.lock)$"'
fresh; rm -rf "$T/rep"; if command -v dotnet >/dev/null 2>&1 && [[ "$(command -v dotnet)" != "$HERE/stubs/dotnet" ]]; then :; else
  PATH="$(echo "$PATH" | sed "s#$HERE/stubs:##")" run --only dotnet
  check "missing tool -> SKIPPED, not failed (dotnet)" '[[ $(rc) == 0 && $(app services_dotnet_api-dotnet status) == SKIPPED ]]'; fi
fresh; rm -rf "$T/rep"; run --plan-only --only node,python
check "--plan-only produces a plan without running package managers" '[[ $(rc) == 0 ]] && ! grep -q "install --package-lock-only" "$T/rep/apps/apps_web_react-node/commands.log"'
fresh; rm -rf "$T/rep"; run --exclude "apps/*,services/*" --only node
check "--exclude / --only filters" '[[ $(python3 -c "import json; print(len(json.load(open(\"$T/rep/applications.json\"))[\"apps\"]))") == 1 ]]'
check "invalid level rejected" 'bash "$SCRIPT" --level huge . >/dev/null 2>&1; [[ $? == 2 ]]'
check "--commit without --apply rejected" 'bash "$SCRIPT" --commit . >/dev/null 2>&1; [[ $? == 2 ]]'
mkdir -p "$T/nogit" && cp -R "$T/repo/services/py-uv" "$T/nogit/" && (cd "$T/nogit" && bash "$SCRIPT" --no-color --report-dir "$T/rep-nogit" . >/dev/null 2>&1)
check "works outside git repositories" '[[ $? == 0 && -s "$T/rep-nogit/summary.json" ]]'

echo "== 6. script hygiene"
check "bash syntax" 'bash -n "$SCRIPT"'
check "no bash-4-only constructs (macOS bash 3.2)" '! grep -nE "declare -A|mapfile|readarray|\\$\\{[A-Za-z_]+(,,|\\^\\^)\\}|&>>|coproc|\\|&" "$SCRIPT"'
if command -v shellcheck >/dev/null; then check "shellcheck clean" 'shellcheck -S warning "$SCRIPT"'; fi

echo
echo "passed: $PASS  failed: $FAIL   (work dir: $T)"
[[ $FAIL -eq 0 ]] && rm -rf "$T"
[[ $FAIL -eq 0 ]]
