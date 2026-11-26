#!/usr/bin/env bash
# Disaster-recovery drill: back up, destroy the links table, restore, verify, measure RTO.
set -euo pipefail
NS=pv-shortlink
API=http://localhost:18080
psqlc() { kubectl -n "$NS" exec shortlink-db-0 -c postgres -- psql -U shortlink -d shortlink -Atc "$1"; }
fingerprint() { psqlc "select count(*) || ' rows, md5 ' || md5(coalesce(string_agg(code || url || hits, ',' order by code), '')) from links"; }

code="$(psqlc "select code from links order by created_at limit 1")"
echo "sample link $code -> HTTP $(curl -s -o /dev/null -w '%{http_code}' "$API/$code")"
echo "== 1. take a verified backup now (same template as the CronJob)"
job="pv-manual-backup-$(date +%s)"
kubectl -n "$NS" create job "$job" --from=cronjob/shortlink-db-backup
kubectl -n "$NS" wait --for=condition=complete "job/$job" --timeout=120s
kubectl -n "$NS" logs "job/$job"
before="$(fingerprint)"
echo "fingerprint before: $before"

echo "== 2. disaster: DROP TABLE links"
psqlc "drop table links"
echo "app after disaster: redirect HTTP $(curl -s -o /dev/null -w '%{http_code}' "$API/$code"), stats HTTP $(curl -s -o /dev/null -w '%{http_code}' "$API/api/links/$code")"

echo "== 3. restore from the newest dump"
t0=$(python3 -c 'import time;print(time.time())')
"$(dirname "$0")/restore.sh"
after="$(fingerprint)"  # before any new hit changes the counters
until [ "$(curl -s -o /dev/null -w '%{http_code}' "$API/$code")" = 302 ]; do sleep 0.2; done
t1=$(python3 -c 'import time;print(time.time())')
echo "fingerprint after:  $after"
[ "$before" = "$after" ] && echo "VERIFY OK: data identical to the backup" || { echo "VERIFY FAILED"; exit 1; }
echo "sample link $code -> HTTP $(curl -s -o /dev/null -w '%{http_code}' "$API/$code")"
python3 -c "print(f'RTO (restore start -> first good redirect): {$t1 - $t0:.1f} s')"
