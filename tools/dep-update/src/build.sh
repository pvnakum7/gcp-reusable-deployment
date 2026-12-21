#!/usr/bin/env bash
# Builds the single-file dep-update.sh from dep-update.sh.in + dephelper.py.
set -euo pipefail
cd "$(dirname "$0")"
out="${1:-../dep-update.sh}"
python3 - "$out" <<'PY'
import sys
tpl = open("dep-update.sh.in").read()
helper = open("dephelper.py").read()
assert "DEPHELPER_EOF" not in helper
open(sys.argv[1], "w").write(tpl.replace("@@DEPHELPER@@", helper.rstrip("\n")))
PY
chmod +x "$out"
echo "built $out"
