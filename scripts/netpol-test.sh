#!/usr/bin/env bash
# Check whether the cluster enforces NetworkPolicy: try the database port from a pod that the
# allow-list does not cover, and from one that it does (label db-client=true).
set -uo pipefail
NS=pv-shortlink
try() {
  local name="$1" labels="$2"
  kubectl -n "$NS" run "$name" --rm -i --restart=Never --quiet --image=postgres:17-alpine --labels="$labels" \
    --overrides='{"spec":{"automountServiceAccountToken":false,"securityContext":{"runAsNonRoot":true,"runAsUser":70,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"'"$name"'","image":"postgres:17-alpine","command":["sh","-c","pg_isready -h shortlink-db -p 5432 -t 5; echo exit=$?"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}'
}
echo "-- pod WITHOUT allow-list label (policy says: deny)"; try pv-np-denied "app=np-test"
echo "-- pod WITH db-client=true (policy says: allow)";    try pv-np-allowed "app=np-test,db-client=true"
