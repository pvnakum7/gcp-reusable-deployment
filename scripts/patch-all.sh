#!/usr/bin/env bash
# =============================================================================================
#  patch-all.sh - run the dependency patch for every enabled repository in config/repositories.csv,
#  then build the consolidated reports and send the e-mails. Same steps as the central-patch
#  GitHub workflow, sequentially, for a laptop or a build server.
#
#  Usage:
#    scripts/patch-all.sh [--level patch|minor|major] [--only Repo-2,Repo-3] [--dry-run] [--no-email]
#                         [--email-dry-run] [--out output] [--check-remote]
#  Environment: GH_TOKEN (repositories), ACS_HOST / ACS_KEY / ACS_FROM (e-mail), optional TZ
#  Output (default ./output):
#    reports/<Repo>/<Repo>-patch-updated-report-DD-MM-YYYY.txt   + dep-update/ details per repository
#    results/<Repo>.json
#    summary/summary-patch-version-update-report.xlsx
#    summary/All-repo-auto-patch-update-summery-DD-MM-YYYY.txt
#    artifacts/repository-reports.zip, artifacts/execution-results.json, email-ledger.json
#  Exit: 0 all repositories OK, 1 at least one repository PARTIAL/FAILED/ERROR, 2 configuration error
# =============================================================================================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
. "$HERE/lib/common.sh"

LEVEL="" ONLY="" DRY_RUN=false EMAIL=true EMAIL_DRY=false OUT="$ROOT/output" CHECK_REMOTE=false
REPOS_CSV="$ROOT/config/repositories.csv" EMAIL_CFG="$ROOT/config/email-config.json"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --level) LEVEL="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --no-email) EMAIL=false; shift ;;
    --email-dry-run) EMAIL_DRY=true; shift ;;
    --out) OUT="$2"; shift 2 ;;
    --repos) REPOS_CSV="$2"; shift 2 ;;
    --email-config) EMAIL_CFG="$2"; shift 2 ;;
    --check-remote) CHECK_REMOTE=true; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
done
need python3; need git
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd -P)"
export PATCH_EXECUTION_ID="${PATCH_EXECUTION_ID:-${GITHUB_RUN_ID:-local-$(date '+%Y%m%d-%H%M%S')}}"

log "validating $REPOS_CSV and $EMAIL_CFG"
vargs=(validate --repos "$REPOS_CSV" --email-config "$EMAIL_CFG")
[[ "$CHECK_REMOTE" == true ]] && vargs+=(--check-remote)
python3 "$HERE/patch_config.py" "${vargs[@]}" > "$OUT/config-validation.json" || {
  cat "$OUT/config-validation.json" >&2; die "configuration is invalid"; }
REPOS="$(python3 "$HERE/patch_config.py" matrix --repos "$REPOS_CSV" --only "$ONLY" | python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)))')" \
  || die "repository selection failed"
[[ -n "$REPOS" ]] || die "no enabled repositories"
log "repositories: $(tr '\n' ' ' <<< "$REPOS")"

rc=0
while IFS= read -r repo; do
  [[ -n "$repo" ]] || continue
  pargs=(--repo "$repo" --out "$OUT" --repos "$REPOS_CSV")
  [[ -n "$LEVEL" ]] && pargs+=(--level "$LEVEL")
  [[ "$DRY_RUN" == true ]] && pargs+=(--dry-run)
  bash "$HERE/patch-repo.sh" "${pargs[@]}" || rc=1
  if [[ "$EMAIL" == true && -f "$OUT/results/$repo.json" ]]; then
    eargs=(--email-config "$EMAIL_CFG" --ledger "$OUT/email-ledger.json")
    [[ "$EMAIL_DRY" == true ]] && eargs+=(--dry-run)
    python3 "$HERE/notify.py" "${eargs[@]}" repo --result "$OUT/results/$repo.json" || true
  fi
done <<< "$REPOS"

log "consolidating reports"
python3 "$HERE/reports.py" consolidate --output "$OUT" ${LEVEL:+--level "$LEVEL"} > "$OUT/consolidate.json" \
  || die "consolidated report generation failed"
if [[ "$EMAIL" == true ]]; then
  eargs=(--email-config "$EMAIL_CFG" --ledger "$OUT/email-ledger.json")
  [[ "$EMAIL_DRY" == true ]] && eargs+=(--dry-run)
  python3 "$HERE/notify.py" "${eargs[@]}" summary --output "$OUT" || true
fi
cat "$OUT"/summary/All-repo-auto-patch-update-summery-*.txt >&2
log "outputs in $OUT"
exit "$rc"
