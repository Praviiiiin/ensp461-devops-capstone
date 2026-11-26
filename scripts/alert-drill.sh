#!/usr/bin/env bash
# Alerting drill: stop PostgreSQL for ~2 minutes under user traffic, watch the alerts fire and
# reach the webhook receiver, then bring it back and measure how fast the app recovers by itself.
set -uo pipefail
NS=pv-shortlink
cd "$(dirname "$0")/.."
alerts() { curl -s localhost:19090/api/v1/alerts | python3 -c 'import json,sys
for a in json.load(sys.stdin)["data"]["alerts"]: print("   ", a["labels"]["alertname"], a["labels"].get("pod", ""), a["state"])'; }
uv run --no-project --quiet scripts/probe.py --seconds 240 --out evidence/probe-db-outage.csv > /tmp/pv-probe-db.txt &
probe=$!
sleep 15
echo "[$(date +%T)] scale shortlink-db to 0 (simulated database outage)"
kubectl -n $NS scale statefulset shortlink-db --replicas=0
for i in 1 2 3 4; do sleep 25; echo "[$(date +%T)] alerts:"; alerts; done
scripts/shot.sh 'http://localhost:19090/alerts' evidence/screenshots/prometheus-alerts-db-outage.png 1500 1000 3000
scripts/shot.sh 'http://localhost:19093/#/alerts' evidence/screenshots/alertmanager-db-outage.png 1500 800 3000
echo "[$(date +%T)] scale shortlink-db back to 1"
t0=$(python3 -c 'import time;print(time.time())')
kubectl -n $NS scale statefulset shortlink-db --replicas=1
until [ "$(curl -s -o /dev/null -w '%{http_code}' localhost:18080/readyz)" = 200 ]; do sleep 0.5; done
python3 -c "import time; print(f'[recovery] first ready response {time.time() - $t0:.1f} s after the database was started')"
wait $probe; cat /tmp/pv-probe-db.txt
echo "[$(date +%T)] alerts after recovery:"; sleep 20; alerts
echo "-- notifications received by the webhook (alert-sink)"
kubectl -n pv-monitoring logs deploy/pv-alert-sink --since=6m | cut -c1-220
