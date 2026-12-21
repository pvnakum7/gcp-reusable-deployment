#!/usr/bin/env bash
# =============================================================================================
#  dep-update.sh - detect and update application dependencies across a repository / monorepo
#
#  Supports: Node.js, React, Angular (npm, Yarn 1, Yarn Berry, pnpm), Python (pip requirements,
#  PEP 621 pyproject, Poetry, uv), Java Maven (incl. multi-module, mvnw), .NET (csproj/fsproj/
#  vbproj, Central Package Management, packages.lock.json).
#
#  Safe by design:
#   * DRY RUN IS THE DEFAULT - nothing in the repository changes without --apply
#   * every update is resolved in a sandbox copy of the repository first; only the manifest and
#     lock files that already existed are copied back, and only when the package manager accepted
#     the change (no partial edits, no new files, nothing outside the application folder)
#   * failing groups are retried dependency-by-dependency, so one incompatible package does not
#     block the others; incompatible ones are reported as FAILED and left unchanged
#   * install scripts are never executed (--ignore-scripts); lock files are updated in place
#
#  Run "dep-update.sh --help" for usage. Works with bash 3.2+ (macOS) and Linux.
# =============================================================================================
set -u
set -o pipefail

VERSION="1.0.0"
SCRIPT_NAME="$(basename "$0")"

# ---------------------------------------------------------------- defaults
REPO="."
LEVEL="minor"
APPLY=false
PLAN_ONLY=false
ONLY=""
INCLUDE=""
EXCLUDE=""
EXCLUDE_DEPS=""
MAX_DEPTH=8
REPORT_DIR=""
RUN_TESTS=false
VERIFY=true
ALLOW_DIRTY=false
ALLOW_FW_MAJOR=false
GIT_BRANCH=""
GIT_COMMIT=false
COMMIT_MESSAGE=""
JOBS=8
CMD_TIMEOUT=900
KEEP_WORK=false
LIST_ONLY=false
VERBOSE=false
NO_COLOR=${NO_COLOR:-}
MAVEN_VERSIONS_PLUGIN="${MAVEN_VERSIONS_PLUGIN:-org.codehaus.mojo:versions-maven-plugin:2.18.0}"
PYTHON="${PYTHON:-python3}"

usage() {
  cat <<'USAGE'
Usage: dep-update.sh [options] [REPOSITORY_PATH]

Scans REPOSITORY_PATH (default: current directory) recursively, detects every application
(Node.js / React / Angular / Python / Java Maven / .NET) and updates its dependencies with the
application's own package manager. Dry run unless --apply is given.

Update scope
  -l, --level LEVEL         patch | minor | major (default: minor)
                              patch  1.4.2 -> 1.4.9         (same major.minor)
                              minor  1.4.2 -> 1.9.0         (same major; 0.x stays on 0.x.* - caret rules)
                              major  1.4.2 -> 3.1.0         (Angular/React majors are held, see below)
      --allow-framework-major  allow major upgrades of Angular (@angular/*) and React packages
      --exclude-deps LIST   comma separated dependency names/globs never to update
                            (e.g. "typescript,@types/*,com.fasterxml.*:*")

Selection
      --only LIST           node,python,maven,dotnet (default: all)
      --include GLOBS       only applications whose folder matches (comma separated, e.g. "services/*")
      --exclude GLOBS       skip applications whose folder matches (e.g. "legacy/*,examples/*")
      --max-depth N         folder depth to scan (default: 8)

Execution
      --apply               write the updates to the repository (default: dry run)
      --list                print the detected applications as JSON and exit (no changes, no network)
      --plan-only           fastest preview: query registries only, do not run package managers
                            (Node and Python; Maven/.NET always need their tool)
      --no-verify           skip post-update verification (pip resolve, mvn dependency:resolve,
                            dotnet restore is always required)
      --test                run the application's tests in the sandbox after updating; failures
                            mark the application FAILED and nothing is applied for it
      --allow-dirty         allow --apply when manifest/lock files have uncommitted changes
      --branch NAME         (with --apply) create/reset git branch NAME from the current HEAD first
      --commit              (with --apply) commit the changed files (git)
      --commit-message MSG  commit message (default: "chore(deps): <level> dependency updates")
      --jobs N              parallel registry lookups (default: 8)
      --timeout SECONDS     timeout per package-manager command (default: 900, needs timeout/gtimeout)

Output
      --report-dir DIR      where reports go (default: <repo>/dependency-update-reports/<run-id>)
      --keep-work           keep the sandbox/work directory for troubleshooting
  -v, --verbose             print package-manager output live
      --no-color            plain output
  -h, --help                this help
      --version             print version

Exit codes: 0 success (or nothing to do), 1 one or more updates/applications failed,
            2 usage or prerequisite error, 130 interrupted.

Examples
  dep-update.sh ~/src/shop                       # dry run, minor updates, whole monorepo
  dep-update.sh --level patch --apply .          # apply safe patch updates
  dep-update.sh --only node,python --exclude "examples/*" --apply --test .
  dep-update.sh --level major --exclude-deps "typescript" --report-dir /tmp/deps .
  dep-update.sh --apply --branch security_version_fix_patch --commit .
USAGE
}

# ---------------------------------------------------------------- output helpers
if [[ -t 2 && -z "$NO_COLOR" ]]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_B=$'\033[1m'; C_0=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_B=""; C_0=""
fi
RUN_LOG=""
_ts() { date '+%H:%M:%S'; }
_log() { # level color message
  local line
  line="$(_ts) [$1] $3"
  printf '%s%s%s\n' "$2" "$line" "$C_0" >&2
  if [[ -n "$RUN_LOG" ]]; then printf '%s\n' "$line" >> "$RUN_LOG"; fi
}
info()  { _log INFO "" "$*"; }
ok()    { _log " OK " "$C_GRN" "$*"; }
warn()  { _log WARN "$C_YEL" "$*"; }
error() { _log FAIL "$C_RED" "$*"; }
step()  { _log "----" "$C_B$C_BLU" "$*"; }
debug() { if [[ "$VERBOSE" == true ]]; then _log DBUG "$C_DIM" "$*"; fi; }
fatal() { error "$*"; exit 2; }

# ---------------------------------------------------------------- argument parsing
need_arg() { [[ $# -ge 2 && -n "$2" && "$2" != --* ]] || fatal "option $1 needs a value"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    -l|--level) need_arg "$@"; LEVEL="$2"; shift 2 ;;
    --apply) APPLY=true; shift ;;
    --dry-run) APPLY=false; shift ;;
    --plan-only) PLAN_ONLY=true; shift ;;
    --list) LIST_ONLY=true; shift ;;
    --only) need_arg "$@"; ONLY="$2"; shift 2 ;;
    --include) need_arg "$@"; INCLUDE="$2"; shift 2 ;;
    --exclude) need_arg "$@"; EXCLUDE="$2"; shift 2 ;;
    --exclude-deps) need_arg "$@"; EXCLUDE_DEPS="$2"; shift 2 ;;
    --max-depth) need_arg "$@"; MAX_DEPTH="$2"; shift 2 ;;
    --report-dir) need_arg "$@"; REPORT_DIR="$2"; shift 2 ;;
    --test) RUN_TESTS=true; shift ;;
    --no-verify) VERIFY=false; shift ;;
    --allow-dirty) ALLOW_DIRTY=true; shift ;;
    --allow-framework-major) ALLOW_FW_MAJOR=true; shift ;;
    --branch) need_arg "$@"; GIT_BRANCH="$2"; shift 2 ;;
    --commit) GIT_COMMIT=true; shift ;;
    --commit-message) need_arg "$@"; COMMIT_MESSAGE="$2"; shift 2 ;;
    --jobs) need_arg "$@"; JOBS="$2"; shift 2 ;;
    --timeout) need_arg "$@"; CMD_TIMEOUT="$2"; shift 2 ;;
    --keep-work) KEEP_WORK=true; shift ;;
    -v|--verbose) VERBOSE=true; shift ;;
    --no-color) C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_DIM=""; C_B=""; C_0=""; shift ;;
    -h|--help) usage; exit 0 ;;
    --version) echo "$SCRIPT_NAME $VERSION"; exit 0 ;;
    -*) usage >&2; fatal "unknown option: $1" ;;
    *) REPO="$1"; shift ;;
  esac
done

case "$LEVEL" in patch|minor|major) ;; *) fatal "--level must be patch, minor or major (got '$LEVEL')" ;; esac
case "$MAX_DEPTH$JOBS$CMD_TIMEOUT" in *[!0-9]*) fatal "--max-depth, --jobs and --timeout must be numbers" ;; esac
if [[ -n "$ONLY" ]]; then
  _IFS="$IFS"; IFS=','
  for t in $ONLY; do case "$t" in node|python|maven|dotnet) ;; *) IFS="$_IFS"; fatal "--only accepts node,python,maven,dotnet (got '$t')" ;; esac; done
  IFS="$_IFS"
fi
if [[ "$APPLY" != true ]] && { [[ -n "$GIT_BRANCH" ]] || [[ "$GIT_COMMIT" == true ]]; }; then
  fatal "--branch/--commit require --apply"
fi
[[ -d "$REPO" ]] || fatal "repository path not found: $REPO"
REPO="$(cd "$REPO" && pwd -P)"

# ---------------------------------------------------------------- prerequisites
command -v "$PYTHON" >/dev/null 2>&1 || fatal "python3 (3.8+) is required (set PYTHON=/path/to/python3)"
"$PYTHON" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 8) else 1)' || fatal "python3 3.8+ is required"
command -v tar >/dev/null 2>&1 || fatal "tar is required"
TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then TIMEOUT_BIN="timeout"; elif command -v gtimeout >/dev/null 2>&1; then TIMEOUT_BIN="gtimeout"; fi
HAS_GIT=false
if command -v git >/dev/null 2>&1 && git -C "$REPO" rev-parse --is-inside-work-tree >/dev/null 2>&1; then HAS_GIT=true; fi
if [[ "$GIT_COMMIT" == true || -n "$GIT_BRANCH" ]] && [[ "$HAS_GIT" != true ]]; then fatal "--branch/--commit need a git repository"; fi

if [[ "$LIST_ONLY" == true ]]; then
  _lw="$(mktemp -d "${TMPDIR:-/tmp}/dep-update.XXXXXX")" || fatal "mktemp failed"
  sed -n '/^cat > "\$HELPER" <<.DEPHELPER_EOF.$/,/^DEPHELPER_EOF$/p' "$0" | sed '1d;$d' > "$_lw/dephelper.py"
  "$PYTHON" "$_lw/dephelper.py" discover "$REPO" "$MAX_DEPTH" "$ONLY" "$INCLUDE" "$EXCLUDE"; _rc=$?
  rm -rf "$_lw"; exit "$_rc"
fi

RUN_ID="$(date '+%Y%m%d-%H%M%S')"
RUN_STARTED="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
[[ -n "$REPORT_DIR" ]] || REPORT_DIR="$REPO/dependency-update-reports/$RUN_ID"
mkdir -p "$REPORT_DIR/apps" || fatal "cannot create report directory $REPORT_DIR"
REPORT_DIR="$(cd "$REPORT_DIR" && pwd -P)"
RUN_LOG="$REPORT_DIR/run.log"
: > "$RUN_LOG"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dep-update.XXXXXX")" || fatal "mktemp failed"
SANDBOX="$WORK/sandbox"
HELPER="$WORK/dephelper.py"
cleanup() {
  if [[ "$KEEP_WORK" == true ]]; then info "work directory kept: $WORK"; else rm -rf "$WORK"; fi
}
on_signal() { error "interrupted - the repository was not modified for unfinished applications"; cleanup; exit 130; }
trap cleanup EXIT
trap on_signal INT TERM

# Reports inside the repository must never be committed by accident.
case "$REPORT_DIR" in
  "$REPO"/*) if [[ "$HAS_GIT" == true ]]; then
      gitdir="$(git -C "$REPO" rev-parse --git-common-dir 2>/dev/null)"
      case "$gitdir" in /*) ;; *) gitdir="$REPO/$gitdir" ;; esac
      excl="$gitdir/info/exclude"
      mkdir -p "$(dirname "$excl")" 2>/dev/null
      grep -qx '/dependency-update-reports/' "$excl" 2>/dev/null || echo '/dependency-update-reports/' >> "$excl"
    fi ;;
esac

# ---------------------------------------------------------------- embedded helper
cat > "$HELPER" <<'DEPHELPER_EOF'
#!/usr/bin/env python3
# dep-update helper: discovery, version math, manifest rewriting, lock parsing, reports.
# Python 3.8+ standard library only. Invoked by dep-update.sh; not meant to be run directly.
import concurrent.futures
import fnmatch
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

PRUNE_DIRS = {
    "node_modules", ".git", ".hg", ".svn", ".venv", "venv", "env", ".tox", ".nox", "__pycache__",
    "dist", "build", "target", "bin", "obj", ".gradle", ".idea", ".vscode", ".next", ".nuxt",
    "coverage", ".angular", ".cache", "bower_components", "vendor", ".terraform", ".pytest_cache",
    ".mypy_cache", ".dep-update", "dependency-update-reports", "site-packages", ".yarn", ".pnpm-store",
}
NODE_LOCKS = ["pnpm-lock.yaml", "yarn.lock", "package-lock.json", "npm-shrinkwrap.json"]
ANGULAR_CORE = re.compile(r"^@angular/(core|common|compiler|compiler-cli|forms|platform-browser|"
                          r"platform-browser-dynamic|platform-server|router|animations|service-worker|"
                          r"localize|elements|language-service|upgrade)$")
ANGULAR_FAMILY = re.compile(r"^(@angular/.*|@angular-devkit/.*|@schematics/angular|zone\.js|typescript|rxjs)$")
REACT_CORE = re.compile(r"^(react|react-dom|react-test-renderer)$")
REACT_FAMILY = re.compile(r"^(react|react-dom|react-test-renderer|react-native|@types/react|@types/react-dom)$")


def die(msg, code=2):
    sys.stderr.write("dephelper: %s\n" % msg)
    sys.exit(code)


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def write(path, text):
    with open(path, "w", encoding="utf-8", newline="") as fh:
        fh.write(text)


def jload(path, default=None):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return default


def jdump(obj, path):
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(obj, fh, indent=2, sort_keys=False)
        fh.write("\n")


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# =============================================================================================
# Versions
# =============================================================================================
SEMVER = re.compile(r"^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$")


class SemVer(object):
    __slots__ = ("major", "minor", "patch", "pre", "raw")

    def __init__(self, raw):
        m = SEMVER.match(raw.strip())
        if not m:
            raise ValueError(raw)
        self.raw = raw.strip().lstrip("v")
        self.major, self.minor, self.patch = int(m.group(1)), int(m.group(2) or 0), int(m.group(3) or 0)
        self.pre = m.group(4)

    def key(self):
        pre = ()
        if self.pre:
            pre = tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in self.pre.split("."))
        # a release sorts after its prereleases
        return (self.major, self.minor, self.patch, 0 if self.pre else 1, pre)


PEP440 = re.compile(r"^\s*v?(?:(\d+)!)?(\d+(?:\.\d+)*)(?:[-_.]?(a|alpha|b|beta|c|rc|pre|preview)[-_.]?(\d*))?"
                    r"(?:(?:-(\d+))|(?:[-_.]?(post|rev|r)[-_.]?(\d*)))?(?:[-_.]?(dev)[-_.]?(\d*))?(?:\+[a-z0-9.]+)?\s*$",
                    re.I)


class PyVer(object):
    __slots__ = ("release", "pre", "post", "dev", "epoch", "raw")

    def __init__(self, raw):
        m = PEP440.match(raw)
        if not m:
            raise ValueError(raw)
        self.raw = raw.strip()
        self.epoch = int(m.group(1) or 0)
        self.release = tuple(int(x) for x in m.group(2).split("."))
        pre_l = (m.group(3) or "").lower()
        pre_l = {"alpha": "a", "beta": "b", "c": "rc", "pre": "rc", "preview": "rc"}.get(pre_l, pre_l)
        self.pre = (pre_l, int(m.group(4) or 0)) if pre_l else None
        post = m.group(5) or (m.group(7) if m.group(6) else None)
        self.post = int(post or 0) if (m.group(5) or m.group(6)) else None
        self.dev = int(m.group(9) or 0) if m.group(8) else None

    @property
    def major(self):
        return self.release[0]

    @property
    def minor(self):
        return self.release[1] if len(self.release) > 1 else 0

    @property
    def patch(self):
        return self.release[2] if len(self.release) > 2 else 0

    def key(self):
        rel = self.release
        while len(rel) > 1 and rel[-1] == 0:
            rel = rel[:-1]
        if self.pre is None and self.post is None and self.dev is not None:
            pre = (-1, 0)
        elif self.pre is None:
            pre = (9, 0)
        else:
            pre = ({"a": 0, "b": 1, "rc": 2}[self.pre[0]], self.pre[1])
        post = (-1,) if self.post is None else (self.post,)
        dev = (9e9,) if self.dev is None else (self.dev,)
        return (self.epoch, rel, pre, post, dev)

    @property
    def is_pre(self):
        return self.pre is not None or self.dev is not None


MAVEN_QUAL = re.compile(r"(?i)(alpha|beta|milestone|\bm\d|rc|cr|snapshot|preview|ea|incubating|-b\d)")


def parse_version(kind, raw):
    try:
        return PyVer(raw) if kind == "python" else SemVer(raw)
    except (ValueError, AttributeError, TypeError):
        return None


def is_prerelease(kind, v):
    if kind == "python":
        return v.is_pre
    return bool(v.pre)


def bump_kind(cur, new):
    if new.major != cur.major:
        return "major"
    if new.minor != cur.minor:
        return "minor"
    return "patch"


def allowed(cur, cand, level, kind):
    """Is cand an acceptable upgrade from cur for the given level?"""
    if cand.key() <= cur.key():
        return False
    if is_prerelease(kind, cand) and not is_prerelease(kind, cur):
        return False
    if is_prerelease(kind, cand) and is_prerelease(kind, cur):
        # only stay on prereleases of the same release line
        if (cand.major, cand.minor, cand.patch) != (cur.major, cur.minor, cur.patch):
            return False
    if level == "major":
        return True
    if cand.major != cur.major:
        return False
    if level == "minor":
        # 0.x: a minor bump is breaking under semver (caret semantics) -> patch only
        return cur.major > 0 or cand.minor == cur.minor
    return cand.minor == cur.minor  # patch


def choose(cur_raw, versions, level, kind):
    """Returns (target, latest_stable, latest_kind) as raw strings or None."""
    cur = parse_version(kind, cur_raw)
    if cur is None:
        return None, None, None
    parsed = []
    for raw in versions:
        v = parse_version(kind, raw)
        if v is not None:
            parsed.append(v)
    parsed.sort(key=lambda v: v.key())
    stable = [v for v in parsed if not is_prerelease(kind, v)]
    latest = stable[-1] if stable else None
    target = None
    for v in parsed:
        if allowed(cur, v, level, kind):
            target = v
    latest_kind = bump_kind(cur, latest) if latest is not None and latest.key() > cur.key() else None
    return (target.raw if target else None, latest.raw if latest else None, latest_kind)


# =============================================================================================
# Discovery
# =============================================================================================
def rel(root, path):
    r = os.path.relpath(path, root)
    return "." if r == "." else r.replace(os.sep, "/")


def match_any(path, patterns):
    return any(fnmatch.fnmatch(path, p) or fnmatch.fnmatch(path + "/", p) for p in patterns)


def node_workspaces(pkg_json, d):
    ws = pkg_json.get("workspaces")
    if isinstance(ws, dict):
        ws = ws.get("packages")
    patterns = list(ws) if isinstance(ws, list) else []
    pnpm_ws = os.path.join(d, "pnpm-workspace.yaml")
    if os.path.exists(pnpm_ws):
        in_pk = False
        for line in read(pnpm_ws).splitlines():
            if re.match(r"^packages\s*:", line):
                in_pk = True
                continue
            if in_pk:
                m = re.match(r"^\s*-\s*['\"]?([^'\"#]+?)['\"]?\s*(#.*)?$", line)
                if m:
                    patterns.append(m.group(1).strip())
                elif line.strip() and not line.startswith((" ", "\t", "-")):
                    in_pk = False
    return patterns


def expand_workspace(d, patterns):
    members = []
    for pat in patterns:
        if pat.startswith("!"):
            continue
        pat = pat.rstrip("/")
        parts = pat.split("/")
        cands = [d]
        for part in parts:
            nxt = []
            for c in cands:
                if part == "**":
                    for dirpath, dirnames, _ in os.walk(c):
                        dirnames[:] = [x for x in dirnames if x not in PRUNE_DIRS]
                        nxt.append(dirpath)
                elif any(ch in part for ch in "*?["):
                    try:
                        for name in sorted(os.listdir(c)):
                            if fnmatch.fnmatch(name, part) and os.path.isdir(os.path.join(c, name)) \
                                    and name not in PRUNE_DIRS:
                                nxt.append(os.path.join(c, name))
                    except OSError:
                        pass
                else:
                    p = os.path.join(c, part)
                    if os.path.isdir(p):
                        nxt.append(p)
            cands = nxt
        for c in cands:
            if os.path.isfile(os.path.join(c, "package.json")) and os.path.abspath(c) != os.path.abspath(d):
                members.append(os.path.abspath(c))
    excluded = [p[1:].rstrip("/") for p in patterns if p.startswith("!")]
    out = []
    for m in sorted(set(members)):
        r = rel(d, m)
        if not any(fnmatch.fnmatch(r, e) for e in excluded):
            out.append(m)
    return out


def detect_node_pm(d, pkg_json, lock_dir):
    pm_field = str(pkg_json.get("packageManager") or "")
    for name in ("pnpm", "yarn", "npm", "bun"):
        if pm_field.startswith(name + "@") or pm_field == name:
            ver = pm_field.split("@", 1)[1] if "@" in pm_field else ""
            if name == "yarn":
                return ("yarn-berry" if ver and not ver.startswith("1.") else "yarn"), "packageManager field"
            return name, "packageManager field"
    for lock, pm in (("pnpm-lock.yaml", "pnpm"), ("yarn.lock", "yarn"), ("package-lock.json", "npm"),
                     ("npm-shrinkwrap.json", "npm"), ("bun.lockb", "bun"), ("bun.lock", "bun")):
        if os.path.exists(os.path.join(lock_dir, lock)):
            if pm == "yarn":
                txt = read(os.path.join(lock_dir, lock))[:400]
                if "__metadata:" in read(os.path.join(lock_dir, lock))[:2000] or ".yarnrc.yml" in os.listdir(lock_dir):
                    return "yarn-berry", lock
                if "# yarn lockfile v1" in txt:
                    return "yarn", lock
                return "yarn", lock
            return pm, lock
    return "npm", "default (no lock file)"


def node_framework(pkg_json, d):
    deps = {}
    for sec in ("dependencies", "devDependencies"):
        deps.update(pkg_json.get(sec) or {})
    if "@angular/core" in deps or os.path.exists(os.path.join(d, "angular.json")):
        return "angular"
    if "react" in deps:
        return "react"
    return "nodejs"


def discover(root, max_depth, only, includes, excludes):
    root = os.path.abspath(root)
    apps = []
    claimed = set()  # dirs belonging to a workspace / multi-module app
    node_dirs, py_dirs, mvn_dirs, net_projects, net_cpm, unsupported = [], [], [], [], [], []
    for dirpath, dirnames, filenames in os.walk(root):
        depth = 0 if dirpath == root else rel(root, dirpath).count("/") + 1
        dirnames[:] = sorted(x for x in dirnames if x not in PRUNE_DIRS and not x.startswith(".dep-update"))
        if depth >= max_depth:
            dirnames[:] = []
        fs = set(filenames)
        if "package.json" in fs:
            node_dirs.append(dirpath)
        py_files = sorted(f for f in fs if re.match(r"^(.*[-_.])?requirements([-_.].*)?\.(txt|in)$", f))
        if "pyproject.toml" in fs or py_files:
            py_dirs.append(dirpath)
        if "pom.xml" in fs:
            mvn_dirs.append(dirpath)
        for f in sorted(fs):
            if f.endswith((".csproj", ".fsproj", ".vbproj")):
                net_projects.append(os.path.join(dirpath, f))
        if "Directory.Packages.props" in fs:
            net_cpm.append(dirpath)
        for f, what in (("build.gradle", "gradle"), ("build.gradle.kts", "gradle"), ("go.mod", "go"),
                        ("Cargo.toml", "rust"), ("composer.json", "php"), ("Gemfile", "ruby"), ("Pipfile", "pipenv")):
            if f in fs:
                unsupported.append((dirpath, what, f))

    def add(app):
        r = app["path"]
        if includes and not match_any(r, includes):
            return
        if excludes and match_any(r, excludes):
            return
        if only and app["tech_group"] not in only:
            return
        app["id"] = "%s-%s" % (re.sub(r"[^A-Za-z0-9]+", "_", r if r != "." else "root").strip("_") or "root",
                               app["tech_group"])
        apps.append(app)

    # ---- Node (workspace roots first)
    for d in node_dirs:
        pj = jload(os.path.join(d, "package.json"), {}) or {}
        pats = node_workspaces(pj, d)
        if pats:
            members = expand_workspace(d, pats)
            for m in members:
                claimed.add(("node", m))
            pm, why = detect_node_pm(d, pj, d)
            manifests = [rel(root, os.path.join(d, "package.json"))] + [rel(root, os.path.join(m, "package.json")) for m in members]
            fw = set(node_framework(jload(os.path.join(root, mf), {}) or {}, os.path.dirname(os.path.join(root, mf))) for mf in manifests)
            framework = "angular" if "angular" in fw else ("react" if "react" in fw else "nodejs")
            add({"path": rel(root, d), "tech_group": "node", "technology": framework, "package_manager": pm,
                 "pm_reason": why, "manifests": manifests,
                 "locks": [rel(root, os.path.join(d, x)) for x in NODE_LOCKS if os.path.exists(os.path.join(d, x))],
                 "workspace_members": [rel(root, m) for m in members], "notes": ["workspace root (%d members)" % len(members)]})
    for d in node_dirs:
        if ("node", os.path.abspath(d)) in claimed:
            continue
        pj = jload(os.path.join(d, "package.json"), None)
        if pj is None:
            unsupported.append((d, "node", "package.json (invalid JSON)"))
            continue
        if node_workspaces(pj, d):
            continue
        deps = sum(len(pj.get(s) or {}) for s in ("dependencies", "devDependencies", "optionalDependencies"))
        pm, why = detect_node_pm(d, pj, d)
        add({"path": rel(root, d), "tech_group": "node", "technology": node_framework(pj, d), "package_manager": pm,
             "pm_reason": why, "manifests": [rel(root, os.path.join(d, "package.json"))],
             "locks": [rel(root, os.path.join(d, x)) for x in NODE_LOCKS if os.path.exists(os.path.join(d, x))],
             "workspace_members": [], "notes": [] if deps else ["no dependencies declared"]})

    # ---- Python
    for d in py_dirs:
        files = sorted(os.listdir(d))
        req = [f for f in files if re.match(r"^(.*[-_.])?requirements([-_.].*)?\.(txt|in)$", f)]
        req_sub = []
        if os.path.isdir(os.path.join(d, "requirements")):
            req_sub = ["requirements/" + f for f in sorted(os.listdir(os.path.join(d, "requirements")))
                       if f.endswith((".txt", ".in"))]
        manifests, locks, notes = [], [], []
        pm, why = "pip", "requirements files"
        pyproject = os.path.join(d, "pyproject.toml")
        if os.path.exists(pyproject):
            text = read(pyproject)
            if os.path.exists(os.path.join(d, "poetry.lock")) or re.search(r"^\[tool\.poetry", text, re.M):
                pm, why = "poetry", "poetry.lock" if os.path.exists(os.path.join(d, "poetry.lock")) else "[tool.poetry]"
                if os.path.exists(os.path.join(d, "poetry.lock")):
                    locks.append("poetry.lock")
            elif os.path.exists(os.path.join(d, "uv.lock")) or re.search(r"^\[tool\.uv", text, re.M):
                pm, why = "uv", "uv.lock" if os.path.exists(os.path.join(d, "uv.lock")) else "[tool.uv]"
                if os.path.exists(os.path.join(d, "uv.lock")):
                    locks.append("uv.lock")
            elif os.path.exists(os.path.join(d, "pdm.lock")):
                pm, why = "pdm", "pdm.lock"
            elif re.search(r"^\[project\]", text, re.M):
                pm, why = "pip", "pyproject.toml [project] (PEP 621)"
            else:
                notes.append("pyproject.toml has no [project] or [tool.poetry] dependencies (build config only)")
                text = None
            if text is not None:
                manifests.append("pyproject.toml")
        manifests += req + req_sub
        if not manifests:
            continue
        if pm == "pdm":
            unsupported.append((d, "pdm", "pdm.lock"))
            continue
        add({"path": rel(root, d), "tech_group": "python", "technology": "python", "package_manager": pm,
             "pm_reason": why, "manifests": [rel(root, os.path.join(d, m)) for m in manifests],
             "locks": [rel(root, os.path.join(d, x)) for x in locks], "workspace_members": [], "notes": notes})

    # ---- Maven (aggregators claim their modules)
    def pom_modules(d):
        try:
            text = read(os.path.join(d, "pom.xml"))
        except OSError:
            return []
        text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
        mods = re.findall(r"<module>\s*([^<]+?)\s*</module>", text)
        out = []
        for m in mods:
            p = os.path.abspath(os.path.join(d, m))
            if os.path.isfile(p):  # module may point to a pom file
                p = os.path.dirname(p)
            if os.path.isfile(os.path.join(p, "pom.xml")):
                out.append(p)
        return out

    def all_modules(d, seen):
        for m in pom_modules(d):
            if m not in seen:
                seen.add(m)
                all_modules(m, seen)
        return seen

    roots = []
    for d in mvn_dirs:
        if any(os.path.abspath(d) in all_modules(r, set()) for r in mvn_dirs if r != d):
            continue
        roots.append(d)
    for d in roots:
        mods = sorted(all_modules(d, set()))
        poms = [rel(root, os.path.join(d, "pom.xml"))] + [rel(root, os.path.join(m, "pom.xml")) for m in mods]
        add({"path": rel(root, d), "tech_group": "maven", "technology": "java-maven",
             "package_manager": "maven-wrapper" if os.path.exists(os.path.join(d, "mvnw")) else "maven",
             "pm_reason": "mvnw" if os.path.exists(os.path.join(d, "mvnw")) else "pom.xml",
             "manifests": poms, "locks": [], "workspace_members": [rel(root, m) for m in mods],
             "notes": ["multi-module (%d modules)" % len(mods)] if mods else []})

    # ---- .NET (Central Package Management groups projects under Directory.Packages.props)
    cpm_roots = []
    for d in net_cpm:
        text = read(os.path.join(d, "Directory.Packages.props"))
        if re.search(r"<ManagePackageVersionsCentrally>\s*true", text, re.I):
            cpm_roots.append(os.path.abspath(d))
    grouped = {}
    for proj in net_projects:
        pdir = os.path.abspath(os.path.dirname(proj))
        owner = None
        for c in sorted(cpm_roots, key=len, reverse=True):
            if pdir == c or pdir.startswith(c + os.sep):
                owner = c
                break
        grouped.setdefault(owner or proj, []).append(proj)
    for key, projs in sorted(grouped.items()):
        if os.path.isdir(key):
            d = key
            manifests = [rel(root, os.path.join(d, "Directory.Packages.props"))] + [rel(root, p) for p in projs]
            notes = ["central package management (%d projects)" % len(projs)]
        else:
            d = os.path.dirname(key)
            manifests = [rel(root, key)]
            notes = []
        locks = [rel(root, os.path.join(os.path.dirname(p), "packages.lock.json")) for p in projs
                 if os.path.exists(os.path.join(os.path.dirname(p), "packages.lock.json"))]
        add({"path": rel(root, d), "tech_group": "dotnet", "technology": "dotnet", "package_manager": "dotnet",
             "pm_reason": "Directory.Packages.props" if os.path.isdir(key) else os.path.basename(key),
             "manifests": manifests, "locks": locks, "workspace_members": [], "notes": notes,
             "projects": [rel(root, p) for p in projs]})
    # make ids unique
    seen = {}
    for a in apps:
        if a["id"] in seen:
            seen[a["id"]] += 1
            a["id"] = "%s_%d" % (a["id"], seen[a["id"]])
        else:
            seen[a["id"]] = 1
    return {"root": root, "apps": apps,
            "unsupported": [{"path": rel(root, d), "technology": w, "file": f} for d, w, f in unsupported
                            if not (includes and not match_any(rel(root, d), includes))
                            and not (excludes and match_any(rel(root, d), excludes))]}


# =============================================================================================
# Node
# =============================================================================================
NODE_SPEC = re.compile(r"^(\^|~|>=|=|v)?(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$")
NODE_SECTIONS = ("dependencies", "devDependencies", "optionalDependencies")


def node_lock_versions(root, app):
    """name -> {member_path: version} resolved from the app's lock file (or node_modules)."""
    out = {}
    app_dir = os.path.join(root, app["path"])
    pm = app["package_manager"]
    members = ["."] + [rel(app_dir, os.path.join(root, m)) for m in app.get("workspace_members", [])]

    def put(name, member, ver):
        if ver:
            out.setdefault(name, {})[member] = ver

    pl = os.path.join(app_dir, "package-lock.json")
    if not os.path.exists(pl):
        pl = os.path.join(app_dir, "npm-shrinkwrap.json")
    if pm == "npm" and os.path.exists(pl):
        lock = jload(pl, {}) or {}
        pk = lock.get("packages") or {}
        for key, meta in pk.items():
            if "node_modules/" not in key:
                continue
            prefix, _, name = key.rpartition("node_modules/")
            prefix = prefix.rstrip("/") or "."
            if "node_modules" in prefix:
                continue  # transitive nested
            put(name, prefix, meta.get("version"))
        if not pk:  # lockfile v1
            for name, meta in (lock.get("dependencies") or {}).items():
                put(name, ".", meta.get("version"))
    elif pm == "pnpm" and os.path.exists(os.path.join(app_dir, "pnpm-lock.yaml")):
        for (importer, name), ver in pnpm_lock_versions(read(os.path.join(app_dir, "pnpm-lock.yaml"))).items():
            put(name, importer, ver)
    elif pm in ("yarn", "yarn-berry") and os.path.exists(os.path.join(app_dir, "yarn.lock")):
        text = read(os.path.join(app_dir, "yarn.lock"))
        entries = re.split(r"\n(?=\S)", text)
        resolved = {}
        for e in entries:
            lines = e.splitlines()
            if not lines or lines[0].startswith("#") or lines[0].startswith("__metadata"):
                continue
            keys = [k.strip().strip('"') for k in lines[0].rstrip(":").split(",")]
            vm = re.search(r'^\s+version:?\s+"?([^"\s]+)"?', e, re.M)
            if not vm:
                continue
            for k in keys:
                resolved[k] = vm.group(1)
        for m in members:
            pj = jload(os.path.join(app_dir, m, "package.json"), {}) or {}
            for sec in NODE_SECTIONS:
                for name, spec in (pj.get(sec) or {}).items():
                    for key in ("%s@%s" % (name, spec), "%s@npm:%s" % (name, spec)):
                        if key in resolved:
                            put(name, m, resolved[key])
                            break
    # fallback: installed node_modules
    for m in members:
        pj = jload(os.path.join(app_dir, m, "package.json"), {}) or {}
        for sec in NODE_SECTIONS:
            for name in (pj.get(sec) or {}):
                if out.get(name, {}).get(m) or out.get(name, {}).get("."):
                    continue
                for base in (os.path.join(app_dir, m), app_dir):
                    ipj = jload(os.path.join(base, "node_modules", name, "package.json"), None)
                    if ipj and ipj.get("version"):
                        put(name, m, ipj["version"])
                        break
    return out


def pnpm_lock_versions(text):
    """(importer, name) -> version for pnpm-lock.yaml v5/v6/v9 (indentation based, no YAML lib)."""
    out = {}
    sections = ("dependencies", "devDependencies", "optionalDependencies")
    mode = importer = sec = name = None

    def clean(v):
        v = v.strip().strip("'\"")
        if v.startswith(("link:", "file:", "workspace:")):
            return None
        return re.split(r"[(_]", v, 1)[0] or None

    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        s = line.strip()
        key, _, val = s.partition(":")
        if s.startswith("'") or s.startswith('"'):
            q = s[0]
            key = s[1:s.index(q, 1)]
            val = s[s.index(q, 1) + 1:].lstrip(":")
        key, val = key.strip(), val.strip()
        if indent == 0:
            if key == "importers":
                mode, importer = "imp", None
            elif key in sections:
                mode, importer, sec = "top", ".", key
            else:
                mode = None
            name = None
            continue
        if mode == "imp":
            if indent == 2:
                importer, sec, name = key, None, None
            elif indent == 4:
                sec, name = (key if key in sections else None), None
            elif indent == 6 and sec:
                name = key
                if val:
                    v = clean(val)
                    if v:
                        out[(importer, name)] = v
                    name = None
            elif indent == 8 and sec and name and key == "version":
                v = clean(val)
                if v:
                    out[(importer, name)] = v
        elif mode == "top":
            if indent == 2:
                name = key
                if val:
                    v = clean(val)
                    if v:
                        out[(".", name)] = v
                    name = None
            elif indent == 4 and name and key == "version":
                v = clean(val)
                if v:
                    out[(".", name)] = v
    return out


def npm_versions(name, cwd, npm_cmd):
    try:
        p = subprocess.run([npm_cmd, "view", name, "versions", "--json"], cwd=cwd, capture_output=True,
                           text=True, timeout=90)
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, "npm view failed: %s" % exc
    if p.returncode != 0:
        err = (p.stderr or p.stdout).strip().splitlines()
        return None, "registry lookup failed: %s" % (err[-1] if err else p.returncode)
    try:
        data = json.loads(p.stdout or "[]")
    except ValueError:
        return None, "unparseable registry response"
    if isinstance(data, str):
        data = [data]
    return data, None


def node_deps(root, app):
    """Direct dependencies of every manifest of the app."""
    rows = []
    app_dir = os.path.join(root, app["path"])
    locked = node_lock_versions(root, app)
    local_names = set()
    for mf in app["manifests"]:
        n = (jload(os.path.join(root, mf), {}) or {}).get("name")
        if n:
            local_names.add(n)
    for mf in app["manifests"]:
        pj = jload(os.path.join(root, mf), {}) or {}
        member = rel(app_dir, os.path.dirname(os.path.join(root, mf)))
        for sec in NODE_SECTIONS:
            for name, spec in (pj.get(sec) or {}).items():
                spec = str(spec)
                row = {"name": name, "manifest": mf, "section": sec, "spec": spec, "member": member}
                m = NODE_SPEC.match(spec.strip())
                cur = (locked.get(name, {}).get(member) or locked.get(name, {}).get("."))
                if name in local_names:
                    row.update(status="SKIP", reason="package of this workspace", current=cur)
                    rows.append(row)
                    continue
                if not m:
                    if spec.startswith(("workspace:", "file:", "link:", "portal:")):
                        row.update(status="SKIP", reason="local/workspace reference")
                    elif spec.startswith(("git", "http", "github:")) or "/" in spec and not spec.startswith("@"):
                        row.update(status="SKIP", reason="git/url dependency")
                    elif spec.startswith("npm:"):
                        row.update(status="SKIP", reason="npm alias")
                    else:
                        row.update(status="SKIP", reason="range '%s' is not a simple version (^x.y.z / ~x.y.z / x.y.z)" % spec)
                    row["current"] = cur
                else:
                    row["prefix"] = "" if m.group(1) in (None, "=", "v") else m.group(1)
                    row["current"] = cur or m.group(2)
                    row["current_source"] = "lock" if cur else "manifest"
                rows.append(row)
    return rows


def plan_node(root, app, level, exclude_deps, allow_fw_major, npm_cmd, jobs):
    rows = node_deps(root, app)
    app_dir = os.path.join(root, app["path"])
    names = sorted(set(r["name"] for r in rows if "status" not in r))
    versions = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = {ex.submit(npm_versions, n, app_dir, npm_cmd): n for n in names}
        for f in concurrent.futures.as_completed(futs):
            versions[futs[f]] = f.result()
    for r in rows:
        if "status" in r:
            continue
        if match_any(r["name"], exclude_deps):
            r.update(status="SKIP", reason="excluded by --exclude-deps")
            continue
        vers, err = versions.get(r["name"], (None, "no lookup"))
        if vers is None:
            r.update(status="FAILED", reason=err)
            continue
        lvl = level
        fam = ANGULAR_FAMILY if app["technology"] == "angular" else (REACT_FAMILY if app["technology"] == "react" else None)
        if level == "major" and fam and fam.match(r["name"]) and not allow_fw_major:
            lvl = "minor"
            r["held_reason"] = ("Angular major upgrades must use 'ng update' (or --allow-framework-major)"
                                if app["technology"] == "angular" else
                                "React major upgrade needs code migration (use --allow-framework-major)")
        target, latest, latest_kind = choose(r["current"], vers, lvl, "node")
        r.update(target=target, latest=latest, latest_kind=latest_kind)
    # keep framework packages in lockstep (same version across the group)
    for core in (ANGULAR_CORE, REACT_CORE):
        group = [r for r in rows if core.match(r["name"]) and r.get("target") is not None]
        pinned = [r for r in rows if core.match(r["name"]) and "status" not in r]
        if len(pinned) > 1 and group:
            common = None
            for r in pinned:
                cand = r.get("target") or r["current"]
                v = SemVer(cand)
                if common is None or v.key() < common.key():
                    common = v
            for r in pinned:
                if r.get("target") and SemVer(r["target"]).key() != common.key():
                    if SemVer(common.raw).key() > SemVer(r["current"]).key():
                        r["target"] = common.raw
                    else:
                        r["target"] = None
                    r["lockstep"] = "aligned with %s framework packages at %s" % (
                        "Angular" if core is ANGULAR_CORE else "React", common.raw)
            unit = ",".join(sorted(set(r["name"] for r in pinned if r.get("target"))))
            for r in pinned:
                if r.get("target"):
                    r["unit"] = unit
    finalize_plan(rows, level, "node")
    return rows


def finalize_plan(rows, level, kind):
    for r in rows:
        if "status" in r:
            continue
        if r.get("target"):
            r["status"] = "PLANNED"
            if r.get("held_reason") and r.get("latest_kind") == "major":
                r["note"] = "%s; major %s available" % (r["held_reason"], r.get("latest"))
            r["update_type"] = bump_kind(parse_version(kind, r["current"]), parse_version(kind, r["target"]))
            if r.get("prefix") is not None and "new_spec" not in r:
                r["new_spec"] = r["prefix"] + r["target"]
        else:
            r["status"] = "SKIP"
            if r.get("latest_kind") and r.get("latest"):
                r["reason"] = r.get("held_reason") or "%s update to %s available; not allowed by --level %s" % (
                    r["latest_kind"], r["latest"], level)
            else:
                r["reason"] = "up to date"


def rewrite_node(root, app, rows, mode, subset):
    by_file = {}
    for r in rows:
        if r.get("status") != "PLANNED" or (subset is not None and r["name"] not in subset):
            continue
        by_file.setdefault(r["manifest"], []).append(r)
    for mf, items in by_file.items():
        path = os.path.join(root, mf)
        text = read(path)
        original = text
        try:
            for r in items:
                spec = r["target"] if mode == "exact" else r["new_spec"]
                # surgical text edit: keep formatting, only replace this dependency's value in its section
                pat = re.compile(r'("%s"\s*:\s*\{)([^{}]*?)(\})' % re.escape(r["section"]), re.S)
                sm = pat.search(text)
                if not sm:
                    raise ValueError("section %s not found" % r["section"])
                body = sm.group(2)
                dep_pat = re.compile(r'("%s"\s*:\s*")([^"]*)(")' % re.escape(r["name"]))
                if not dep_pat.search(body):
                    raise ValueError("%s not found in %s" % (r["name"], r["section"]))
                body = dep_pat.sub(lambda m: m.group(1) + spec + m.group(3), body, count=1)
                text = text[:sm.start(2)] + body + text[sm.end(2):]
            json.loads(text)  # must stay valid JSON
        except ValueError:
            # fall back to a JSON round trip (keeps key order and indentation width)
            from collections import OrderedDict
            data = json.loads(original, object_pairs_hook=OrderedDict)
            for r in items:
                if r["name"] not in (data.get(r["section"]) or {}):
                    raise RuntimeError("%s not found in %s/%s" % (r["name"], mf, r["section"]))
                data[r["section"]][r["name"]] = r["target"] if mode == "exact" else r["new_spec"]
            im = re.search(r'\n([ \t]+)"', original)
            indent = im.group(1) if im else "  "
            text = json.dumps(data, indent=indent if "\t" in indent else len(indent), ensure_ascii=False)
            text += "\n" if original.endswith("\n") else ""
        write(path, text)


# =============================================================================================
# Python
# =============================================================================================
REQ_LINE = re.compile(r"^(?P<lead>\s*)(?P<name>[A-Za-z0-9][A-Za-z0-9._-]*)(?P<extras>\s*\[[^\]]*\])?\s*"
                      r"(?P<op>===|==|~=|>=)\s*(?P<ver>[0-9][0-9A-Za-z.!+*_-]*)(?P<rest>(?:\s*,\s*<\s*[0-9][^;#\s]*)?)"
                      r"(?P<tail>\s*(?:;[^#]*)?(?:\s+#.*)?)$")
PEP508 = re.compile(r"^(?P<name>[A-Za-z0-9][A-Za-z0-9._-]*)(?P<extras>\s*\[[^\]]*\])?\s*"
                    r"(?P<op>===|==|~=|>=|\^|~)\s*(?P<ver>[0-9][0-9A-Za-z.!+_-]*)"
                    r"(?P<rest>(?:\s*,\s*<\s*[0-9][0-9A-Za-z.!+_-]*)?)(?P<tail>\s*(?:;.*)?)$")


def canon(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def python_index():
    for var in ("PIP_INDEX_URL", "UV_INDEX_URL", "UV_DEFAULT_INDEX"):
        if os.environ.get(var):
            return os.environ[var].rstrip("/")
    return "https://pypi.org/simple"


def eval_requires_python(spec, pyver):
    """True if python version tuple pyver satisfies a Requires-Python spec (best effort)."""
    if not spec:
        return True
    for clause in spec.split(","):
        clause = clause.strip()
        m = re.match(r"^(~=|==|!=|<=|>=|<|>)\s*([0-9][0-9.*]*)$", clause)
        if not m:
            continue
        op, v = m.groups()
        if v.endswith(".*"):
            parts = tuple(int(x) for x in v[:-2].split(".") if x)
            match = tuple(pyver[:len(parts)]) == parts
            if op == "==" and not match:
                return False
            if op == "!=" and match:
                return False
            continue
        parts = tuple(int(x) for x in v.split(".") if x)
        cmp_v = tuple(pyver[:max(len(parts), 2)]) + (0,) * max(0, len(parts) - len(pyver))
        p = parts + (0,) * (len(cmp_v) - len(parts))
        ok = {"<": cmp_v < p, "<=": cmp_v <= p, ">": cmp_v > p, ">=": cmp_v >= p, "==": cmp_v == p,
              "!=": cmp_v != p, "~=": cmp_v >= p and cmp_v[:len(parts) - 1] == p[:len(parts) - 1]}[op]
        if not ok:
            return False
    return True


def pypi_versions(name, pyver):
    url = "%s/%s/" % (python_index(), canon(name))
    req = urllib.request.Request(url, headers={"Accept": "application/vnd.pypi.simple.v1+json, text/html;q=0.1",
                                               "User-Agent": "dep-update/1.0"})
    last = None
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=40) as resp:
                ctype = resp.headers.get("Content-Type", "")
                body = resp.read().decode("utf-8", "replace")
            break
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None, "package not found on index %s" % python_index()
            last = "index HTTP %s" % exc.code
        except (urllib.error.URLError, OSError) as exc:
            last = "index unreachable: %s" % exc
        time.sleep(1 + attempt)
    else:
        return None, last
    good = {}
    if "json" in ctype:
        data = json.loads(body)
        for f in data.get("files", []):
            v = file_version(f.get("filename", ""), name)
            if not v:
                continue
            ok = not f.get("yanked") and eval_requires_python(f.get("requires-python"), pyver)
            good[v] = good.get(v, False) or ok
    else:
        for m in re.finditer(r'<a [^>]*?(?:data-requires-python="([^"]*)")?[^>]*>([^<]+)</a>', body):
            v = file_version(m.group(2), name)
            if v:
                rp = (m.group(1) or "").replace("&gt;", ">").replace("&lt;", "<")
                good[v] = good.get(v, False) or eval_requires_python(rp, pyver)
    return [v for v, ok in good.items() if ok], None


def file_version(filename, name):
    base = canon(name).replace("-", "[-_.]")
    m = re.match(r"(?i)^%s-(.+?)(?:-py\d.*|-cp\d.*|-\d+-.*)?\.(?:whl|tar\.gz|zip|tar\.bz2|egg)$" % base, filename)
    if not m:
        return None
    v = m.group(1)
    if v.endswith(".tar"):
        v = v[:-4]
    if filename.endswith(".whl"):
        v = filename.split("-")[1]
    return v if PEP440.match(v) else None


def python_target_version(root, app):
    pp = os.path.join(root, app["path"], "pyproject.toml")
    if os.path.exists(pp):
        m = re.search(r'^\s*requires-python\s*=\s*["\']([^"\']+)', read(pp), re.M) or \
            re.search(r'^\s*python\s*=\s*["\']\s*[\^~>=]*\s*(\d+\.\d+)', read(pp), re.M)
        if m:
            vm = re.search(r"(\d+)\.(\d+)", m.group(1))
            if vm:
                return (int(vm.group(1)), int(vm.group(2)), 0), "project (%s)" % m.group(1)
    return tuple(sys.version_info[:3]), "interpreter %d.%d" % sys.version_info[:2]


def toml_lock_versions(path):
    out = {}
    if not os.path.exists(path):
        return out
    name = None
    for line in read(path).splitlines():
        if line.strip() == "[[package]]":
            name = None
            continue
        m = re.match(r'^name\s*=\s*"([^"]+)"', line)
        if m:
            name = canon(m.group(1))
            continue
        m = re.match(r'^version\s*=\s*"([^"]+)"', line)
        if m and name and name not in out:
            out[name] = m.group(1)
    return out


def section_spans(text):
    """[(header, start, end)] of TOML tables."""
    heads = [(m.group(1).strip(), m.start(), m.end()) for m in re.finditer(r"^\[([^\[\]]+)\]\s*$", text, re.M)]
    out = []
    for i, (h, s, e) in enumerate(heads):
        out.append((h, e, heads[i + 1][1] if i + 1 < len(heads) else len(text)))
    return out


def python_deps(root, app):
    rows = []
    app_dir = os.path.join(root, app["path"])
    lock = {}
    for lk in app.get("locks", []):
        lock.update(toml_lock_versions(os.path.join(root, lk)))
    for mf in app["manifests"]:
        path = os.path.join(root, mf)
        base = os.path.basename(mf)
        text = read(path)
        if base == "pyproject.toml":
            rows += pyproject_deps(mf, text, lock, app["package_manager"])
            continue
        # requirements file
        generated = "autogenerated by pip-compile" in text[:600] or "uv pip compile" in text[:600]
        hashed = "--hash" in text
        for i, line in enumerate(text.splitlines()):
            s = line.strip()
            if not s or s.startswith("#"):
                continue
            if s.startswith(("-r", "-c", "--requirement", "--constraint", "-e", "--", "git+", "http")) or "://" in s or s.startswith("."):
                continue
            m = REQ_LINE.match(line)
            name = re.match(r"^\s*([A-Za-z0-9][A-Za-z0-9._-]*)", line)
            row = {"name": name.group(1) if name else s, "manifest": mf, "section": "requirements", "line": i,
                   "spec": s.split(" #")[0].strip()}
            if generated:
                row.update(status="SKIP", reason="generated by pip-compile/uv; update the .in source instead",
                           current=(m.group("ver") if m else None))
            elif hashed:
                row.update(status="SKIP", reason="hash-pinned requirements; regenerate with pip-compile --generate-hashes",
                           current=(m.group("ver") if m else None))
            elif not m:
                row.update(status="SKIP", reason="unpinned or complex specifier (only ==, ~=, >= are updated)",
                           current=lock.get(canon(row["name"])))
            elif "*" in m.group("ver"):
                row.update(status="SKIP", reason="wildcard pin", current=m.group("ver"))
            else:
                row.update(op=m.group("op"), current=lock.get(canon(row["name"])) or m.group("ver"),
                           floor=m.group("ver"), upper=m.group("rest"))
            rows.append(row)
    return rows


def toml_arrays(body, key_regex):
    """Yield (key, inner_text) for `key = [ ... ]` arrays, honouring quotes and nested brackets."""
    for km in re.finditer(r"^(%s)\s*=\s*\[" % key_regex, body, re.M):
        i, depth, quote = km.end(), 1, None
        while i < len(body) and depth:
            ch = body[i]
            if quote:
                if ch == "\\":
                    i += 1
                elif ch == quote:
                    quote = None
            elif ch in "\"'":
                quote = ch
            elif ch == "#":
                nl = body.find("\n", i)
                i = len(body) if nl < 0 else nl
                continue
            elif ch == "[":
                depth += 1
            elif ch == "]":
                depth -= 1
            i += 1
        yield km.group(1), body[km.end():i - 1]


def pyproject_deps(mf, text, lock, pm):
    rows = []
    spans = section_spans(text)
    for head, s, e in spans:
        body = text[s:e]
        # PEP 621 / PEP 735 lists of requirement strings
        lists = []
        if head == "project":
            for _, inner in toml_arrays(body, "dependencies"):
                lists.append(("project.dependencies", inner))
        elif head in ("project.optional-dependencies", "dependency-groups"):
            for key, inner in toml_arrays(body, r"[A-Za-z0-9_.-]+"):
                lists.append(("%s.%s" % (head, key), inner))
        for label, inner in lists:
            for sm in re.finditer(r'"([^"]+)"|\'([^\']+)\'', inner):
                req = sm.group(1) or sm.group(2)
                if req.startswith("{"):
                    continue
                rows.append(pep508_row(mf, label, req, lock))
        # Poetry tables
        if pm == "poetry" and re.match(r"^tool\.poetry(\.group\.[^.]+)?\.(dev-)?dependencies$", head):
            for lm in re.finditer(r'^([A-Za-z0-9_.-]+)\s*=\s*(.+)$', body, re.M):
                name, val = lm.group(1), lm.group(2).strip()
                if canon(name) == "python":
                    continue
                vm = re.match(r'^"([^"]*)"', val) or re.search(r'version\s*=\s*"([^"]*)"', val)
                row = {"name": name, "manifest": mf, "section": head, "spec": val, "style": "poetry"}
                if not vm:
                    row.update(status="SKIP", reason="path/git/url dependency", current=lock.get(canon(name)))
                else:
                    spec = vm.group(1).strip()
                    pm2 = re.match(r"^(\^|~|==|>=|~=)?\s*([0-9][0-9A-Za-z.!+_-]*)$", spec)
                    if not pm2:
                        row.update(status="SKIP", reason="complex constraint '%s'" % spec, current=lock.get(canon(name)))
                    else:
                        row.update(op=pm2.group(1) or "", floor=pm2.group(2), poetry_spec=spec,
                                   current=lock.get(canon(name)) or pm2.group(2))
                rows.append(row)
    return rows


def pep508_row(mf, label, req, lock):
    row = {"name": re.split(r"[\s\[<>=!~;^]", req, 1)[0], "manifest": mf, "section": label, "spec": req,
           "style": "pep508", "raw": req}
    m = PEP508.match(req.strip())
    if not m:
        row.update(status="SKIP", reason="unpinned or complex specifier", current=lock.get(canon(row["name"])))
    else:
        row.update(op=m.group("op"), floor=m.group("ver"), upper=m.group("rest"),
                   current=lock.get(canon(row["name"])) or m.group("ver"))
    return row


def plan_python(root, app, level, exclude_deps, jobs):
    rows = python_deps(root, app)
    pyver, pysrc = python_target_version(root, app)
    names = sorted(set(canon(r["name"]) for r in rows if "status" not in r))
    versions = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=jobs) as ex:
        futs = {ex.submit(pypi_versions, n, pyver): n for n in names}
        for f in concurrent.futures.as_completed(futs):
            versions[futs[f]] = f.result()
    for r in rows:
        if "status" in r:
            continue
        if match_any(r["name"], exclude_deps) or match_any(canon(r["name"]), exclude_deps):
            r.update(status="SKIP", reason="excluded by --exclude-deps")
            continue
        vers, err = versions.get(canon(r["name"]), (None, "no lookup"))
        if vers is None:
            r.update(status="FAILED", reason=err)
            continue
        target, latest, latest_kind = choose(r["current"], vers, level, "python")
        if target and r.get("upper"):
            ub = parse_version("python", r["upper"].split("<", 1)[1].strip())
            if ub is not None and parse_version("python", target).key() >= ub.key():
                r["held_reason"] = "target %s is outside the declared upper bound %s" % (target, r["upper"].strip(", "))
                target = None
        r.update(target=target, latest=latest, latest_kind=latest_kind)
        if target:
            if r.get("style") == "poetry":
                r["new_spec"] = r["op"] + target
            elif r.get("op") == "~=":
                # keep the same precision as before (~=1.4 -> ~=1.6, ~=1.4.2 -> ~=1.4.5)
                prec = len(r["floor"].split("."))
                r["new_spec"] = ".".join(target.split(".")[:max(prec, 2)])
            else:
                r["new_spec"] = target
    finalize_plan(rows, level, "python")
    for r in rows:
        r["python_compat"] = pysrc
    return rows


def rewrite_python(root, app, rows, mode, subset):
    by_file = {}
    for r in rows:
        if r.get("status") != "PLANNED" or (subset is not None and r["name"] not in subset):
            continue
        by_file.setdefault(r["manifest"], []).append(r)
    for mf, items in by_file.items():
        path = os.path.join(root, mf)
        text = read(path)
        if os.path.basename(mf) != "pyproject.toml":
            lines = text.split("\n")
            for r in items:
                line = lines[r["line"]]
                m = REQ_LINE.match(line)
                if not m or canon(m.group("name")) != canon(r["name"]):
                    raise RuntimeError("line %d of %s changed unexpectedly" % (r["line"] + 1, mf))
                if mode == "exact":
                    op, ver, rest = "==", r["target"], ""
                else:
                    op, ver, rest = r["op"], r["new_spec"], r.get("upper") or ""
                lines[r["line"]] = "%s%s%s%s%s%s%s" % (m.group("lead"), m.group("name"), m.group("extras") or "",
                                                     op, ver, rest, m.group("tail") or "")
            write(path, "\n".join(lines))
            continue
        for r in items:
            spans = [sp for sp in section_spans(text) if sp[0] == r["section"] or
                     r["section"].startswith(sp[0] + ".") and sp[0] in ("project.optional-dependencies", "dependency-groups")
                     or (r["section"] == "project.dependencies" and sp[0] == "project")]
            if not spans:
                raise RuntimeError("section %s missing in %s" % (r["section"], mf))
            _, s0, e0 = spans[0]
            body = text[s0:e0]
            if r.get("style") == "poetry":
                new = ("==" + r["target"]) if mode == "exact" else r["new_spec"]
                lp = re.compile(r'^(%s\s*=\s*)(.*)$' % re.escape(r["name"]), re.M)
                lm = lp.search(body)
                if not lm:
                    raise RuntimeError("%s not found in %s" % (r["name"], r["section"]))
                val = lm.group(2)
                if val.lstrip().startswith('"'):
                    val2 = re.sub(r'^(\s*)"[^"]*"', lambda mm: '%s"%s"' % (mm.group(1), new), val, count=1)
                else:
                    val2 = re.sub(r'(version\s*=\s*)"[^"]*"', lambda mm: '%s"%s"' % (mm.group(1), new), val, count=1)
                body = body[:lm.start(2)] + val2 + body[lm.end(2):]
            else:
                found = None
                for sm in re.finditer(r'(["\'])([^"\'\n]+)\1', body):
                    pm = PEP508.match(sm.group(2).strip())
                    if pm and canon(pm.group("name")) == canon(r["name"]):
                        found = (sm, pm)
                        break
                if not found:
                    raise RuntimeError("requirement %s not found in %s [%s]" % (r["name"], mf, r["section"]))
                sm, pm = found
                if mode == "exact":
                    op, ver, upper = "==", r["target"], ""
                else:
                    op, ver, upper = r["op"], r["new_spec"], r.get("upper") or ""
                new_raw = "%s%s%s%s%s%s" % (pm.group("name"), pm.group("extras") or "", op, ver, upper, pm.group("tail") or "")
                body = body[:sm.start(2)] + new_raw + body[sm.end(2):]
            text = text[:s0] + body + text[e0:]
        write(path, text)


# =============================================================================================
# Maven / .NET
# =============================================================================================
def pom_props(path):
    text = re.sub(r"<!--.*?-->", "", read(path), flags=re.S)
    m = re.search(r"<properties>(.*?)</properties>", text, re.S)
    return dict(re.findall(r"<([A-Za-z0-9_.-]+)>\s*([^<\s][^<]*?)\s*</\1>", m.group(1))) if m else {}


def pom_coords(path):
    text = re.sub(r"<!--.*?-->", "", read(path), flags=re.S)
    text = re.sub(r"<(parent|dependencies|dependencyManagement|build|profiles|plugins)>.*?</\1>", "", text, flags=re.S)
    g = re.search(r"<groupId>\s*([^<]+?)\s*</groupId>", text)
    a = re.search(r"<artifactId>\s*([^<]+?)\s*</artifactId>", text)
    return "%s:%s" % (g.group(1) if g else "", a.group(1) if a else "")


def pom_deps(path, props=None):
    text = read(path)
    text_nc = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    props = dict(props or {}, **pom_props(path))
    out = []
    for blk in re.finditer(r"<(dependency|plugin|parent)>(.*?)</\1>", text_nc, re.S):
        b = blk.group(2)
        g = re.search(r"<groupId>\s*([^<]+?)\s*</groupId>", b)
        a = re.search(r"<artifactId>\s*([^<]+?)\s*</artifactId>", b)
        v = re.search(r"<version>\s*([^<]+?)\s*</version>", b)
        if not a:
            continue
        name = "%s:%s" % (g.group(1) if g else "org.apache.maven.plugins", a.group(1))
        ver = v.group(1) if v else None
        via = None
        if ver and ver.startswith("${") and ver.endswith("}"):
            via = ver[2:-1]
            ver = props.get(via, ver)
        out.append({"name": name, "kind": blk.group(1), "version": ver, "property": via})
    return out


def is_newer(old, new):
    a, b = parse_version("node", old), parse_version("node", new)
    if a is None or b is None:  # Maven qualifiers such as 30.0-jre / 1.2.3.Final
        na = [int(x) for x in re.findall(r"\d+", old)]
        nb = [int(x) for x in re.findall(r"\d+", new)]
        return nb > na
    return b.key() > a.key()


def plan_from_diff(root, app, before_dir, after_dir, kind):
    """Compare manifests before/after a tool-driven update (Maven versions plugin, dotnet)."""
    rows = []
    bprops, aprops, own = {}, {}, set()
    if kind == "maven":
        for mf in app["manifests"]:
            bprops.update(pom_props(os.path.join(before_dir, mf)))
            if os.path.exists(os.path.join(after_dir, mf)):
                aprops.update(pom_props(os.path.join(after_dir, mf)))
            own.add(pom_coords(os.path.join(before_dir, mf)).split(":")[1])
    for mf in app["manifests"]:
        b, a = os.path.join(before_dir, mf), os.path.join(after_dir, mf)
        if kind == "maven":
            bd = [d for d in pom_deps(b, bprops) if not (d["kind"] == "parent" and d["name"].split(":")[1] in own)]
            ad = pom_deps(a, aprops) if os.path.exists(a) else []
        else:
            bd, ad = net_refs(b), net_refs(a) if os.path.exists(a) else []
        amap = {}
        for d in ad:
            amap.setdefault((d["name"], d.get("kind")), d)
        for d in bd:
            n = amap.get((d["name"], d.get("kind")), {})
            row = {"name": d["name"], "manifest": mf, "section": d.get("kind", "PackageReference"),
                   "current": d["version"], "spec": d["version"]}
            if d.get("property"):
                row["section"] += " via ${%s}" % d["property"] if kind == "maven" else " via $(%s)" % d["property"]
            newer = n.get("version") and n["version"] != d["version"] and is_newer(d["version"], n["version"])
            if not d["version"] or d["version"].startswith("${"):
                row.update(status="SKIP", reason="version managed by parent/BOM/central file")
            elif n.get("version") and n["version"] != d["version"] and not newer:
                row.update(status="SKIP", reason="tool proposed %s which is not newer - ignored" % n["version"])
            elif newer:
                row.update(status="PLANNED", target=n["version"], new_spec=n["version"])
                cv, tv = parse_version("node", d["version"]), parse_version("node", n["version"])
                row["update_type"] = bump_kind(cv, tv) if cv and tv else "unknown"
            else:
                row.update(status="SKIP", reason="up to date or not allowed by --level")
            rows.append(row)
    return rows


def net_refs(path):
    text = read(path)
    props = dict(re.findall(r"<([A-Za-z0-9_.]+)>\s*([0-9][^<]*?)\s*</\1>", text))
    out = []
    for m in re.finditer(r"<(PackageReference|PackageVersion)\b([^>]*?)(/>|>(.*?)</\1>)", text, re.S):
        attrs, inner = m.group(2), m.group(4) or ""
        inc = re.search(r'\b(?:Include|Update)\s*=\s*"([^"]+)"', attrs)
        ver = re.search(r'\bVersion\s*=\s*"([^"]*)"', attrs) or re.search(r"<Version>\s*([^<]*?)\s*</Version>", inner)
        if not inc:
            continue
        v = ver.group(1) if ver else None
        prop = None
        if v and v.startswith("$(") and v.endswith(")"):
            prop = v[2:-1]
            v = props.get(prop, v)
        out.append({"name": inc.group(1), "kind": m.group(1), "version": v, "property": prop})
    return out


def plan_dotnet(root, app, outdated_json_paths, exclude_deps):
    """Build the plan from `dotnet list package --outdated --format json` outputs."""
    latest = {}
    for p in outdated_json_paths:
        data = jload(p, {}) or {}
        for proj in data.get("projects", []):
            for fw in proj.get("frameworks", []):
                for pk in fw.get("topLevelPackages", []):
                    lv = pk.get("latestVersion")
                    if lv and not lv.startswith("Not found"):
                        cur = latest.get(pk["id"])
                        if cur is None or (parse_version("node", lv) and parse_version("node", cur)
                                           and SemVer(lv).key() < SemVer(cur).key()):
                            latest[pk["id"]] = lv  # most conservative across frameworks
    rows = []
    for mf in app["manifests"]:
        for d in net_refs(os.path.join(root, mf)):
            row = {"name": d["name"], "manifest": mf, "section": d["kind"], "current": d["version"], "spec": d["version"]}
            if d["kind"] == "PackageReference" and d["version"] is None:
                row.update(status="SKIP", reason="version from Directory.Packages.props")
            elif d.get("property"):
                row.update(status="SKIP", reason="version from MSBuild property $(%s)" % d["property"])
            elif match_any(d["name"], exclude_deps):
                row.update(status="SKIP", reason="excluded by --exclude-deps")
            elif d["name"] in latest and d["version"] and latest[d["name"]] != d["version"] \
                    and not is_newer(d["version"], latest[d["name"]]):
                row.update(status="SKIP", reason="reported version %s is not newer - ignored" % latest[d["name"]])
            elif d["name"] in latest and d["version"] and latest[d["name"]] != d["version"]:
                row.update(status="PLANNED", target=latest[d["name"]], new_spec=latest[d["name"]])
                cv, tv = parse_version("node", d["version"]), parse_version("node", latest[d["name"]])
                row["update_type"] = bump_kind(cv, tv) if cv and tv else "unknown"
            elif d["version"] and not re.match(r"^\d", d["version"]) or d["version"] and re.search(r"[\[\]()*,]", d["version"]):
                row.update(status="SKIP", reason="floating/range version '%s'" % d["version"])
            else:
                row.update(status="SKIP", reason="up to date or not allowed by --level")
            rows.append(row)
    return rows


def rewrite_dotnet(root, app, rows, mode, subset):
    by_file = {}
    for r in rows:
        if r.get("status") == "PLANNED" and (subset is None or r["name"] in subset):
            by_file.setdefault(r["manifest"], []).append(r)
    for mf, items in by_file.items():
        path = os.path.join(root, mf)
        text = read(path)
        for r in items:
            pat = re.compile(r'(<%s\b[^>]*?\b(?:Include|Update)\s*=\s*"%s"[^>]*?\bVersion\s*=\s*")([^"]*)(")'
                             % (re.escape(r["section"].split()[0]), re.escape(r["name"])), re.S)
            if pat.search(text):
                text = pat.sub(lambda m: m.group(1) + r["target"] + m.group(3), text, count=1)
                continue
            pat2 = re.compile(r'(<%s\b[^>]*?\b(?:Include|Update)\s*=\s*"%s"[^>]*>.*?<Version>\s*)([^<]*?)(\s*</Version>)'
                              % (re.escape(r["section"].split()[0]), re.escape(r["name"])), re.S)
            if pat2.search(text):
                text = pat2.sub(lambda m: m.group(1) + r["target"] + m.group(3), text, count=1)
                continue
            raise RuntimeError("%s not found in %s" % (r["name"], mf))
        write(path, text)


# =============================================================================================
# Results / reports
# =============================================================================================
def current_versions(root, app):
    """name@manifest -> resolved version, used to verify updates and spot collateral changes."""
    tg = app["tech_group"]
    out = {}
    if tg == "node":
        for r in node_deps(root, app):
            out["%s|%s|%s" % (r["name"], r["manifest"], r["section"])] = r.get("current")
    elif tg == "python":
        for r in python_deps(root, app):
            out["%s|%s|%s" % (r["name"], r["manifest"], r["section"])] = r.get("current")
    elif tg == "maven":
        props = {}
        for mf in app["manifests"]:
            props.update(pom_props(os.path.join(root, mf)))
        for mf in app["manifests"]:
            for d in pom_deps(os.path.join(root, mf), props):
                out["%s|%s|%s" % (d["name"], mf, d["kind"])] = d["version"]
    elif tg == "dotnet":
        for mf in app["manifests"]:
            for d in net_refs(os.path.join(root, mf)):
                out["%s|%s|%s" % (d["name"], mf, d["kind"])] = d["version"]
    return out


def finalize_results(plan, before, after, applied, failed, dry_run):
    """Set each row's final status using the actual post-update versions."""
    collateral = []
    for r in plan["deps"]:
        key = "%s|%s|%s" % (r["name"], r["manifest"], r["section"].split(" via ")[0])
        r["resolved_after"] = after.get(key)
        if r["status"] == "PLANNED":
            if r["name"] in failed:
                r["status"] = "FAILED"
                r["reason"] = failed[r["name"]]
                r["updated"] = None
            elif r["name"] in applied:
                r["status"] = "PLANNED" if dry_run else "UPGRADE"
                r["updated"] = after.get(key) or r.get("target")
                if after.get(key) and r.get("target") and after.get(key) != r.get("target") \
                        and not r.get("target").startswith(after.get(key)) and r.get("op") != "~=":
                    r["note"] = "package manager resolved %s (target %s)" % (after.get(key), r["target"])
            else:
                r["status"] = "PLANNED"
                r["updated"] = r.get("target")
        else:
            b, a = before.get(key), after.get(key)
            if b and a and b != a and r["status"] != "FAILED":
                collateral.append("%s changed %s -> %s although it was not selected" % (r["name"], b, a))
    plan["collateral"] = collateral


def summarize_app(plan):
    deps = plan["deps"]
    c = {s: sum(1 for d in deps if d["status"] == s) for s in ("UPGRADE", "PLANNED", "SKIP", "FAILED")}
    c["total"] = len(deps)
    c["up_to_date"] = sum(1 for d in deps if d["status"] == "SKIP" and d.get("reason") == "up to date")
    plan["counts"] = c
    if plan.get("status") in ("SKIPPED", "ERROR"):
        return plan
    if plan.get("dry_run"):
        plan["status"] = "DRY_RUN" if not c["FAILED"] else "DRY_RUN_WITH_FAILURES"
    elif c["FAILED"] and c["UPGRADE"]:
        plan["status"] = "PARTIAL"
    elif c["FAILED"]:
        plan["status"] = "FAILED"
    elif c["UPGRADE"]:
        plan["status"] = "SUCCESS"
    else:
        plan["status"] = "NO_CHANGES"
    return plan


def fmt_table(rows, cols):
    widths = [len(h) for h, _ in cols]
    data = []
    for r in rows:
        line = []
        for i, (_, f) in enumerate(cols):
            v = f(r)
            v = "" if v is None else str(v)
            if len(v) > 60:
                v = v[:57] + "..."
            widths[i] = max(widths[i], len(v))
            line.append(v)
        data.append(line)
    out = ["  ".join(h.ljust(widths[i]) for i, (h, _) in enumerate(cols))]
    out.append("  ".join("-" * w for w in widths))
    out += ["  ".join(v.ljust(widths[i]) for i, v in enumerate(line)) for line in data]
    return "\n".join(out)


DEP_COLS = [("Dependency", lambda d: d["name"]), ("Section", lambda d: d["section"]),
            ("Current", lambda d: d.get("current")), ("Target", lambda d: d.get("target")),
            ("Updated", lambda d: d.get("updated")), ("Type", lambda d: d.get("update_type")),
            ("Status", lambda d: d["status"]), ("Detail", lambda d: d.get("reason") or d.get("note") or d.get("lockstep"))]


def app_text(p):
    c = p.get("counts", {})
    lines = [
        "=" * 100,
        "Application : %s" % p["path"],
        "Technology  : %s" % p["technology"],
        "Package mgr : %s (%s)" % (p["package_manager"], p.get("pm_reason", "")),
        "Manifests   : %s" % ", ".join(p["manifests"]),
        "Lock files  : %s" % (", ".join(p.get("locks") or []) or "none"),
        "Level       : %s   Mode: %s" % (p.get("level"), "dry-run" if p.get("dry_run") else "apply"),
        "Status      : %s" % p.get("status"),
        "Started     : %s   Finished: %s" % (p.get("started"), p.get("finished")),
        "Counts      : total=%s upgraded=%s planned=%s skipped=%s (up-to-date=%s) failed=%s" % (
            c.get("total"), c.get("UPGRADE"), c.get("PLANNED"), c.get("SKIP"), c.get("up_to_date"), c.get("FAILED")),
    ]
    for n in p.get("notes", []):
        lines.append("Note        : %s" % n)
    if p.get("error"):
        lines.append("Error       : %s" % p["error"])
    for col in p.get("collateral", []):
        lines.append("Warning     : %s" % col)
    if p.get("changed_files"):
        lines.append("Changed     : %s" % ", ".join(p["changed_files"]))
    lines.append("")
    if p.get("deps"):
        lines.append(fmt_table(p["deps"], DEP_COLS))
    lines.append("")
    return "\n".join(lines)


def write_reports(run_dir, meta):
    apps = []
    for name in sorted(os.listdir(os.path.join(run_dir, "apps"))):
        p = jload(os.path.join(run_dir, "apps", name, "result.json"))
        if p:
            apps.append(p)
    tot = {k: sum(a.get("counts", {}).get(k, 0) or 0 for a in apps) for k in ("total", "UPGRADE", "PLANNED", "SKIP", "FAILED")}
    statuses = {}
    for a in apps:
        statuses[a.get("status")] = statuses.get(a.get("status"), 0) + 1
    failed_apps = [a for a in apps if a.get("status") in ("FAILED", "ERROR", "PARTIAL", "DRY_RUN_WITH_FAILURES")]
    meta.update(finished=now_iso(), applications=len(apps), totals=tot, app_statuses=statuses,
                overall="FAILED" if failed_apps else "SUCCESS")
    summary = {"run": meta, "applications": [{k: a.get(k) for k in (
        "id", "path", "technology", "package_manager", "manifests", "locks", "status", "counts", "error",
        "changed_files", "collateral", "notes", "started", "finished")} for a in apps],
        "dependencies": [dict(d, application=a["path"], technology=a["technology"]) for a in apps for d in a.get("deps", [])],
        "unsupported": meta.get("unsupported", [])}
    jdump(summary, os.path.join(run_dir, "summary.json"))

    # CSV of every dependency
    import csv
    with open(os.path.join(run_dir, "dependencies.csv"), "w", newline="", encoding="utf-8") as fh:
        w = csv.writer(fh)
        w.writerow(["application", "technology", "package_manager", "manifest", "section", "dependency",
                    "current", "target", "updated", "latest", "update_type", "status", "detail"])
        for a in apps:
            for d in a.get("deps", []):
                w.writerow([a["path"], a["technology"], a["package_manager"], d["manifest"], d["section"], d["name"],
                            d.get("current") or "", d.get("target") or "", d.get("updated") or "", d.get("latest") or "",
                            d.get("update_type") or "", d["status"],
                            d.get("reason") or d.get("note") or d.get("lockstep") or ""])

    head = [
        "DEPENDENCY UPDATE SUMMARY",
        "Repository : %s" % meta["repo"],
        "Run id     : %s" % meta["run_id"],
        "Mode       : %s   Level: %s" % ("dry-run" if meta["dry_run"] else "apply", meta["level"]),
        "Started    : %s   Finished: %s" % (meta["started"], meta["finished"]),
        "Apps       : %d  (%s)" % (len(apps), ", ".join("%s=%d" % kv for kv in sorted(statuses.items()))),
        "Deps       : total=%d upgraded=%d planned=%d skipped=%d failed=%d" % (
            tot["total"], tot["UPGRADE"], tot["PLANNED"], tot["SKIP"], tot["FAILED"]),
        "Overall    : %s" % meta["overall"],
        "",
    ]
    app_cols = [("Application", lambda a: a["path"]), ("Technology", lambda a: a["technology"]),
                ("Package manager", lambda a: a["package_manager"]), ("Status", lambda a: a.get("status")),
                ("Upgraded", lambda a: a.get("counts", {}).get("UPGRADE")),
                ("Planned", lambda a: a.get("counts", {}).get("PLANNED")),
                ("Failed", lambda a: a.get("counts", {}).get("FAILED")),
                ("Skipped", lambda a: a.get("counts", {}).get("SKIP"))]
    body = [fmt_table(apps, app_cols), ""]
    if meta.get("unsupported"):
        body.append("Detected but not supported (left untouched):")
        for u in meta["unsupported"]:
            body.append("  - %s (%s: %s)" % (u["path"], u["technology"], u["file"]))
        body.append("")
    write(os.path.join(run_dir, "summary.txt"), "\n".join(head + body) + "\n" + "\n".join(app_text(a) for a in apps))
    repo_name = re.sub(r"[^A-Za-z0-9._-]+", "-", os.path.basename(meta["repo"].rstrip("/")) or "repo")
    write(os.path.join(run_dir, "%s-patch-updated-report-%s.txt" % (repo_name, datetime.now().strftime("%d-%m-%Y"))),
          "\n".join(head + body) + "\n" + "\n".join(app_text(a) for a in apps))
    for a in apps:
        write(os.path.join(run_dir, "apps", a["id"], "report.txt"), app_text(a))

    md = ["# Dependency update report", "",
          "| | |", "|---|---|",
          "| Repository | `%s` |" % meta["repo"], "| Mode | %s |" % ("dry-run" if meta["dry_run"] else "apply"),
          "| Level | %s |" % meta["level"], "| Overall | **%s** |" % meta["overall"],
          "| Dependencies | %d total, %d upgraded, %d planned, %d failed, %d skipped |" % (
              tot["total"], tot["UPGRADE"], tot["PLANNED"], tot["FAILED"], tot["SKIP"]), "",
          "| Application | Technology | Package manager | Status | Upgraded | Planned | Failed |",
          "|---|---|---|---|---|---|---|"]
    for a in apps:
        c = a.get("counts", {})
        md.append("| `%s` | %s | %s | %s | %s | %s | %s |" % (a["path"], a["technology"], a["package_manager"],
                                                          a.get("status"), c.get("UPGRADE", 0), c.get("PLANNED", 0),
                                                          c.get("FAILED", 0)))
    for a in apps:
        changes = [d for d in a.get("deps", []) if d["status"] in ("UPGRADE", "PLANNED", "FAILED")]
        if not changes:
            continue
        md += ["", "### `%s` (%s, %s)" % (a["path"], a["technology"], a["package_manager"]), "",
               "| Dependency | Current | New | Type | Status | Detail |", "|---|---|---|---|---|---|"]
        for d in changes:
            md.append("| `%s` | %s | %s | %s | %s | %s |" % (d["name"], d.get("current") or "", d.get("updated") or d.get("target") or "",
                                                       d.get("update_type") or "", d["status"],
                                                       (d.get("reason") or d.get("note") or "").replace("|", "/")))
    if meta.get("unsupported"):
        md += ["", "Not supported (untouched): " + ", ".join("`%s` (%s)" % (u["path"], u["technology"]) for u in meta["unsupported"])]
    write(os.path.join(run_dir, "summary.md"), "\n".join(md) + "\n")
    return meta


# =============================================================================================
# CLI
# =============================================================================================
def main(argv):
    if not argv:
        die("missing command")
    cmd, a = argv[0], argv[1:]
    if cmd == "discover":
        root, depth, only, inc, exc = a[0], int(a[1]), [x for x in a[2].split(",") if x], \
            [x for x in a[3].split(",") if x], [x for x in a[4].split(",") if x]
        print(json.dumps(discover(root, depth, only, inc, exc)))
    elif cmd == "app-field":  # app-field apps.json index field
        apps = jload(a[0])["apps"]
        v = apps[int(a[1])].get(a[2])
        print(" ".join(v) if isinstance(v, list) else ("" if v is None else v))
    elif cmd == "app-json":
        print(json.dumps(jload(a[0])["apps"][int(a[1])]))
    elif cmd == "plan":  # plan app.json root level excludes allow_fw_major npm_cmd jobs out
        app = jload(a[0])
        root, level, exc = a[1], a[2], [x for x in a[3].split(",") if x]
        allow_fw, npm_cmd, jobs, out = a[4] == "true", a[5], int(a[6]), a[7]
        if app["tech_group"] == "node":
            rows = plan_node(root, app, level, exc, allow_fw, npm_cmd, jobs)
        elif app["tech_group"] == "python":
            rows = plan_python(root, app, level, exc, jobs)
        else:
            die("plan not supported for %s" % app["tech_group"])
        jdump({"deps": rows}, out)
        print(sum(1 for r in rows if r["status"] == "PLANNED"))
    elif cmd == "plan-diff":  # plan-diff app.json before_root after_root kind out
        app = jload(a[0])
        rows = plan_from_diff(None, app, a[1], a[2], a[3])
        jdump({"deps": rows}, a[4])
        print(sum(1 for r in rows if r["status"] == "PLANNED"))
    elif cmd == "plan-dotnet":  # plan-dotnet app.json root excludes out json...
        app = jload(a[0])
        rows = plan_dotnet(a[1], app, a[4:], [x for x in a[2].split(",") if x])
        jdump({"deps": rows}, a[3])
        print(sum(1 for r in rows if r["status"] == "PLANNED"))
    elif cmd == "planned-names":
        print("\n".join(r["name"] for r in jload(a[0])["deps"] if r["status"] == "PLANNED"))
    elif cmd == "planned-units":  # one line per unit; lockstep groups (react+react-dom...) stay together
        seen, out = set(), []
        for r in jload(a[0])["deps"]:
            if r["status"] != "PLANNED":
                continue
            u = r.get("unit") or r["name"]
            if u not in seen:
                seen.add(u)
                out.append(u)
        print("\n".join(out))
    elif cmd == "planned-pairs":  # name==target lines (for uv -P / yarn upgrade)
        sep = a[1] if len(a) > 1 else "=="
        subset = set(a[2].split(",")) if len(a) > 2 and a[2] else None
        for r in jload(a[0])["deps"]:
            if r["status"] == "PLANNED" and (subset is None or r["name"] in subset):
                print("%s%s%s\t%s" % (r["name"], sep, r["target"], r.get("prefix", "")))
    elif cmd == "rewrite":  # rewrite app.json root plan.json exact|final [names,...]
        app, root, plan, mode = jload(a[0]), a[1], jload(a[2]), a[3]
        subset = set(a[4].split(",")) if len(a) > 4 and a[4] else None
        fn = {"node": rewrite_node, "python": rewrite_python, "dotnet": rewrite_dotnet}[app["tech_group"]]
        try:
            fn(root, app, plan["deps"], mode, subset)
        except (RuntimeError, ValueError) as exc:
            die("rewrite failed: %s" % exc, 1)
    elif cmd == "versions":  # versions app.json root out
        jdump(current_versions(a[1], jload(a[0])), a[2])
    elif cmd == "finalize":  # finalize result.json before.json after.json applied_file failed_file dry
        res = jload(a[0])
        applied = set(x for x in read(a[3]).splitlines() if x) if os.path.exists(a[3]) else set()
        failed = {}
        if os.path.exists(a[4]):
            for line in read(a[4]).splitlines():
                if "\t" in line:
                    n, msg = line.split("\t", 1)
                    failed[n] = msg
        finalize_results(res, jload(a[1], {}), jload(a[2], {}), applied, failed, a[5] == "true")
        jdump(summarize_app(res), a[0])
    elif cmd == "summarize":
        res = jload(a[0])
        jdump(summarize_app(res), a[0])
    elif cmd == "report":  # report run_dir meta.json
        meta = jload(a[1])
        meta = write_reports(a[0], meta)
        print(meta["overall"])
    elif cmd == "yarn-rekey":  # yarn-rekey app.json root plan.json [names]
        # After phase 1 the lock holds "<name>@<exact>"; rename that pattern to the final range
        # ("<name>@^<exact>") so Yarn keeps the locked version instead of re-resolving the range.
        app, root, plan = jload(a[0]), a[1], jload(a[2])
        subset = set(a[3].split(",")) if len(a) > 3 and a[3] else None
        path = os.path.join(root, app["path"], "yarn.lock")
        text = read(path)
        berry = "__metadata:" in text[:3000]
        for r in plan["deps"]:
            if r.get("status") != "PLANNED" or (subset is not None and r["name"] not in subset) or not r.get("prefix"):
                continue
            old = "%s@%s%s" % (r["name"], "npm:" if berry else "", r["target"])
            new = "%s@%s%s" % (r["name"], "npm:" if berry else "", r["new_spec"])
            def fix(m):
                parts = [p.strip() for p in m.group(1).split(",")]
                out = []
                for p in parts:
                    bare = p.strip('"')
                    out.append(('"%s"' % new if p.startswith('"') else new) if bare == old else p)
                if berry:
                    return '"%s":' % ", ".join(x.strip('"') for x in out)
                return ", ".join(out) + ":"
            text = re.sub(r"^(\S[^\n]*?):\s*$", lambda m: fix(m) if old in m.group(1) else m.group(0), text, flags=re.M)
        write(path, text)
    elif cmd == "pip-reqs":  # pip-reqs app.json root -> requirement strings of pyproject (PEP 621)
        app = jload(a[0])
        for r in python_deps(a[1], app):
            if r["manifest"].endswith("pyproject.toml") and r.get("style") == "pep508":
                print(r["spec"])
    elif cmd == "pom-props-check":
        print(json.dumps(pom_deps(a[0])))
    else:
        die("unknown command %s" % cmd)


if __name__ == "__main__":
    main(sys.argv[1:])
DEPHELPER_EOF
helper() { "$PYTHON" "$HELPER" "$@"; }

# Run a command with logging and optional timeout. run_cmd LOGFILE DIR cmd...
run_cmd() {
  local logf="$1" dir="$2"; shift 2
  local rc
  printf '\n$ (cd %s && %s)\n' "${dir#$WORK/}" "$*" >> "$logf"
  debug "\$ $*"
  if [[ "$VERBOSE" == true ]]; then
    (cd "$dir" && if [[ -n "$TIMEOUT_BIN" ]]; then "$TIMEOUT_BIN" "$CMD_TIMEOUT" "$@"; else "$@"; fi) 2>&1 | tee -a "$logf" >&2
    rc=${PIPESTATUS[0]}
  else
    (cd "$dir" && if [[ -n "$TIMEOUT_BIN" ]]; then "$TIMEOUT_BIN" "$CMD_TIMEOUT" "$@"; else "$@"; fi) >> "$logf" 2>&1
    rc=$?
  fi
  printf '[exit %s]\n' "$rc" >> "$logf"
  return "$rc"
}
last_error() { # last meaningful lines of a command log
  grep -v '^[[:space:]]*$' "$1" | grep -v '^\[exit' | grep -iE 'err|fail|conflict|could not|cannot|unable|incompatible|not found|denied|ERESOLVE|because' \
    | tail -n 3 | tr '\n' ' ' | cut -c1-400
}

# ---------------------------------------------------------------- sandbox
# A copy of the repository without dependency/build output. Package managers only ever run here.
make_sandbox() {
  mkdir -p "$SANDBOX"
  local excl=()
  local d
  for d in node_modules .git .venv venv .tox .nox __pycache__ target bin obj .gradle .next .nuxt .angular \
           .cache coverage .pytest_cache .mypy_cache dependency-update-reports .pnpm-store; do
    excl+=(--exclude="$d")
  done
  (cd "$REPO" && tar -cf - "${excl[@]}" .) | (cd "$SANDBOX" && tar -xf -) \
    || fatal "could not create the sandbox copy of the repository"
}

# copy listed repo-relative files: copy_files FROM_ROOT TO_ROOT file...
copy_files() {
  local from="$1" to="$2" f; shift 2
  for f in "$@"; do
    if [[ -f "$from/$f" ]]; then mkdir -p "$(dirname "$to/$f")"; cp -p "$from/$f" "$to/$f"; fi
  done
}

# ---------------------------------------------------------------- tool checks
pm_tool() {
  case "$1" in
    npm) echo npm ;; pnpm) echo pnpm ;; yarn|yarn-berry) echo yarn ;; bun) echo bun ;;
    pip) echo "$PYTHON" ;; poetry) echo poetry ;; uv) echo uv ;;
    maven) echo mvn ;; maven-wrapper) echo "" ;; dotnet) echo dotnet ;; *) echo "" ;;
  esac
}

# ---------------------------------------------------------------- lock refresh per package manager
# refresh_lock PM APPDIR LOGFILE  -> 0 when the package manager accepted the manifest
refresh_lock() {
  local pm="$1" dir="$2" logf="$3"
  case "$pm" in
    npm)  run_cmd "$logf" "$dir" npm install --package-lock-only --ignore-scripts --no-audit --no-fund ;;
    pnpm) run_cmd "$logf" "$dir" pnpm install --lockfile-only --ignore-scripts --no-frozen-lockfile ;;
    yarn) run_cmd "$logf" "$dir" yarn install --ignore-scripts --non-interactive --no-progress --ignore-engines ;;
    yarn-berry) YARN_ENABLE_IMMUTABLE_INSTALLS=false run_cmd "$logf" "$dir" yarn install --mode=update-lockfile ;;
    poetry)
      if grep -qE 'version 1\.' <<< "$(poetry --version 2>/dev/null)"; then
        run_cmd "$logf" "$dir" poetry lock --no-update
      else
        run_cmd "$logf" "$dir" poetry lock
      fi ;;
    uv) run_cmd "$logf" "$dir" uv lock ;;
    pip) return 0 ;;
    *) return 1 ;;
  esac
}

# pip_verify APP_JSON APPDIR LOGFILE -> resolves requirement files / PEP 621 deps without installing.
# Runs in a throwaway virtualenv so "externally managed" system Pythons (PEP 668: Homebrew,
# Debian/Ubuntu) are never touched and never block the check.
PIP_CHECK=""   # path to the checker's python, "none" when unavailable
pip_checker() {
  if [[ -z "$PIP_CHECK" ]]; then
    local venv="$WORK/pip-check-venv"
    if "$PYTHON" -m venv "$venv" >> "$RUN_LOG" 2>&1 && [[ -x "$venv/bin/python" ]] \
        && grep -q -- '--dry-run' <<< "$("$venv/bin/python" -m pip install --help 2>/dev/null)"; then
      PIP_CHECK="$venv/bin/python"
    else
      PIP_CHECK=none
      warn "pip resolution check unavailable (needs python3 -m venv and pip 22.2+); Python updates are not verified"
    fi
  fi
  [[ "$PIP_CHECK" != none ]]
}
pip_verify() {
  local appjson="$1" dir="$2" logf="$3" f rc=0
  [[ "$VERIFY" == true ]] || return 0
  pip_checker || { echo "pip resolution check unavailable: skipped" >> "$logf"; return 0; }
  for f in $(helper_manifests "$appjson"); do
    case "$f" in
      *.txt|*.in)
        grep -q -- '--hash' "$SANDBOX/$f" && continue
        run_cmd "$logf" "$SANDBOX/$(dirname "$f")" "$PIP_CHECK" -m pip install --dry-run --ignore-installed --quiet \
          --disable-pip-version-check -r "$(basename "$f")" || rc=1 ;;
      *pyproject.toml)
        local specs=()
        while IFS= read -r line; do [[ -n "$line" ]] && specs+=("$line"); done < <(helper pip-reqs "$WORK/app.json" "$SANDBOX")
        if [[ ${#specs[@]} -gt 0 ]]; then
          run_cmd "$logf" "$dir" "$PIP_CHECK" -m pip install --dry-run --ignore-installed --quiet \
            --disable-pip-version-check "${specs[@]}" || rc=1
        fi ;;
    esac
  done
  return $rc
}
helper_manifests() { "$PYTHON" -c 'import json,sys; print("\n".join(json.load(open(sys.argv[1]))["manifests"]))' "$1"; }

# apply_set MODE(all|NAME) -> applies planned deps (all, or a single one) in the sandbox, two-phase
#   phase 1 pins the exact target and lets the package manager lock it,
#   phase 2 restores the original range operator (^, ~, >=) around the new version; the lock keeps it.
apply_set() {
  local which="$1" subset=""
  [[ "$which" == all ]] || subset="$which"
  case "$TECH" in
    node|python)
      if [[ "$PM" == pip ]]; then
        helper rewrite "$WORK/app.json" "$SANDBOX" "$PLAN" final "$subset" >> "$CMDLOG" 2>&1 || return 1
        pip_verify "$WORK/app.json" "$SANDBOX/$APATH" "$CMDLOG" || return 1
        return 0
      fi
      helper rewrite "$WORK/app.json" "$SANDBOX" "$PLAN" exact "$subset" >> "$CMDLOG" 2>&1 || return 1
      refresh_lock "$PM" "$SANDBOX/$APATH" "$CMDLOG" || return 1
      helper rewrite "$WORK/app.json" "$SANDBOX" "$PLAN" final "$subset" >> "$CMDLOG" 2>&1 || return 1
      if [[ "$PM" == yarn || "$PM" == yarn-berry ]]; then
        helper yarn-rekey "$WORK/app.json" "$SANDBOX" "$PLAN" "$subset" >> "$CMDLOG" 2>&1 || return 1
      fi
      refresh_lock "$PM" "$SANDBOX/$APATH" "$CMDLOG" || return 1
      ;;
    dotnet)
      helper rewrite "$WORK/app.json" "$SANDBOX" "$PLAN" final "$subset" >> "$CMDLOG" 2>&1 || return 1
      dotnet_restore || return 1
      ;;
  esac
  return 0
}

dotnet_restore() {
  local p rc=0 extra=()
  for p in $PROJECTS; do
    extra=()
    [[ -f "$SANDBOX/$(dirname "$p")/packages.lock.json" ]] && extra=(--force-evaluate)
    run_cmd "$CMDLOG" "$SANDBOX/$(dirname "$p")" dotnet restore "$(basename "$p")" ${extra[@]+"${extra[@]}"} || rc=1
  done
  return $rc
}

# ---------------------------------------------------------------- tests (optional)
run_tests() {
  local dir="$SANDBOX/$APATH"
  case "$TECH" in
    node)
      if ! "$PYTHON" -c 'import json,sys; s=json.load(open(sys.argv[1])).get("scripts",{}); sys.exit(0 if "test" in s and "no test specified" not in s["test"] else 1)' "$dir/package.json"; then
        echo "no test script" >> "$CMDLOG"; return 0
      fi
      case "$PM" in
        npm) run_cmd "$CMDLOG" "$dir" npm install --ignore-scripts --no-audit --no-fund && run_cmd "$CMDLOG" "$dir" npm test ;;
        pnpm) run_cmd "$CMDLOG" "$dir" pnpm install --ignore-scripts --no-frozen-lockfile && run_cmd "$CMDLOG" "$dir" pnpm test ;;
        yarn|yarn-berry) run_cmd "$CMDLOG" "$dir" yarn install --ignore-scripts && run_cmd "$CMDLOG" "$dir" yarn test ;;
        *) return 0 ;;
      esac ;;
    python)
      case "$PM" in
        poetry) run_cmd "$CMDLOG" "$dir" poetry install --no-interaction && run_cmd "$CMDLOG" "$dir" poetry run pytest -q ;;
        uv) run_cmd "$CMDLOG" "$dir" uv sync && run_cmd "$CMDLOG" "$dir" uv run pytest -q ;;
        *) local venv="$WORK/venv-$APP_ID"
           run_cmd "$CMDLOG" "$dir" "$PYTHON" -m venv "$venv" || return 1
           local f
           for f in $(helper_manifests "$WORK/app.json"); do
             case "$f" in *.txt) run_cmd "$CMDLOG" "$SANDBOX/$(dirname "$f")" "$venv/bin/pip" install -q -r "$(basename "$f")" || return 1 ;; esac
           done
           run_cmd "$CMDLOG" "$dir" "$venv/bin/pip" install -q pytest && run_cmd "$CMDLOG" "$dir" "$venv/bin/python" -m pytest -q ;;
      esac ;;
    maven) run_cmd "$CMDLOG" "$dir" $MVN -B test ;;
    dotnet) local p; for p in $PROJECTS; do run_cmd "$CMDLOG" "$SANDBOX/$(dirname "$p")" dotnet test "$(basename "$p")" || return 1; done ;;
  esac
}

# ---------------------------------------------------------------- one application
write_skip() { # status message
  "$PYTHON" - "$WORK/app.json" "$RESULT" "$1" "$2" "$LEVEL" "$APPLY" <<'PY'
import json, sys
app = json.load(open(sys.argv[1]))
app.update(status=sys.argv[3], error=sys.argv[4], deps=[], level=sys.argv[5], dry_run=sys.argv[6] != "true",
           counts={"total": 0, "UPGRADE": 0, "PLANNED": 0, "SKIP": 0, "FAILED": 0, "up_to_date": 0})
json.dump(app, open(sys.argv[2], "w"), indent=2)
PY
}

process_app() {
  local idx="$1"
  helper app-json "$WORK/apps.json" "$idx" > "$WORK/app.json"
  APP_ID="$(helper app-field "$WORK/apps.json" "$idx" id)"
  TECH="$(helper app-field "$WORK/apps.json" "$idx" tech_group)"
  PM="$(helper app-field "$WORK/apps.json" "$idx" package_manager)"
  APATH="$(helper app-field "$WORK/apps.json" "$idx" path)"
  local techname; techname="$(helper app-field "$WORK/apps.json" "$idx" technology)"
  PROJECTS="$(helper app-field "$WORK/apps.json" "$idx" projects)"
  local OUT="$REPORT_DIR/apps/$APP_ID"
  mkdir -p "$OUT"
  RESULT="$OUT/result.json"
  CMDLOG="$OUT/commands.log"
  PLAN="$WORK/plan-$APP_ID.json"
  : > "$CMDLOG"
  local started; started="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  local files; files="$(helper app-field "$WORK/apps.json" "$idx" manifests) $(helper app-field "$WORK/apps.json" "$idx" locks)"
  # shellcheck disable=SC2206
  local FILES=($files)

  step "[$((idx + 1))/$APP_COUNT] $APATH  ($techname, $PM)"

  # package manager available?
  local tool; tool="$(pm_tool "$PM")"
  if [[ "$PM" == maven-wrapper ]]; then
    MVN="./mvnw"; [[ -x "$SANDBOX/$APATH/mvnw" ]] || MVN="sh ./mvnw"
  else
    MVN="mvn"
  fi
  if [[ "$PM" == bun ]]; then
    write_skip SKIPPED "bun is not supported yet"; warn "bun is not supported - skipped"; finish_app "$started"; return
  fi
  if [[ -n "$tool" ]] && ! command -v "$tool" >/dev/null 2>&1; then
    write_skip SKIPPED "$tool is not installed"
    warn "$tool not installed - skipped"
    finish_app "$started"; return
  fi
  if [[ "$TECH" == node ]] && ! command -v npm >/dev/null 2>&1; then
    write_skip SKIPPED "npm is required for registry lookups"; warn "npm missing - skipped"; finish_app "$started"; return
  fi

  helper versions "$WORK/app.json" "$SANDBOX" "$WORK/before-$APP_ID.json" 2>>"$CMDLOG"
  : > "$WORK/applied-$APP_ID"; : > "$WORK/failed-$APP_ID"

  # ----------------------------------------------------------- plan
  local planned=0
  case "$TECH" in
    node|python)
      planned="$(helper plan "$WORK/app.json" "$SANDBOX" "$LEVEL" "$EXCLUDE_DEPS" "$ALLOW_FW_MAJOR" npm "$JOBS" "$PLAN" 2>>"$CMDLOG")" \
        || { write_skip ERROR "planning failed: $(tail -n 2 "$CMDLOG" | tr '\n' ' ')"; error "planning failed"; finish_app "$started"; return; }
      ;;
    maven)
      local flags=(-DgenerateBackupPoms=false -DprocessDependencyManagement=true -DprocessParent=false
                   -DallowSnapshots=false "-Dmaven.version.ignore=(?i).*[-.](alpha|beta|rc|cr|m|milestone|snapshot|preview|ea|b)[-.]?[0-9]*.*")
      case "$LEVEL" in
        patch) flags+=(-DallowMajorUpdates=false -DallowMinorUpdates=false -DallowIncrementalUpdates=true) ;;
        minor) flags+=(-DallowMajorUpdates=false -DallowMinorUpdates=true -DallowIncrementalUpdates=true) ;;
        major) flags+=(-DallowMajorUpdates=true -DallowMinorUpdates=true -DallowIncrementalUpdates=true) ;;
      esac
      [[ -n "$EXCLUDE_DEPS" ]] && flags+=("-Dexcludes=$EXCLUDE_DEPS")
      mkdir -p "$WORK/before-tree"; copy_files "$SANDBOX" "$WORK/before-tree" "${FILES[@]}"
      if ! run_cmd "$CMDLOG" "$SANDBOX/$APATH" $MVN -B -ntp "${flags[@]}" \
            "$MAVEN_VERSIONS_PLUGIN:update-properties" "$MAVEN_VERSIONS_PLUGIN:use-latest-versions"; then
        copy_files "$REPO" "$SANDBOX" "${FILES[@]}"
        write_skip ERROR "versions-maven-plugin failed: $(last_error "$CMDLOG")"; error "maven update failed"; finish_app "$started"; return
      fi
      planned="$(helper plan-diff "$WORK/app.json" "$WORK/before-tree" "$SANDBOX" maven "$PLAN" 2>>"$CMDLOG")"
      rm -rf "$WORK/before-tree"
      ;;
    dotnet)
      local p i=0 outs=()
      local lvlflag=()
      case "$LEVEL" in patch) lvlflag=(--highest-patch) ;; minor) lvlflag=(--highest-minor) ;; esac
      for p in $PROJECTS; do
        i=$((i + 1))
        run_cmd "$CMDLOG" "$SANDBOX/$(dirname "$p")" dotnet restore "$(basename "$p")" || true
        printf '\n$ dotnet list %s package --outdated %s --format json\n' "$p" "${lvlflag[*]+"${lvlflag[*]}"}" >> "$CMDLOG"
        if (cd "$SANDBOX/$(dirname "$p")" && dotnet list "$(basename "$p")" package --outdated ${lvlflag[@]+"${lvlflag[@]}"} \
              --format json --output-version 1) > "$WORK/outdated-$APP_ID-$i.json" 2>>"$CMDLOG"; then
          outs+=("$WORK/outdated-$APP_ID-$i.json")
        else
          cat "$WORK/outdated-$APP_ID-$i.json" >> "$CMDLOG"
        fi
      done
      if [[ ${#outs[@]} -eq 0 ]]; then
        write_skip ERROR "dotnet list package --outdated failed (needs .NET SDK 7.0.200+ and a successful restore): $(last_error "$CMDLOG")"
        error "dotnet outdated query failed"; finish_app "$started"; return
      fi
      planned="$(helper plan-dotnet "$WORK/app.json" "$SANDBOX" "$EXCLUDE_DEPS" "$PLAN" "${outs[@]}" 2>>"$CMDLOG")"
      ;;
  esac
  cp "$PLAN" "$RESULT.tmp"
  "$PYTHON" - "$WORK/app.json" "$RESULT.tmp" "$LEVEL" "$APPLY" <<'PY'
import json, sys
app = json.load(open(sys.argv[1])); plan = json.load(open(sys.argv[2]))
app.update(deps=plan["deps"], level=sys.argv[3], dry_run=sys.argv[4] != "true")
json.dump(app, open(sys.argv[2], "w"), indent=2)
PY
  mv "$RESULT.tmp" "$RESULT"
  info "$planned update(s) planned"

  # ----------------------------------------------------------- resolve / apply in sandbox
  if [[ "$planned" -gt 0 && "$PLAN_ONLY" != true ]]; then
    if [[ "$TECH" == maven ]]; then
      # versions plugin already edited the sandbox poms; verify they resolve
      if [[ "$VERIFY" == true ]] && ! run_cmd "$CMDLOG" "$SANDBOX/$APATH" $MVN -B -ntp -q -DskipTests dependency:resolve; then
        local msg; msg="dependency resolution failed: $(last_error "$CMDLOG")"
        helper planned-names "$PLAN" | while IFS= read -r n; do printf '%s\t%s\n' "$n" "$msg"; done > "$WORK/failed-$APP_ID"
        copy_files "$REPO" "$SANDBOX" "${FILES[@]}"
        error "$msg"
      else
        helper planned-names "$PLAN" > "$WORK/applied-$APP_ID"
      fi
    elif apply_set all; then
      helper planned-names "$PLAN" > "$WORK/applied-$APP_ID"
      ok "all planned updates resolved together"
    else
      warn "the package manager rejected the combined update - retrying one dependency at a time"
      copy_files "$REPO" "$SANDBOX" "${FILES[@]}"
      local name unit
      while IFS= read -r unit; do
        [[ -n "$unit" ]] || continue
        name="$unit"
        mkdir -p "$WORK/snap"; copy_files "$SANDBOX" "$WORK/snap" "${FILES[@]}"
        local mark; mark="$(wc -l < "$CMDLOG")"
        if apply_set "$unit"; then
          tr ',' '\n' <<< "$unit" >> "$WORK/applied-$APP_ID"; ok "  $unit updated"
        else
          local msg n; msg="$(tail -n +"$((mark + 1))" "$CMDLOG" > "$WORK/seg.log"; last_error "$WORK/seg.log")"
          for n in $(tr ',' ' ' <<< "$unit"); do
            printf '%s\t%s\n' "$n" "${msg:-rejected by $PM (see commands.log)}" >> "$WORK/failed-$APP_ID"
          done
          copy_files "$WORK/snap" "$SANDBOX" "${FILES[@]}"
          error "  $name failed: ${msg:-see commands.log}"
        fi
        rm -rf "$WORK/snap"
      done < <(helper planned-units "$PLAN")
      # leave the lock consistent with the final manifest
      if [[ -s "$WORK/applied-$APP_ID" ]]; then refresh_lock "$PM" "$SANDBOX/$APATH" "$CMDLOG" || true; fi
    fi
    if [[ "$RUN_TESTS" == true && -s "$WORK/applied-$APP_ID" ]]; then
      info "running tests in the sandbox"
      if ! run_tests; then
        local msg
        msg="tests failed after update: $(last_error "$CMDLOG")"
        while IFS= read -r n; do printf '%s\t%s\n' "$n" "$msg"; done < "$WORK/applied-$APP_ID" >> "$WORK/failed-$APP_ID"
        : > "$WORK/applied-$APP_ID"
        copy_files "$REPO" "$SANDBOX" "${FILES[@]}"
        error "$msg"
      else
        ok "tests passed"
      fi
    fi
  fi

  helper versions "$WORK/app.json" "$SANDBOX" "$WORK/after-$APP_ID.json" 2>>"$CMDLOG"
  local dry=true; [[ "$APPLY" == true ]] && dry=false
  helper finalize "$RESULT" "$WORK/before-$APP_ID.json" "$WORK/after-$APP_ID.json" \
    "$WORK/applied-$APP_ID" "$WORK/failed-$APP_ID" "$dry" 2>>"$CMDLOG"

  # ----------------------------------------------------------- copy back (only pre-existing files)
  local changed=()
  if [[ -s "$WORK/applied-$APP_ID" ]]; then
    local f
    for f in "${FILES[@]}"; do
      if [[ -f "$SANDBOX/$f" && -f "$REPO/$f" ]] && ! cmp -s "$SANDBOX/$f" "$REPO/$f"; then changed+=("$f"); fi
    done
    if [[ "$APPLY" == true && ${#changed[@]} -gt 0 ]]; then
      copy_files "$SANDBOX" "$REPO" "${changed[@]}"
      ok "applied: ${changed[*]}"
    elif [[ ${#changed[@]} -gt 0 ]]; then
      mkdir -p "$OUT/diff"
      for f in "${changed[@]}"; do
        diff -u "$REPO/$f" "$SANDBOX/$f" --label "a/$f" --label "b/$f" >> "$OUT/changes.diff" 2>/dev/null
      done
      info "dry run: would change ${changed[*]} (see $(basename "$OUT")/changes.diff)"
      rmdir "$OUT/diff" 2>/dev/null
    fi
  fi
  "$PYTHON" - "$RESULT" "$started" "${changed[@]+"${changed[@]}"}" <<'PY'
import json, sys, datetime
r = json.load(open(sys.argv[1]))
r["started"] = sys.argv[2]
r["finished"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
r["changed_files"] = sys.argv[3:]
json.dump(r, open(sys.argv[1], "w"), indent=2)
PY
  local st; st="$("$PYTHON" -c 'import json,sys; r=json.load(open(sys.argv[1])); c=r["counts"]; print("%s %s %s %s" % (r["status"], c["UPGRADE"] or c["PLANNED"], c["FAILED"], c["SKIP"]))' "$RESULT")"
  set -- $st
  case "$1" in
    SUCCESS|DRY_RUN|NO_CHANGES) ok "$APATH: $1 (changes=$2 failed=$3 skipped=$4)" ;;
    *) error "$APATH: $1 (changes=$2 failed=$3 skipped=$4)" ;;
  esac
}

finish_app() {
  "$PYTHON" - "$RESULT" "$1" <<'PY'
import json, sys, datetime
r = json.load(open(sys.argv[1])); r["started"] = sys.argv[2]
r["finished"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"); r.setdefault("changed_files", [])
json.dump(r, open(sys.argv[1], "w"), indent=2)
PY
}

# =============================================================================================
# main
# =============================================================================================
step "dep-update $VERSION  repo=$REPO  level=$LEVEL  mode=$([[ "$APPLY" == true ]] && echo apply || echo dry-run)$([[ "$PLAN_ONLY" == true ]] && echo ' (plan-only)')"
info "reports: $REPORT_DIR"

helper discover "$REPO" "$MAX_DEPTH" "$ONLY" "$INCLUDE" "$EXCLUDE" > "$WORK/apps.json" || fatal "repository scan failed"
APP_COUNT="$("$PYTHON" -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["apps"]))' "$WORK/apps.json")"
"$PYTHON" - "$WORK/apps.json" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
for a in d["apps"]:
    extra = ("  [" + "; ".join(a["notes"]) + "]") if a.get("notes") else ""
    print("        found %-40s %-12s %-14s %s%s" % (a["path"], a["technology"], a["package_manager"], ", ".join(a["manifests"][:3]) + (" ..." if len(a["manifests"]) > 3 else ""), extra))
for u in d["unsupported"]:
    print("        note  %-40s %-12s not supported, left untouched (%s)" % (u["path"], u["technology"], u["file"]))
PY
cp "$WORK/apps.json" "$REPORT_DIR/applications.json"
if [[ "$APP_COUNT" -eq 0 ]]; then
  warn "no supported applications found under $REPO"
fi

# Refuse to overwrite uncommitted work.
if [[ "$APPLY" == true && "$HAS_GIT" == true && "$ALLOW_DIRTY" != true && "$APP_COUNT" -gt 0 ]]; then
  all_files="$("$PYTHON" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(f for a in d["apps"] for f in a["manifests"]+a["locks"]))' "$WORK/apps.json")"
  dirty=""
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    if [[ -n "$(git -C "$REPO" status --porcelain -- "$f" 2>/dev/null)" ]]; then dirty="$dirty $f"; fi
  done <<< "$all_files"
  [[ -z "$dirty" ]] || fatal "uncommitted changes in:$dirty  (commit/stash them or use --allow-dirty)"
fi
if [[ -n "$GIT_BRANCH" ]]; then
  git -C "$REPO" checkout -B "$GIT_BRANCH" >> "$RUN_LOG" 2>&1 || fatal "could not create branch $GIT_BRANCH"
  info "working on branch $GIT_BRANCH"
fi

make_sandbox
i=0
while [[ "$i" -lt "$APP_COUNT" ]]; do
  process_app "$i" || { error "unexpected error while processing application $i"; }
  i=$((i + 1))
done

# ---------------------------------------------------------------- summary
"$PYTHON" - "$WORK/apps.json" "$REPORT_DIR/meta.json" "$REPO" "$RUN_ID" "$LEVEL" "$APPLY" "$PLAN_ONLY" "$VERSION" "$RUN_STARTED" <<'PY'
import json, sys, datetime, platform
d = json.load(open(sys.argv[1]))
meta = {"repo": sys.argv[3], "run_id": sys.argv[4], "level": sys.argv[5], "dry_run": sys.argv[6] != "true",
        "plan_only": sys.argv[7] == "true", "tool_version": sys.argv[8], "host": platform.node(),
        "started": sys.argv[9], "unsupported": d["unsupported"]}
json.dump(meta, open(sys.argv[2], "w"), indent=2)
PY
OVERALL="$(helper report "$REPORT_DIR" "$REPORT_DIR/meta.json")"
rm -f "$REPORT_DIR/meta.json"

if [[ "$GIT_COMMIT" == true ]]; then
  changed_all="$("$PYTHON" -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(f for a in d["applications"] for f in (a.get("changed_files") or [])))' "$REPORT_DIR/summary.json")"
  if [[ -n "$changed_all" ]]; then
    while IFS= read -r f; do git -C "$REPO" add -- "$f"; done <<< "$changed_all"
    git -C "$REPO" commit -q -m "${COMMIT_MESSAGE:-chore(deps): $LEVEL dependency updates}" \
      -m "Generated by dep-update.sh $VERSION (run $RUN_ID). See dependency-update-reports/$RUN_ID/summary.md." >> "$RUN_LOG" 2>&1 \
      && ok "committed $(echo "$changed_all" | wc -l | tr -d ' ') file(s) on $(git -C "$REPO" rev-parse --abbrev-ref HEAD)" \
      || error "git commit failed (see run.log)"
  else
    info "nothing to commit"
  fi
fi

echo >&2
sed -n '1,9p' "$REPORT_DIR/summary.txt" >&2
"$PYTHON" - "$REPORT_DIR/summary.json" <<'PY' >&2
import json, sys
d = json.load(open(sys.argv[1]))
for a in d["applications"]:
    c = a.get("counts") or {}
    print("  %-14s %-40s %-12s %-12s changes=%-3s failed=%-3s skipped=%s" % (
        a["status"], a["path"], a["technology"], a["package_manager"], c.get("UPGRADE") or c.get("PLANNED") or 0,
        c.get("FAILED", 0), c.get("SKIP", 0)))
PY
echo >&2
info "full report: $REPORT_DIR/summary.txt  (also summary.md, summary.json, dependencies.csv, apps/*/report.txt)"
[[ "$APPLY" == true ]] || info "dry run - the repository was not modified. Re-run with --apply to write the changes."
[[ "$OVERALL" == SUCCESS ]] && exit 0 || exit 1
