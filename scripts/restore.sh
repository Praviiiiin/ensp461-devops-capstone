#!/usr/bin/env bash
# Restore the ShortLink database from a dump on the backup PVC.
# Usage: scripts/restore.sh [dump-file-name]   (default: newest dump)
set -euo pipefail
NS=pv-shortlink
DUMP="${1:-latest}"
JOB="shortlink-db-restore-$(date +%s)"
kubectl -n "$NS" apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: $JOB
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600
  template:
    metadata:
      labels: {app: shortlink-restore, db-client: "true"}
    spec:
      restartPolicy: Never
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 70, runAsGroup: 70, fsGroup: 70, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: pg-restore
          image: postgres:17-alpine
          envFrom: [{configMapRef: {name: shortlink-config}}]
          env:
            - {name: PGUSER, valueFrom: {secretKeyRef: {name: shortlink-db, key: PGUSER}}}
            - {name: PGPASSWORD, valueFrom: {secretKeyRef: {name: shortlink-db, key: PGPASSWORD}}}
            - {name: DUMP, value: "$DUMP"}
          command: ["/bin/sh", "-ec"]
          args:
            - |
              if [ "\$DUMP" = latest ]; then f=\$(ls -1t /backups/*.dump | head -1); else f="/backups/\$DUMP"; fi
              echo "restoring \$f"
              pg_restore --clean --if-exists --no-owner --exit-on-error -d shortlink "\$f"
              echo "restored rows=\$(psql -Atc 'select count(*) from links')"
          resources: {requests: {cpu: 20m, memory: 32Mi}, limits: {cpu: 500m, memory: 128Mi}}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: backups, mountPath: /backups, readOnly: true}]
      volumes: [{name: backups, persistentVolumeClaim: {claimName: shortlink-backups}}]
YAML
kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=120s
kubectl -n "$NS" logs "job/$JOB"
