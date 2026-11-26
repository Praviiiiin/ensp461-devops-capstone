#!/usr/bin/env bash
# Run a LogQL query against Loki through a temporary port-forward.
# Usage: scripts/logql.sh '<logql>' [since=15m] [limit=5]
set -euo pipefail
kubectl -n pv-monitoring port-forward svc/pv-loki 13100:3100 >/dev/null 2>&1 &
pf=$!; trap 'kill $pf' EXIT
until curl -s localhost:13100/ready >/dev/null; do sleep 0.3; done
curl -s -G localhost:13100/loki/api/v1/query_range --data-urlencode "query=$1" \
  --data-urlencode "since=${2:-15m}" --data-urlencode "limit=${3:-5}" | python3 -c '
import json, sys
d = json.load(sys.stdin)["data"]
for r in d["result"]:
    if d["resultType"] == "matrix":
        print(r["metric"], "total =", sum(int(float(v[1])) for v in r["values"][-1:]))
    else:
        print(r["stream"].get("colour"), r["stream"].get("app"))
        for ts, line in r["values"]:
            print("  ", line)'
