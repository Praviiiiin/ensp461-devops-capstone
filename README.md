# ShortLink: End-to-End DevOps Automation Platform

Capstone project for the DevOps & Automation Lab (E Pravin, 2301730215).
ShortLink is a small URL-shortener REST API (Flask + PostgreSQL) taken from commit to a blue-green production release on Kubernetes, with CI/CD gates, infrastructure as code, monitoring, alerting, centralized logging and recovery drills.
The full write-up is in `report/capstone.md`; raw outputs of every run are in `evidence/`.

## Prerequisites

- OrbStack with Kubernetes enabled (`kubectl` context `orbstack`), Docker.
- `tofu` (OpenTofu 1.8+), `helm`, `uv`, `gitleaks`, `agent-browser` (screenshots only).
- metrics-server in `kube-system` for the HPA (one was already present on the shared cluster and is reused).

## Bring it up

```bash
# 1. platform: namespaces, quotas, generated secrets, Prometheus/Alertmanager/Grafana/Loki/Fluent Bit
cd infra/terraform && tofu init && tofu apply && cd ../..

# 2. first image and application bootstrap (blue = 1.0.0, green = 0 replicas)
docker build --build-arg APP_VERSION=1.0.0 -t shortlink:1.0.0 .
kubectl apply -k k8s

# 3. a release: all CI gates, then blue-green with analysis, bake and automatic rollback
DEPLOY=1 VERSION=1.1.0 scripts/pipeline.sh
```

`kubectl apply -k k8s` is a bootstrap step only.
After that, `scripts/bluegreen.py` owns the image, version, replica count and Service selectors of the two colour Deployments, so re-applying the base would reset them.

## Endpoints (all on localhost)

| What | URL |
|---|---|
| ShortLink live | http://localhost:18080 (`POST /api/links`, `GET /<code>`, `GET /api/links/<code>`, `/healthz`, `/readyz`, `/metrics`) |
| ShortLink preview (idle colour) | http://localhost:18081 |
| Grafana (anonymous viewer) | http://localhost:13000/d/shortlink |
| Prometheus | http://localhost:19090 |
| Alertmanager | http://localhost:19093 |
| Loki | `scripts/logql.sh '<LogQL>'` (port-forward) |

Grafana admin password: `kubectl -n pv-monitoring get secret pv-grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d`.

## Drills

```bash
uv run --no-project scripts/bluegreen.py --image shortlink:1.1.0 --version 1.1.0-rc1 \
  --fault-error-rate 0.3 --fault-after-seconds 120      # faulty release, rolled back in the bake
uv run --no-project scripts/probe.py --seconds 300 --out /tmp/probe.csv   # availability probe
scripts/selfheal-drill.sh     # PDB evictions, pod loss, process crash, delete-all under load
scripts/alert-drill.sh        # database outage: alerts fire, webhook receives them, app recovers
scripts/dr-drill.sh           # backup, DROP TABLE, restore, verify, RTO
scripts/netpol-test.sh        # NetworkPolicy enforcement check
```

## Tear it down

```bash
kubectl delete -k k8s
cd infra/terraform && tofu destroy && cd ../..
docker rm -f pv-ci-postgres 2>/dev/null; docker volume rm pv-trivy-cache
```

`tofu destroy` removes both `pv-` namespaces, the four Helm releases and their ClusterRoles.
The reused metrics-server is not part of this project and is left alone.
