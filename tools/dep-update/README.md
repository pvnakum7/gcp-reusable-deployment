# dep-update.sh: automatic dependency updates for any repository

`dep-update.sh` is a single, self-contained shell script. It scans a repository (including nested folders
and mixed-technology monorepos), detects every application and its package manager, and updates
the application's dependencies **with that package manager**. Updates stay within the level you choose
(patch / minor / major), lock files stay consistent, and each application gets a detailed report.

```
$ ./dep-update.sh --level minor ~/src/shop
10:14:02 [----] dep-update 1.0.0  repo=/home/me/src/shop  level=minor  mode=dry-run
        found apps/web-react        react        npm         apps/web-react/package.json
        found apps/admin-angular    angular      pnpm        apps/admin-angular/package.json
        found .                     nodejs       yarn        package.json, packages/ui/package.json ...  [workspace root (2 members)]
        found services/py-req       python       pip         requirements-dev.txt, requirements.txt
        found services/py-poetry    python       poetry      pyproject.toml
        found services/java-maven   java-maven   maven       pom.xml, core/pom.xml, web/pom.xml  [multi-module (2 modules)]
        found services/dotnet-api   dotnet       dotnet      Api.csproj
        note  tools/gradle-app      gradle       not supported, left untouched (build.gradle)
...
  DRY_RUN        apps/web-react         react    npm     changes=6   failed=0   skipped=1
  PARTIAL        services/py-req        python   pip     changes=6   failed=1   skipped=0
```

**Dry run is the default.** Nothing in the repository changes without `--apply`.

---

## 1. Supported technologies

| Technology | Detected by | Package manager (auto) | How versions are found | How the update is applied |
|---|---|---|---|---|
| **Node.js** | `package.json` | `packageManager` field → `pnpm-lock.yaml` → `yarn.lock` → `package-lock.json` / `npm-shrinkwrap.json` → npm | `npm view <pkg> versions` (honours `.npmrc` / private registries) | manifest edit + `npm install --package-lock-only` / `pnpm install --lockfile-only` / `yarn install` / `yarn install --mode=update-lockfile` (Berry) |
| **React** | `react` dependency | as Node.js | as Node.js | as Node.js; `react`, `react-dom`, `react-test-renderer` move together; majors held unless `--allow-framework-major` |
| **Angular** | `@angular/core` or `angular.json` | as Node.js | as Node.js | as Node.js; `@angular/*` core packages kept on one version; majors held (use `ng update`) unless `--allow-framework-major` |
| **Python** | `requirements*.txt`, `*requirements*.in`, `requirements/*.txt`, `pyproject.toml` | `poetry.lock` / `[tool.poetry]` → Poetry; `uv.lock` / `[tool.uv]` → uv; `[project]` (PEP 621) or requirements → pip | PyPI simple JSON API (`PIP_INDEX_URL` / `UV_INDEX_URL` respected); yanked versions and versions whose `Requires-Python` excludes the project's Python are ignored | file edit + `poetry lock` / `uv lock`; pip: `pip install --dry-run` resolution check |
| **Java Maven** | `pom.xml` (aggregators claim their `<modules>`; `mvnw` preferred) | Maven / Maven wrapper | `versions-maven-plugin` (`update-properties`, `use-latest-versions`), prereleases ignored | plugin edits poms, then `mvn dependency:resolve` |
| **.NET** | `*.csproj`, `*.fsproj`, `*.vbproj`; `Directory.Packages.props` (Central Package Management) groups its projects | .NET CLI | `dotnet list package --outdated --highest-patch / --highest-minor --format json` | `PackageReference` / `PackageVersion` edit (attribute or `<Version>` element) + `dotnet restore` (`--force-evaluate` with `packages.lock.json`) |

Detected but **not** supported (reported, never touched): Gradle, Go, Rust, PHP/Composer, Ruby, Pipenv, PDM, Bun.

### Monorepos and nested folders

* The whole tree is scanned (default depth 8, `--max-depth`), skipping `node_modules`, `.git`, virtualenvs,
  `dist`, `build`, `target`, `bin`, `obj`, caches and the report folder.
* Each application is processed **independently**, with its own package manager, plan, verification,
  report and failure handling. One failing application never blocks the others.
* **Workspaces** (npm/Yarn `workspaces`, `pnpm-workspace.yaml`): the workspace root and all member
  `package.json` files are one application sharing one lock file. Members are not processed twice,
  and references between workspace packages are skipped.
* **Maven multi-module**: the aggregator `pom.xml` and its modules are one application; properties
  defined in the parent are resolved for module dependencies.
* **.NET Central Package Management**: `Directory.Packages.props` and all projects below it are one
  application; versions are changed only in the props file.
* **Several configuration files**: Python apps may combine `pyproject.toml`, `requirements.txt`,
  `requirements-dev.txt`, `requirements/*.txt`; all are updated together.

## 2. Update levels and compatibility rules

| Level | Example | Rule |
|---|---|---|
| `patch` | 1.4.2 → 1.4.9 | same major.minor |
| `minor` (default) | 1.4.2 → 1.9.0 | same major. **0.x packages stay on their 0.minor** (semver caret rule: 0.x minors are breaking) |
| `major` | 1.4.2 → 3.1.0 | newest stable; Angular and React framework majors held unless `--allow-framework-major` |

Also, always:

* Prereleases (alpha, beta, rc, dev, SNAPSHOT, milestone…) are never introduced. A dependency already on a
  prerelease only moves within the same release line.
* **Your range style is preserved**: `^1.2.3` → `^1.4.0`, `~1.2.3` → `~1.2.9`, exact `1.2.3` stays exact,
  Python `==`, `~=` (same precision) and `>=` floors, Poetry `^`/`~`, and declared upper bounds
  (`>=1.2,<2`) are kept. A target outside a declared upper bound is not applied.
* **Exactly the target version** is locked. The update is applied in two phases (pin the exact target, then
  restore the original operator), so package managers cannot silently jump beyond the chosen level. For
  Yarn the lock entry is carried over to the new range. The report shows the version the lock actually
  contains.
* Not touched: `file:`, `link:`, `workspace:`, git and URL dependencies, npm aliases, complex ranges
  (`>=1 <2`, `1.x`, `||`), wildcard pins, hash-pinned requirement files, files generated by
  pip-compile/uv (edit the `.in` file instead), Python `>=`/`<` combinations without a single floor,
  versions coming from Maven BOMs/parents or MSBuild properties.
* Never a downgrade: a tool proposal that is not newer is ignored.

## 3. How a run works (and why it is safe)

```
scan repo ──► for each application:
               plan      current versions (lock file > installed > manifest) + registry versions
                         -> target per dependency within --level
               sandbox   apply ALL planned updates in a copy of the repository
                         (package manager resolves and writes the lock file there)
                 │ fails? retry ONE dependency (or lockstep group) at a time;
                 │        incompatible ones -> FAILED, the rest continue
               verify    lock refresh / pip resolve / mvn dependency:resolve / dotnet restore
               --test    optional: install + run the app's tests in the sandbox; failure -> nothing applied
               apply     (--apply only) copy back the changed manifest + lock files that ALREADY existed
               report    per application + overall
```

Safety guarantees:

* **Dry run by default**, with a real resolution in the sandbox: the dry run shows the versions you would
  actually get, plus a `changes.diff` per application.
* **The repository is only written at the very end, per application, and only for files that already
  existed** (manifests and lock files listed in the report). No new lock files, no `node_modules`, no
  build output, and nothing outside the application's own folder.
* **Install scripts are never executed** (`--ignore-scripts`). Lock files are updated in place (lock-only
  modes), so existing locked versions of unrelated dependencies are kept. Unexpected changes to
  dependencies that were not selected are reported as warnings.
* `--apply` **refuses to run when manifest/lock files have uncommitted changes** (override: `--allow-dirty`).
* `--branch NAME` creates/resets a branch from the current HEAD; `--commit` commits only the changed files.
  Automated updates never go directly to main/master when you use the GitHub workflow.
* Interrupted (Ctrl-C)? Applications that were not finished were not written.
* Idempotent: a second run with the same options finds nothing to do.

## 4. Prerequisites

| Needed for | Tool |
|---|---|
| always | `bash` 3.2+ (macOS default works), `python3` 3.8+ (standard library only), `tar`, `diff`, `cmp` |
| `--apply --branch/--commit` | `git` |
| Node.js / React / Angular | `node` + `npm` (registry lookups), plus `pnpm` or `yarn` when the project uses them (`corepack enable`) |
| Python pip | `python3 -m pip` 22.2+ for resolution checks (older pip: the check is skipped with a note) |
| Poetry / uv | `poetry` 1.x or 2.x / `uv` |
| Maven | `mvn` 3.6+ or the project's `mvnw`, JDK; network access to your Maven repository |
| .NET | .NET SDK **7.0.200+** (`dotnet list package --format json`); `dotnet restore` must work (feeds, credentials) |
| optional | `timeout`/`gtimeout` (per-command timeout; `brew install coreutils` on macOS) |

A missing tool marks that application **SKIPPED**; the others still run.
Registries and credentials come from your normal configuration (`.npmrc`, `pip.conf`/`PIP_INDEX_URL`,
`~/.m2/settings.xml`, `NuGet.config`). The script never stores credentials.

## 5. Install

```bash
curl -o dep-update.sh https://raw.githubusercontent.com/<org>/central-patch-deploy/main/tools/dep-update/dep-update.sh
chmod +x dep-update.sh
./dep-update.sh --version
```

Or use it from a clone of the central repository: `tools/dep-update/dep-update.sh`.

## 6. Usage

```
dep-update.sh [options] [REPOSITORY_PATH]
```

| Option | Default | Meaning |
|---|---|---|
| `-l, --level patch\|minor\|major` | `minor` | update scope (section 2) |
| `--apply` | off (dry run) | write the updates to the repository |
| `--plan-only` | off | fastest preview: registry lookups only, no package-manager runs (Node, Python) |
| `--list` | | print detected applications as JSON and exit |
| `--only node,python,maven,dotnet` | all | restrict technologies |
| `--include GLOBS` / `--exclude GLOBS` | | select application folders, e.g. `"services/*"`, `"legacy/*,examples/*"` |
| `--exclude-deps LIST` | | dependencies never to update, globs allowed: `"typescript,@types/*,com.fasterxml.*:*"` |
| `--allow-framework-major` | off | allow Angular/React major upgrades |
| `--test` | off | run the app's tests after updating; failing apps are not applied |
| `--no-verify` | verify on | skip pip / Maven resolution checks |
| `--allow-dirty` | off | allow `--apply` with uncommitted manifest changes |
| `--branch NAME` | | with `--apply`: create/reset branch NAME first |
| `--commit` / `--commit-message MSG` | | with `--apply`: commit the changed files |
| `--max-depth N` | 8 | scan depth |
| `--jobs N` | 8 | parallel registry lookups |
| `--timeout SECONDS` | 900 | per package-manager command (needs `timeout`/`gtimeout`) |
| `--report-dir DIR` | `<repo>/dependency-update-reports/<run-id>` | report location (git-ignored automatically) |
| `--keep-work` | off | keep the sandbox for troubleshooting |
| `-v, --verbose` / `--no-color` | | output |

Exit codes: `0` success or nothing to do · `1` at least one update or application failed · `2` usage or
prerequisite error · `130` interrupted.

Environment: `PYTHON` (interpreter), `MAVEN_VERSIONS_PLUGIN` (default
`org.codehaus.mojo:versions-maven-plugin:2.18.0`), `NO_COLOR`, plus your package managers' own variables.

## 7. Examples

```bash
# 1. See what would change (dry run, minor level, whole monorepo)
./dep-update.sh ~/src/shop

# 2. Apply only patch updates
./dep-update.sh --level patch --apply ~/src/shop

# 3. Only the Node and Python apps under services/, run their tests first
./dep-update.sh --only node,python --include "services/*" --test --apply .

# 4. Majors, but never TypeScript or anything from @types
./dep-update.sh --level major --exclude-deps "typescript,@types/*" .

# 5. Quick preview without touching any package manager
./dep-update.sh --plan-only .

# 6. Create the security patch branch and commit (what the GitHub workflow does)
./dep-update.sh --level minor --apply --branch security_version_fix_patch --commit .
git push -u origin security_version_fix_patch       # then open a PR against main/master

# 7. What would the script detect?
./dep-update.sh --list . | python3 -m json.tool
```

## 8. Reports

Written to `dependency-update-reports/<run-id>/` (or `--report-dir`):

| File | Content |
|---|---|
| `summary.txt` | overall summary + a section per application (also saved as `<Repo>-patch-updated-report-DD-MM-YYYY.txt`) |
| `summary.md` | Markdown: used as the pull-request description |
| `summary.json` | machine-readable: run info, every application, every dependency (used by `scripts/reports.py`) |
| `dependencies.csv` | one row per dependency for spreadsheets |
| `applications.json` | what was detected |
| `apps/<id>/report.txt` | per application: folder, technology, package manager, manifests, lock files, status, counts, table of dependencies |
| `apps/<id>/result.json` | the same as JSON |
| `apps/<id>/commands.log` | every package-manager command and its output |
| `apps/<id>/changes.diff` | dry run: the exact diff that `--apply` would write |
| `run.log` | the console log |

Per dependency: name, manifest, section, **current version**, target, **updated version**, latest
available, update type (patch/minor/major), **status** and detail.

| Dependency status | Meaning |
|---|---|
| `UPGRADE` | updated (apply mode) |
| `PLANNED` | would be updated (dry run) |
| `SKIP` | up to date, excluded, held by `--level` / framework rule, or a reference type that is not updated (reason given) |
| `FAILED` | the package manager rejected it (incompatible, peer conflict, not found, tests failed). Reason given; **left unchanged** |

| Application status | Meaning |
|---|---|
| `SUCCESS` / `NO_CHANGES` | all planned updates applied / nothing to update |
| `PARTIAL` | some updates applied, some FAILED |
| `FAILED` | nothing could be applied |
| `DRY_RUN` / `DRY_RUN_WITH_FAILURES` | dry run results |
| `SKIPPED` / `ERROR` | tool missing or not supported / planning failed (nothing changed) |

## 9. Validation performed

`tests/run-tests.sh` builds a monorepo with ten applications covering every technology and package
manager (React+npm, Angular+pnpm, Yarn 1 workspace with two members, npm without a lock file, pip with
three requirement files, Poetry, uv, Maven multi-module with parent properties, .NET single project, .NET
Central Package Management, plus an unsupported Gradle folder and a stray `node_modules`). Lock files
are created by the real package managers. It then checks 68 behaviours, including:

* detection, grouping (workspaces, modules, CPM), ignored folders, unsupported reporting;
* dry run leaves the repo byte-for-byte unchanged and writes all report formats;
* apply changes **only** pre-existing manifest/lock files; formatting, comments, `-r` lines, inline tables,
  range operators and exact pins preserved;
* the lock files pass the package managers' own consistency checks afterwards (`npm`, `pnpm --frozen-lockfile`,
  `yarn --frozen-lockfile`, `poetry check --lock`, `uv lock --check`);
* level rules (0.x caret rule, Angular lockstep, React/Angular major hold, Yarn not exceeding the target);
* failure isolation: pip conflict (Flask vs an excluded Werkzeug), npm peer conflict
  (`@testing-library/react` 16 vs React 17), Maven resolution and plugin failures, .NET restore failure;
  failed dependencies are left unchanged and the others still applied;
* `--test` gate (failing tests → nothing applied), dirty-tree refusal, `--branch/--commit`, missing tools,
  filters, option validation, non-git directories, idempotent re-run, shellcheck, and no bash-4-only syntax.

npm, pnpm, Yarn 1, pip, Poetry and uv run for real against the public registries. **Maven and .NET run
through test doubles** (`tests/stubs/`) that mimic `versions-maven-plugin` and
`dotnet list package --outdated --format json`. They verify the exact commands, flags, file edits and failure
handling, but not Maven Central or NuGet themselves. Do a first dry run on a real Maven/.NET project with
`--keep-work -v` and review `commands.log`.

Run the suite: `tools/dep-update/tests/run-tests.sh` (needs node, npm, pnpm, yarn, python3, poetry, uv
and network access; about 4 minutes). The `ci` workflow runs it on every change.

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| `uncommitted changes in: ...` | commit/stash, or `--allow-dirty` |
| App `SKIPPED: pnpm is not installed` | install it (`corepack enable` for pnpm/yarn) |
| `registry lookup failed` | check `npm view <pkg>` / network / `.npmrc` auth; private packages need registry access |
| Many `FAILED` with `ERESOLVE` | peer dependency conflict: see `commands.log`; lower `--level` or `--exclude-deps` the blocker |
| Python `package not found on index` | private package: set `PIP_INDEX_URL` to your index |
| pip check skipped | upgrade pip (`python3 -m pip install -U pip`) or use `--no-verify` |
| Maven `versions-maven-plugin failed` | network/settings.xml; pin another plugin version with `MAVEN_VERSIONS_PLUGIN=...` |
| .NET `dotnet list package --outdated failed` | SDK ≥ 7.0.200, a working `dotnet restore`, NuGet feed credentials |
| Want to see everything | `-v --keep-work`, then inspect `apps/<id>/commands.log` and the sandbox path printed at the end |

## 11. Maintaining the script

`dep-update.sh` is generated from `src/dep-update.sh.in` (Bash) and `src/dephelper.py` (embedded Python
helper). After editing either, run `src/build.sh`. The `ci` workflow fails
if the generated file is out of date.
