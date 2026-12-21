#!/usr/bin/env bash
# =============================================================================================
#  patch-repo.sh - security/dependency patch run for ONE repository of config/repositories.csv
#
#   clone (default branch main/master only) -> tools/dep-update/dep-update.sh --apply
#   -> commit on security_version_fix_patch (rebuilt from main/master every run)
#   -> push (force-with-lease, skipped when nothing changed since the last run)
#   -> create or update ONE pull request -> results/<repo>.json + reports/<repo>/<repo>-patch-updated-report-DD-MM-YYYY.txt
#
#  Usage:
#    scripts/patch-repo.sh --repo Repo-2 [--level patch|minor|major] [--dry-run] [--out DIR]
#                          [--repos config/repositories.csv] [--branch security_version_fix_patch] [--keep-clone]
#  Environment:
#    GH_TOKEN        token with contents:write + pull-requests:write on the repository (GitHub App token in CI)
#    GIT_AUTHOR_NAME / GIT_AUTHOR_EMAIL   commit identity (default auto-patch-script-user)
#  Exit: 0 SUCCESS / NO_CHANGES / DRY_RUN, 1 PARTIAL / FAILED / ERROR (details in the result file)
# =============================================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
. "$HERE/lib/common.sh"

REPO_NAME="" LEVEL="" DRY_RUN=false OUT="$ROOT/output" REPOS_CSV="$ROOT/config/repositories.csv"
PATCH_BRANCH="${PATCH_BRANCH:-security_version_fix_patch}" KEEP_CLONE=false DEFAULT_LEVEL="${DEFAULT_LEVEL:-minor}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --repo) REPO_NAME="$2"; shift 2 ;;
    --level) LEVEL="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --out) OUT="$2"; shift 2 ;;
    --repos) REPOS_CSV="$2"; shift 2 ;;
    --branch) PATCH_BRANCH="$2"; shift 2 ;;
    --keep-clone) KEEP_CLONE=true; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done
[[ -n "$REPO_NAME" ]] || die "--repo is required"
[[ "$PATCH_BRANCH" != main && "$PATCH_BRANCH" != master ]] || die "the patch branch must not be main/master"
need git; need python3

ROW_JSON="$(python3 "$HERE/patch_config.py" row "$REPO_NAME" --repos "$REPOS_CSV")" || die "repository $REPO_NAME not in $REPOS_CSV"
field() { python3 -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print("" if v is None else (str(v).lower() if isinstance(v,bool) else v))' "$ROW_JSON" "$1"; }
OWNER="$(field repository_owner)"; URL="$(field repository_url)"; CFG_BRANCH="$(field default_branch)"
[[ "$(field enabled)" == true ]] || die "$REPO_NAME is disabled in $REPOS_CSV"
LEVEL="${LEVEL:-$(field level)}"; LEVEL="${LEVEL:-$DEFAULT_LEVEL}"
case "$LEVEL" in patch|minor|major) ;; *) die "invalid level $LEVEL" ;; esac
csvlist() { tr ';' ',' <<< "$1" | tr -d ' '; }
ONLY="$(csvlist "$(field only)")"; INCLUDE="$(csvlist "$(field include)")"; EXCLUDE="$(csvlist "$(field exclude)")"
EXCLUDE_DEPS="$(csvlist "$(field exclude_deps)")"; RUN_TESTS="$(field run_tests)"; REVIEWERS="$(csvlist "$(field reviewers)")"

REPORT_DIR="$OUT/reports/$REPO_NAME"; RESULT="$OUT/results/$REPO_NAME.json"
mkdir -p "$REPORT_DIR" "$OUT/results"
LOG="$REPORT_DIR/patch-run.log"; : > "$LOG"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/patch-$REPO_NAME.XXXXXX")"
CLONE="$WORK/$REPO_NAME"
[[ "$KEEP_CLONE" == true ]] || trap 'rm -rf "$WORK"' EXIT
export GIT_TERMINAL_PROMPT=0
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-auto-patch-script-user}"; GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-auto-patch-script-user@users.noreply.github.com}"
export GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME="${GIT_COMMITTER_NAME:-$GIT_AUTHOR_NAME}" GIT_COMMITTER_EMAIL="${GIT_COMMITTER_EMAIL:-$GIT_AUTHOR_EMAIL}"

STARTED="$(utc_now)"; STAGE="init"; STATUS="ERROR"; MESSAGE=""; BASE=""; COMMIT_SHA=""; PR_NUMBER=""; PR_URL=""
DEP_RC=""; PUSHED=false; PR_ACTION="none"
finish() {
  local rc
  python3 "$HERE/reports.py" result --out "$RESULT" --row "$ROW_JSON" --status "$STATUS" --stage "$STAGE" \
    --message "$MESSAGE" --base "$BASE" --patch-branch "$PATCH_BRANCH" --level "$LEVEL" --dry-run "$DRY_RUN" \
    --commit "$COMMIT_SHA" --pr-number "$PR_NUMBER" --pr-url "$PR_URL" --pr-action "$PR_ACTION" --pushed "$PUSHED" \
    --dep-rc "$DEP_RC" --dep-summary "$REPORT_DIR/dep-update/summary.json" --run-tests "$RUN_TESTS" \
    --started "$STARTED" --log "$LOG" >> "$LOG" 2>&1 || warn "could not write result file"
  python3 "$HERE/reports.py" repo --result "$RESULT" --out "$REPORT_DIR" >> "$LOG" 2>&1 || warn "could not write TXT report"
  case "$STATUS" in SUCCESS|NO_CHANGES|DRY_RUN) rc=0; ok "$REPO_NAME: $STATUS ${PR_URL:+($PR_URL)}" ;; *) rc=1; err "$REPO_NAME: $STATUS - $MESSAGE" ;; esac
  exit "$rc"
}
fail() { STATUS="ERROR"; MESSAGE="$*"; err "$REPO_NAME [$STAGE]: $*"; finish; }
log "== $REPO_NAME ($URL) level=$LEVEL dry_run=$DRY_RUN"

# ------------------------------------------------------------------ identity + default branch
STAGE="resolve"
if [[ "$URL" == https://github.com/* ]] && command -v gh >/dev/null 2>&1 && [[ -n "${GH_TOKEN:-}" ]]; then
  # Validate the repository identity before touching it: it must exist, match the configured
  # owner/name and (for a real run) be writable with the token in use.
  meta="$(gh api "repos/$OWNER/$REPO_NAME" --jq '[.full_name, .default_branch, (.permissions.push // false), .archived] | @tsv' 2>>"$LOG")" \
    || fail "repository $OWNER/$REPO_NAME not found or not accessible with this token"
  full="$(cut -f1 <<< "$meta")"; remote_default="$(cut -f2 <<< "$meta")"
  can_push="$(cut -f3 <<< "$meta")"; archived="$(cut -f4 <<< "$meta")"
  [[ "$(tr '[:upper:]' '[:lower:]' <<< "$full")" == "$(tr '[:upper:]' '[:lower:]' <<< "$OWNER/$REPO_NAME")" ]] \
    || fail "repository identity mismatch: configured $OWNER/$REPO_NAME, GitHub returned $full"
  [[ "$archived" != true ]] || fail "repository is archived"
  [[ "$DRY_RUN" == true || "$can_push" == true ]] || fail "the token cannot push to $OWNER/$REPO_NAME (needs contents:write)"
else
  remote_default="$(git ls-remote --symref "$URL" HEAD 2>>"$LOG" | sed -n 's#^ref: refs/heads/\([^[:space:]]*\)[[:space:]]*HEAD#\1#p')" \
    || fail "repository not reachable"
  [[ -n "$remote_default" ]] || fail "repository not reachable or empty: $URL"
fi
if [[ "$CFG_BRANCH" == auto ]]; then BASE="$remote_default"; else BASE="$CFG_BRANCH"; fi
[[ "$BASE" == main || "$BASE" == master ]] || fail "default branch is '$BASE': patches are generated from main/master only"
[[ "$CFG_BRANCH" == auto || "$remote_default" == "$CFG_BRANCH" ]] || warn "configured default_branch $CFG_BRANCH differs from the remote HEAD $remote_default"

# ------------------------------------------------------------------ clone
STAGE="clone"
git clone --quiet --single-branch --branch "$BASE" --no-tags "$URL" "$CLONE" >> "$LOG" 2>&1 \
  || fail "git clone of $BASE failed (see patch-run.log)"
REMOTE_PATCH_SHA="$(git -C "$CLONE" ls-remote origin "refs/heads/$PATCH_BRANCH" 2>>"$LOG" | cut -f1)"
if [[ -n "$REMOTE_PATCH_SHA" ]]; then
  git -C "$CLONE" fetch --quiet --no-tags origin "+refs/heads/$PATCH_BRANCH:refs/remotes/origin/$PATCH_BRANCH" >> "$LOG" 2>&1 \
    || fail "could not fetch existing $PATCH_BRANCH"
fi
BASE_SHA="$(git -C "$CLONE" rev-parse HEAD)"
log "base $BASE @ ${BASE_SHA:0:12}; existing $PATCH_BRANCH: ${REMOTE_PATCH_SHA:+${REMOTE_PATCH_SHA:0:12}}${REMOTE_PATCH_SHA:-none}"

# ------------------------------------------------------------------ dependency updates
STAGE="dependency-update"
args=(--no-color --level "$LEVEL" --report-dir "$REPORT_DIR/dep-update")
[[ -n "$ONLY" ]] && args+=(--only "$ONLY")
[[ -n "$INCLUDE" ]] && args+=(--include "$INCLUDE")
[[ -n "$EXCLUDE" ]] && args+=(--exclude "$EXCLUDE")
[[ -n "$EXCLUDE_DEPS" ]] && args+=(--exclude-deps "$EXCLUDE_DEPS")
[[ "$RUN_TESTS" == true ]] && args+=(--test)
if [[ "$DRY_RUN" != true ]]; then
  args+=(--apply --branch "$PATCH_BRANCH" --commit --commit-message "chore(deps): automated $LEVEL security/dependency patch")
fi
bash "$ROOT/tools/dep-update/dep-update.sh" "${args[@]}" "$CLONE" >> "$LOG" 2>&1
DEP_RC=$?
[[ "$DEP_RC" -ne 2 ]] || fail "dependency update could not run (prerequisite/usage error, see patch-run.log)"
[[ -f "$REPORT_DIR/dep-update/summary.json" ]] || fail "dependency update produced no summary"

if [[ "$DRY_RUN" == true ]]; then
  STATUS="DRY_RUN"; MESSAGE="dry run - repository not modified"; STAGE="done"; finish
fi

AHEAD="$(git -C "$CLONE" rev-list --count "$BASE_SHA..HEAD" 2>/dev/null || echo 0)"
if [[ "$AHEAD" -eq 0 ]]; then
  STATUS="NO_CHANGES"; MESSAGE="all dependencies already up to date for level $LEVEL"
  [[ "$DEP_RC" -eq 1 ]] && { STATUS="FAILED"; MESSAGE="no update could be applied (see failed dependencies)"; }
  if [[ -n "$REMOTE_PATCH_SHA" ]] && command -v gh >/dev/null 2>&1; then
    PR_URL="$(gh pr list --repo "$OWNER/$REPO_NAME" --head "$PATCH_BRANCH" --base "$BASE" --state open --json url --jq '.[0].url' 2>>"$LOG")"
    [[ -n "$PR_URL" ]] && MESSAGE="$MESSAGE; an earlier patch pull request is still open"
  fi
  STAGE="done"; finish
fi
COMMIT_SHA="$(git -C "$CLONE" rev-parse HEAD)"

# ------------------------------------------------------------------ push (idempotent)
STAGE="push"
if [[ -n "$REMOTE_PATCH_SHA" ]] && git -C "$CLONE" diff --quiet "refs/remotes/origin/$PATCH_BRANCH" HEAD -- 2>/dev/null \
   && [[ "$(git -C "$CLONE" merge-base "refs/remotes/origin/$PATCH_BRANCH" "$BASE_SHA" 2>/dev/null)" == "$BASE_SHA" ]]; then
  log "$PATCH_BRANCH already contains exactly these changes on top of $BASE - not pushing again"
  COMMIT_SHA="$REMOTE_PATCH_SHA"
else
  git -C "$CLONE" push --quiet --force-with-lease="refs/heads/$PATCH_BRANCH:$REMOTE_PATCH_SHA" origin "HEAD:refs/heads/$PATCH_BRANCH" >> "$LOG" 2>&1 \
    || fail "push to $PATCH_BRANCH failed (branch protection or token permissions?)"
  PUSHED=true
  log "pushed $PATCH_BRANCH @ ${COMMIT_SHA:0:12}"
fi

# ------------------------------------------------------------------ pull request (one per repo)
STAGE="pull-request"
if command -v gh >/dev/null 2>&1; then
  BODY="$WORK/pr-body.md"
  python3 "$HERE/reports.py" pr-body --row "$ROW_JSON" --level "$LEVEL" --base "$BASE" \
    --dep-summary "$REPORT_DIR/dep-update/summary.md" > "$BODY" 2>>"$LOG"
  TITLE="chore(deps): automated $LEVEL security/dependency patch"
  existing="$(gh pr list --repo "$OWNER/$REPO_NAME" --head "$PATCH_BRANCH" --base "$BASE" --state open \
              --json number,url --jq '.[0] | "\(.number)\t\(.url)"' 2>>"$LOG")"
  if [[ -n "$existing" && "$existing" != *null* ]]; then
    PR_NUMBER="$(cut -f1 <<< "$existing")"; PR_URL="$(cut -f2 <<< "$existing")"
    gh pr edit "$PR_NUMBER" --repo "$OWNER/$REPO_NAME" --title "$TITLE" --body-file "$BODY" >> "$LOG" 2>&1 \
      || fail "could not update pull request #$PR_NUMBER"
    PR_ACTION="updated"
  else
    PR_URL="$(gh pr create --repo "$OWNER/$REPO_NAME" --head "$PATCH_BRANCH" --base "$BASE" --title "$TITLE" --body-file "$BODY" 2>>"$LOG" | tail -n 1)" \
      || fail "could not create the pull request"
    PR_NUMBER="${PR_URL##*/}"
    PR_ACTION="created"
  fi
  if [[ -n "$REVIEWERS" ]]; then
    gh pr edit "$PR_NUMBER" --repo "$OWNER/$REPO_NAME" --add-reviewer "$REVIEWERS" >> "$LOG" 2>&1 || warn "could not request reviewers $REVIEWERS"
  fi
  log "pull request $PR_ACTION: $PR_URL"
else
  warn "gh CLI not found - branch pushed, open the pull request manually"
  PR_ACTION="manual"
fi

STAGE="done"
if [[ "$DEP_RC" -eq 1 ]]; then STATUS="PARTIAL"; MESSAGE="some dependencies could not be updated (see report)"; else STATUS="SUCCESS"; MESSAGE="updates pushed to $PATCH_BRANCH"; fi
finish
