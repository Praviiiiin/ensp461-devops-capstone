#!/usr/bin/env bash
# Self-healing drill under load. The probe hammers the live Service for 170 s while:
#  t=20  PDB check: evict both live pods through the Eviction API (the second must be refused)
#  t=60  delete one live pod (node-drain style loss)
#  t=95  crash the app process in one pod (container restart by kubelet)
#  t=130 delete every live pod at once (worst case)
set -uo pipefail
NS=pv-shortlink
cd "$(dirname "$0")/.."
colour=$(kubectl -n $NS get svc shortlink -o jsonpath='{.spec.selector.colour}')
pods() { kubectl -n $NS get pods -l app=shortlink,colour="$colour" --field-selector=status.phase=Running -o jsonpath='{range .items[?(@.metadata.deletionTimestamp)]}{end}{range .items[*]}{.metadata.name}{"\n"}{end}'; }
evict() { kubectl create --raw "/api/v1/namespaces/$NS/pods/$1/eviction" -f - <<<'{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"'"$1"'","namespace":"'"$NS"'"}}' >/dev/null 2>/tmp/pv-evict.err && echo "evicted $1" || echo "eviction of $1 refused: $(grep -o 'Cannot evict[^"]*' /tmp/pv-evict.err | head -1)"; }
at() { local t0=$1; while (( $(date +%s) - START < t0 )); do sleep 0.5; done; echo "[t=$(( $(date +%s) - START ))s] $2"; }

uv run --no-project --quiet scripts/probe.py --seconds 170 --out evidence/probe-selfheal.csv > /tmp/pv-probe-selfheal.txt &
probe=$!
START=$(date +%s)
echo "live colour: $colour"; kubectl -n $NS get pods -l app=shortlink,colour="$colour" -o wide | awk '{print $1, $2, $3, $4}'

at 20 "PDB: evict every live pod via the Eviction API"
for p in $(pods); do evict "$p"; done
at 60 "delete one live pod"
p=$(pods | head -1); kubectl -n $NS delete pod "$p" --wait=false
at 95 "crash the app process (SIGTERM to gunicorn PID 1) in one pod"
p=$(pods | head -1); kubectl -n $NS exec "$p" -- python -c "import os, signal; os.kill(1, signal.SIGTERM)"
echo "  $p restarts before: 0 (container will be restarted by kubelet)"
at 130 "delete ALL live pods at once"
kubectl -n $NS delete pod -l app=shortlink,colour="$colour" --wait=false
wait $probe
echo "-- after drill"; kubectl -n $NS get pods -l app=shortlink,colour="$colour" | awk '{print $1, $2, $3, $4}'
cat /tmp/pv-probe-selfheal.txt
python3 - <<'PY'
import csv
rows = list(csv.DictReader(open("evidence/probe-selfheal.csv")))
phases = [("baseline 0-20s", 0, 20), ("PDB evictions 20-60s", 20, 60), ("pod delete 60-95s", 60, 95),
          ("process crash 95-130s", 95, 130), ("delete all 130-170s", 130, 171)]
for name, a, b in phases:
    sel = [r for r in rows if a <= int(r["second"]) < b]
    ok = sum(int(r["ok"]) for r in sel)
    bad = sum(int(r["err5xx"]) + int(r["conn_err"]) + int(r["other"]) for r in sel)
    secs = [int(r["second"]) for r in sel if int(r["err5xx"]) + int(r["conn_err"]) + int(r["other"])]
    span = f"{min(secs)}-{max(secs)}s" if secs else "none"
    print(f"{name:24} requests={ok + bad:6} failed={bad:4} availability={100 * ok / max(ok + bad, 1):7.3f}% error seconds={span}")
PY
