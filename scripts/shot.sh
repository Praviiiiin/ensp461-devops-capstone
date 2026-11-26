#!/usr/bin/env bash
# Screenshot a page with agent-browser (real browser, waits for queries to finish).
# Usage: scripts/shot.sh <url> <out.png> [width] [height] [wait-ms]
set -euo pipefail
S=pv-shots
agent-browser --session "$S" set media light >/dev/null
agent-browser --session "$S" set viewport "${3:-1600}" "${4:-1250}" >/dev/null
agent-browser --session "$S" open "$1" >/dev/null
agent-browser --session "$S" wait "${5:-6000}" >/dev/null
agent-browser --session "$S" screenshot "$2" >/dev/null
echo "saved $2"
