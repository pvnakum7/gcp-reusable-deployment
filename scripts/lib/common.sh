#!/usr/bin/env bash
# Shared helpers for the patch scripts (bash 3.2+).
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then _R=$'\033[31m'; _G=$'\033[32m'; _Y=$'\033[33m'; _0=$'\033[0m'; else _R=""; _G=""; _Y=""; _0=""; fi
log()  { printf '%s [INFO] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; [[ -n "${LOG:-}" ]] && printf '%s [INFO] %s\n' "$(date '+%H:%M:%S')" "$*" >> "$LOG"; return 0; }
ok()   { printf '%s%s [ OK ] %s%s\n' "$_G" "$(date '+%H:%M:%S')" "$*" "$_0" >&2; [[ -n "${LOG:-}" ]] && printf '[ OK ] %s\n' "$*" >> "$LOG"; return 0; }
warn() { printf '%s%s [WARN] %s%s\n' "$_Y" "$(date '+%H:%M:%S')" "$*" "$_0" >&2; [[ -n "${LOG:-}" ]] && printf '[WARN] %s\n' "$*" >> "$LOG"; return 0; }
err()  { printf '%s%s [FAIL] %s%s\n' "$_R" "$(date '+%H:%M:%S')" "$*" "$_0" >&2; [[ -n "${LOG:-}" ]] && printf '[FAIL] %s\n' "$*" >> "$LOG"; return 0; }
die()  { err "$*"; exit 2; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required"; }
utc_now() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }
