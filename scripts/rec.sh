#!/usr/bin/env bash
# Evidence recorder. Usage: scripts/rec.sh <step> '<command>'
# Appends "$ <command>" and its real combined output to evidence/<step>.log and
# returns the command's exit status.
set -uo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
step="$1"; shift
log="$root/evidence/$step.log"
mkdir -p "$root/evidence"
{ printf '\n# %s\n$ %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*"; } >>"$log"
cd "$root"
bash -c "$*" 2>&1 | tee -a "$log"
rc=${PIPESTATUS[0]}
printf '[exit %s]\n' "$rc" >>"$log"
exit "$rc"
