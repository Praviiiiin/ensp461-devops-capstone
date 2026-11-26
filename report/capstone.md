# Capstone: ShortLink, an End-to-End DevOps Automation Platform

**Repository:** [github.com/Praviiiiin/ensp461-devops-capstone](https://github.com/Praviiiiin/ensp461-devops-capstone)

## 1 Objective and scope

The objective is to take one real application from a Git commit to a production release on Kubernetes, with every step automated, gated and observable.
The application is ShortLink, a URL-shortener REST API written in Python (Flask, gunicorn) with PostgreSQL as its store.
Everything in this report was run on one Mac (Apple silicon) with Docker 29.8.2 and the OrbStack Kubernetes cluster v1.36 (single node).
All numbers and outputs are copied from the raw logs in `evidence/`, which were written by `scripts/rec.sh` while the commands ran.
The cluster is shared with another job, so every namespace, Helm release, ClusterRole and Docker container of this project carries the prefix `pv-`.

| Requirement | How it is met | Where |
|---|---|---|
| Version control | Git, one commit per logical change, including 14 fix commits for problems found during testing | `git log`, Appendix A |
| CI/CD with quality and security gates | Ten-stage pipeline: ruff, pytest with 80% coverage gate, bandit, pip-audit, gitleaks, build, Trivy image, Trivy IaC, integration tests on PostgreSQL, deploy | `scripts/pipeline.sh`, `.github/workflows/ci-cd.yml` |
| Containerization | Multi-stage image, non-root uid 10001, pip removed, OS packages patched | `Dockerfile` |
| Kubernetes orchestration | Two colour Deployments, PostgreSQL StatefulSet with PVC, Services, startup/readiness/liveness probes, ConfigMap, Secret, HPA, PDB, NetworkPolicy, limits | `k8s/` |
| Infrastructure as code | OpenTofu: namespaces, quota, LimitRange, generated secrets, four Helm releases, alert receiver; idempotent second plan | `infra/terraform/main.tf` |
| Monitoring and alerting | Prometheus, Alertmanager with webhook receiver, Grafana with a provisioned dashboard, five alert rules | `monitoring/` |
| Centralized logging | Fluent Bit DaemonSet to Loki, viewed in Grafana and queried with LogQL | `monitoring/fluent-bit-values.yaml`, `scripts/logql.sh` |
| Security | SAST, dependency CVEs, image scan, IaC scan, secret scan, restricted Pod Security, non-root read-only containers, enforced NetworkPolicy, least-privilege RBAC | Section 4.10 |
| Advanced deployment | Blue-green with smoke tests, Prometheus analysis window, bake period and automatic switch-back | `scripts/bluegreen.py` |
| Recoverability | Verified pg_dump CronJob, restore Job, DR drill with measured RTO, self-healing drill under load, HPA scale-out | `k8s/backup.yaml`, `scripts/*-drill.sh` |

## 2 Architecture

![Figure 1: ShortLink platform architecture on the shared OrbStack cluster](diagrams/architecture.svg)

The host side holds the Git repository, the pipeline runner, the blue-green release script and OpenTofu.
Namespace `pv-shortlink` holds the application: two identical Deployments (`shortlink-blue`, `shortlink-green`), a live Service on port 18080 whose selector names one colour, and a preview Service on port 18081 that always points at the idle colour.
PostgreSQL 17 runs as a StatefulSet with a 1 Gi PVC and a postgres-exporter sidecar; a CronJob writes verified dumps to a second PVC.
Namespace `pv-monitoring` holds Prometheus, Alertmanager, Grafana, kube-state-metrics, Loki and Fluent Bit, all installed as Helm releases by OpenTofu.
The release script reads Prometheus during the analysis window and the bake period, which is the dashed link in Figure 1.

| Component | Version | Notes |
|---|---|---|
| ShortLink | 1.0.0, 1.1.0 | Flask 3.1.3, gunicorn 22.0.0 (1 worker, 8 threads), psycopg 3.2.12 |
| PostgreSQL | 17-alpine | exporter `postgres-exporter:v0.18.1` |
| Prometheus / Alertmanager | v3.16.0 | chart `prometheus` 30.0.1, 5 s scrape interval |
| Grafana | 12.3.1 | chart `grafana` 10.5.15 |
| Loki / Fluent Bit | 3.6.20 / 5.1.3 | charts `loki` 7.7.0, `fluent-bit` 0.58.3 |
| OpenTofu | 1.13.9 | providers kubernetes 3.5.0, helm 3.3.0, random 3.9.1 |
| Gate tools | ruff 0.17.6, bandit 1.9.4, pip-audit 2.10.1, gitleaks 8.30.1, Trivy 0.76.2 | run via uvx or Docker |

## 3 Delivery lifecycle

| Stage | Tooling | Blocks the release if |
|---|---|---|
| Lint | ruff check and ruff format --check | any rule violation or unformatted file |
| Unit tests | pytest, pytest-cov | a test fails or coverage is below 80% |
| SAST | bandit | any finding of medium severity or higher |
| Dependency CVEs | uv pip compile, then pip-audit on the full transitive set | any known vulnerability |
| Secret scan | gitleaks over the whole Git history | any leak |
| Build | docker build with the version as build arg | the build fails |
| Image scan | Trivy image | HIGH or CRITICAL vulnerability that has a fix |
| IaC scan | Trivy config on Dockerfile, Terraform, manifests and Helm charts rendered with our values | HIGH or CRITICAL misconfiguration not in the justified ignore file |
| Integration tests | pytest against a throwaway `pv-ci-postgres` container | a test fails |
| Deploy | `bluegreen.py` | smoke test or analysis fails (no switch), or the bake breaches twice (automatic switch-back) |

The GitHub Actions workflow runs the same gates in the same order as jobs `quality`, `integration`, `image` and `deploy`.
GitHub runners were not used for this project, so every recorded run comes from the local runner `scripts/pipeline.sh`, which stops at the first failing stage.

## 4 Implementation and evidence

### 4.1 Application

ShortLink exposes `POST /api/links` (optional custom `alias` since 1.1.0), `GET /<code>` (302 redirect, hit counted in one `UPDATE ... RETURNING` query), `GET /api/links/<code>` (stats), `/healthz`, `/readyz` (runs `SELECT 1`) and `/metrics`.
Database settings come from the standard libpq variables (`PGHOST`, `PGUSER`, `PGPASSWORD` and so on), so the code holds no connection string.
Every request is counted in `shortlink_http_requests_total` and timed in `shortlink_http_request_duration_seconds`, both labelled with `version` and `colour`, and every non-probe request is logged as one JSON line.
Three environment flags inject faults for the drills: `FAULT_ERROR_RATE`, `FAULT_LATENCY_MS` and `FAULT_AFTER_SECONDS`.
Probe endpoints are never faulted, so a faulty build still passes its health checks, which is how real application bugs behave.

```python
@app.before_request
def start_timer():
    g.t0 = time.perf_counter()
    if request.path in PROBE_PATHS or time.monotonic() - started < after_s:
        return None
    if latency_ms:
        time.sleep(latency_ms / 1000)
    if error_rate and random.random() < error_rate:  # noqa: S311  # nosec B311
        return jsonify(error="injected fault"), 500
```

**Verified output** (live Service on OrbStack, `evidence/app-smoke.log`):

```text
{"colour":"blue","status":"ok","version":"1.0.0"}
{"colour":"blue","status":"ready","version":"1.0.0"}
{"code":"3bbruoM","short_url":"http://localhost:18080/3bbruoM","url":"https://www.krmangalam.edu.in/"}
HTTP/1.1 302 FOUND
{"code":"3bbruoM","created_at":"2026-11-26T07:38:06.913399+00:00","hits":1,"url":"https://www.krmangalam.edu.in/"}
{"error":"url must be an absolute http(s) URL up to 2048 characters"}
 HTTP 400
```

### 4.2 Version control

The repository was created with `git init` and the local identity E Pravin.
It holds 33 commits; every fix for a problem found while testing is its own commit, so the history doubles as the problem log of Section 6.
Release 1.1.0 (custom aliases) is commit `c14eb32`; the image `shortlink:1.1.0` used by both blue-green runs was built from that application code, which did not change afterwards.
The full history is listed in Appendix A.

### 4.3 Containerization

{{file:Dockerfile}}

The runtime stage upgrades Debian packages and uninstalls pip, because Trivy found HIGH CVEs in the OS package `libzstd1` and in urllib3 and msgpack vendored inside pip (Section 6).
The resulting image is 171 MB and runs as uid 10001 (`evidence/build-1.0.0.log`: `uid=10001(app) gid=10001(app) groups=10001(app)`).
`.dockerignore` excludes everything except the requirements file and the package, so tests, evidence and state files never enter the build context.

### 4.4 CI/CD pipeline

Ten pipeline runs were recorded; five were blocked by real findings and two by bugs in the pipeline itself.

| Run | Commit | Result | Blocking stage and finding |
|---|---|---|---|
| 1 | ec0bedf | blocked | lint: ruff S311 on the fault-injection RNG |
| 2 | 5731e11 | blocked | unit-tests: pipeline bug, requirement path wrong after `cd app` |
| 3 | 2f1bc13 | blocked | dependency-cves: pip-audit crashed building a venv (SIGABRT in ensurepip) |
| 4 | 2617758 | blocked | dependency-cves: flask 3.1.2, PYSEC-2026-2151 |
| 5 | 6a94724 | blocked | image-scan: 6 HIGH (libzstd1, urllib3 x2, msgpack x2, setuptools) |
| 6 | 1e1e3b9 | passed | all nine gates (no deploy stage requested) |
| 7 | c14eb32+ | blocked | iac-scan: findings in upstream chart defaults (vendored archives) |
| 8 | b181bbe+ | blocked | iac-scan: KSV-0056, deployer Role may patch Services |
| 9 | 79e1444 | blocked | deploy: smoke test hit the preview before the scale-up was observed |
| 10 | d80821d | passed | all ten stages, release 1.1.0 promoted |

**Verified output** (run 4, `evidence/pipeline-run4.log`):

```text
Found 2 known vulnerabilities in 1 package
Name  Version ID              Fix Versions
----- ------- --------------- ------------
flask 3.1.2   PYSEC-2026-2151 3.1.3
flask 3.1.2   PYSEC-2026-2151 3.1.3
::error:: stage dependency-cves failed - release blocked
```

**Verified output** (run 5, `evidence/pipeline-run5.log`, trimmed):

```text
shortlink:6a94724 (debian 13.8)
Total: 1 (HIGH: 1, CRITICAL: 0)
│ libzstd1 │ CVE-2026-124851 │ HIGH │ fixed │ 1.5.7+dfsg-1 │ 1.5.7+dfsg-1+deb13u1 │
Python (python-pkg)
Total: 5 (HIGH: 5, CRITICAL: 0)
│ msgpack    │ CVE-2026-114613     │ HIGH │ fixed │ 1.1.2  │ 1.2.3  │
│            │ GHSA-6v7p-g79w-8964 │      │       │        │ 1.2.1  │
│ setuptools │ CVE-2025-47273      │      │       │ 70.3.0 │ 78.1.1 │
│ urllib3    │ CVE-2026-97687      │      │       │ 2.7.0  │ 2.8.0  │
│            │ CVE-2026-97689      │      │       │        │        │
::error:: stage image-scan failed - release blocked
```

**Verified output** (run 10, `evidence/pipeline-run10-deploy.log`, colour codes removed):

```text
Required test coverage of 80% reached. Total coverage: 82.47%
22 passed, 3 deselected in 0.24s
No known vulnerabilities found
INF 28 commits scanned.
INF no leaks found
3 passed, 22 deselected in 0.37s
...
PASS  lint (1s)
PASS  unit-tests (1s)
PASS  sast-bandit (0s)
PASS  dependency-cves (1s)
PASS  secret-scan (0s)
PASS  build-image (5s)
PASS  image-scan (1s)
PASS  iac-scan (4s)
PASS  integration-tests (7s)
PASS  deploy-bluegreen (245s)
```

### 4.5 Infrastructure as code

OpenTofu manages everything below the application: the two namespaces (the app namespace enforces Pod Security `restricted`), a ResourceQuota and a LimitRange, the database and Grafana admin secrets generated with `random_password`, the Prometheus, Loki, Fluent Bit and Grafana Helm releases, and the Alertmanager webhook receiver through `kubernetes_manifest`.
The state stays local and git-ignored because it contains the generated passwords; a scan of every file in the repository found them only in `terraform.tfstate` and its backup.
The Helm charts are vendored as pinned archives in `infra/charts/`, because downloading the remote repository indexes made each plan take more than five minutes.

```hcl
resource "random_password" "db" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "db" {
  metadata {
    name      = "shortlink-db"
    namespace = kubernetes_namespace_v1.app.metadata[0].name
  }
  data = {
    POSTGRES_USER     = "shortlink"
    POSTGRES_PASSWORD = random_password.db.result
    PGUSER            = "shortlink"
    PGPASSWORD        = random_password.db.result
    DATA_SOURCE_NAME  = "postgresql://shortlink:${random_password.db.result}@127.0.0.1:5432/shortlink?sslmode=disable"
  }
}

resource "helm_release" "prometheus" {
  name      = "pv-prometheus"
  namespace = kubernetes_namespace_v1.monitoring.metadata[0].name
  chart     = "${path.module}/../charts/prometheus-30.0.1.tgz" # vendored, pinned prometheus 30.0.1
  values = [
    file("${path.module}/../../monitoring/prometheus-values.yaml"),
    yamlencode({ serverFiles = { "alerting_rules.yml" = yamldecode(file("${path.module}/../../monitoring/alert-rules.yaml")) } }),
  ]
}
```

**Verified output** (`evidence/tofu-plan.log`, `evidence/tofu-plan-slow.log`, `evidence/tofu-plan-idempotent.log`):

```text
$ tofu plan -out=pv.tfplan
Plan: 15 to add, 0 to change, 0 to destroy.

$ time tofu plan            # remote chart repositories, before vendoring
Plan: 0 to add, 2 to change, 0 to destroy.
real	5m10.065s

$ time tofu plan -detailed-exitcode     # final configuration, second plan
No changes. Your infrastructure matches the configuration.
real	0m1.821s
detailed-exitcode=0
```

The application layer is plain Kustomize (`kubectl apply -k k8s`), applied once to bootstrap blue 1.0.0.
After that the release script owns the image, version, replica count and Service selectors of the two colours.

### 4.6 Kubernetes orchestration

| Object | Purpose |
|---|---|
| Deployment `shortlink-blue` / `shortlink-green` | identical specs; `maxUnavailable: 0`; startup, readiness (`/readyz`, every 2 s) and liveness (`/healthz`) probes; `preStop` sleep of 5 s; requests 50m/64Mi, limits 500m/192Mi |
| Services `shortlink` / `shortlink-preview` | LoadBalancer on 18080 (live colour) and 18081 (idle colour) |
| StatefulSet `shortlink-db` | PostgreSQL 17 with a 1 Gi `local-path` PVC and the exporter sidecar |
| ConfigMap `shortlink-config`, Secret `shortlink-db` | connection settings and generated credentials |
| HPA per colour | 2 to 5 replicas at 60% CPU; it ignores a colour while that colour is scaled to 0 |
| PDB per colour | `minAvailable: 1` |
| NetworkPolicy | default deny for ingress and egress, then an allow-list (Section 4.10) |
| CronJob `shortlink-db-backup` | verified `pg_dump` every 15 minutes, keeps five dumps |
| ResourceQuota, LimitRange | from OpenTofu; final usage `requests.cpu 210m/2, requests.memory 288Mi/2Gi, pods 3/25` |

```yaml
      securityContext:
        runAsNonRoot: true
        runAsUser: 10001
        runAsGroup: 10001
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: shortlink
          readinessProbe:
            httpGet: {path: /readyz, port: http}
            periodSeconds: 2
            timeoutSeconds: 2
            failureThreshold: 1
          lifecycle:
            preStop: {sleep: {seconds: 5}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          volumeMounts:
            - {name: tmp, mountPath: /tmp}
```

The HPA worked under the probe load, using the metrics-server that the other job had already installed in `kube-system`.

**Verified output** (`evidence/hpa-events.log`, trimmed):

```text
Normal   SuccessfulRescale   17m    New size: 3; reason: cpu resource utilization (percentage of request) above target
Normal   SuccessfulRescale   6m52s  New size: 5; reason: cpu resource utilization (percentage of request) above target
Normal   SuccessfulRescale   50s    New size: 2; reason: All metrics below target
```

### 4.7 Blue-green release with automated verification and rollback

`scripts/bluegreen.py` runs as the namespaced ServiceAccount `pv-deployer` through `kubectl --as` and performs five steps.
First it patches the idle colour with the new image, version and fault flags, scales it to two replicas and waits until the replicas are ready and the preview Service answers with the new version.
Second it runs smoke tests through the preview: health, readiness, create, redirect and stats.
Third it drives about 20 requests per second at the preview for 45 seconds and gates on the Prometheus error ratio (at most 1%) and p95 latency (at most 250 ms) of that colour and version.
Fourth it flips the live Service selector and points the preview at the old colour.
Fifth it bakes for 180 seconds, checking the new colour every 10 seconds over a 30-second window; two consecutive breaches (5xx ratio above 5% or p95 above 300 ms) switch the selector back and scale the bad colour to zero.
While each run was in progress, `scripts/probe.py` sent redirect requests to the live endpoint from six threads (about 180 requests per second) and recorded every outcome per second.

Run 1 deployed `1.1.0-rc1` with `FAULT_ERROR_RATE=0.3` and `FAULT_AFTER_SECONDS=120`.
The delay is deliberate: it models a latent bug that passes the preview checks and only shows under production traffic, so the run exercises the post-switch rollback path.

**Verified output** (`evidence/bluegreen-run1-faulty.log`, trimmed):

```text
[13:56:56 +    0s] live=blue idle=green release=1.1.0-rc1 image=shortlink:1.1.0
[13:57:05 +    8s] deployed 1.1.0-rc1 to green (2 replicas ready)
[13:57:08 +   11s] smoke tests passed on preview (code kSGYaza)
[13:58:01 +   64s] analysis: sent=854 observed=849 error_ratio=0.0000 p95=0.023429252377010955
[13:58:01 +   65s] SWITCHED live traffic blue -> green
[13:58:11 +   75s] bake: req_30s=1514 error_ratio=0.0000 p95=0.03606249999999988 breaches=0
...
[13:59:01 +  125s] bake: req_30s=5710 error_ratio=0.0000 p95=0.018084575431221227 breaches=0
[13:59:11 +  135s] bake: req_30s=5898 error_ratio=0.0504 p95=0.0162362962277078 breaches=1
[13:59:21 +  145s] bake: req_30s=5392 error_ratio=0.0922 p95=0.021760234149460392 breaches=2
[13:59:22 +  145s] ROLLED BACK live traffic green -> blue 81s after switch
[13:59:22 +  146s] scaled green to 0; release 1.1.0-rc1 rejected
[exit 2]
```

**Verified output** (`evidence/probe-run1.log`):

```text
probe http://localhost:18080 330s: requests=62810 ok=62309 5xx=501 conn_errors=0 other=0 slow(>0.5s)=6 availability=99.202% seconds_with_errors=21
```

The probe CSV shows the first 5xx at 13:59:01 and the last at 13:59:21, so users saw the faulty release for 21 seconds before the automatic switch-back.
There were no connection errors at either selector flip.

Run 2 was the healthy release 1.1.0 through the full pipeline (`DEPLOY=1 VERSION=1.1.0 scripts/pipeline.sh`, run 10).

**Verified output** (`evidence/pipeline-run10-deploy.log`, trimmed):

```text
[14:07:47 +    0s] live=blue idle=green release=1.1.0 image=shortlink:1.1.0
[14:07:57 +   10s] deployed 1.1.0 to green (2 replicas ready, preview answering)
[14:07:57 +   10s] smoke tests passed on preview (code EVeUBSC)
[14:08:50 +   63s] analysis: sent=849 observed=884 error_ratio=0.0000 p95=0.020783822116022515
[14:08:51 +   64s] SWITCHED live traffic blue -> green
...
[14:11:41 +  235s] bake: req_30s=5895 error_ratio=0.0000 p95=0.009995992091175918 breaches=0
[14:11:51 +  245s] bake: req_30s=5674 error_ratio=0.0000 p95=0.016382009306938686 breaches=0
[14:11:52 +  245s] PROMOTED 1.1.0 on green; previous colour blue scaled to 0
```

**Verified output** (`evidence/probe-run2.log`):

```text
probe http://localhost:18080 400s: requests=70951 ok=70951 5xx=0 conn_errors=0 other=0 slow(>0.5s)=26 availability=100.000% seconds_with_errors=0
```

![Figure 2: Prometheus range queries over both runs (request rate, 5xx ratio and p95 by colour), generated by scripts/chart.py](diagrams/bluegreen-runs.png)

Figure 2 is drawn from real Prometheus range-query data saved in `evidence/bluegreen-prometheus.json`.
The dips in blue traffic between 14:02 and 14:07 are the three pipeline attempts that were blocked (runs 7 to 9), where the probe was stopped and restarted; they are not outages.

![Figure 3: Grafana dashboard during run 1; green 1.1.0-rc1 errors and the switch back to blue](../evidence/screenshots/grafana-run1-rollback.png)

![Figure 4: Grafana dashboard during run 2; green 1.1.0 takes all traffic with no errors](../evidence/screenshots/grafana-run2-promote.png)

### 4.8 Monitoring and alerting

Prometheus scrapes only this project: the app and exporter pods in `pv-shortlink` (by annotation), kube-state-metrics (limited to the two `pv-` namespaces) and the kubelet `/metrics/resource` endpoint filtered to `pv-` namespaces.
The chart's default cluster-wide jobs are disabled, because the first version also scraped the other job's pods and raised alerts about them (Section 6).

**Verified output** (`evidence/prometheus-targets.log`):

```text
kube-state-metrics   -                                http://pv-prometheus-kube-state-metrics.pv-monitoring.svc:8080/metrics up
kubernetes-cadvisor  -                                https://192.168.139.2:10250/metrics/cadvisor         up
kubernetes-pods      shortlink-blue-bb79784cd-zc89k   http://192.168.194.94:8080/metrics                   up
kubernetes-pods      shortlink-db-0                   http://192.168.194.122:9187/metrics                  up
kubernetes-pods      shortlink-blue-bb79784cd-6kl47   http://192.168.194.105:8080/metrics                  up
prometheus           -                                http://localhost:9090/metrics                        up
```

That listing was recorded before the last scrape fix; the cAdvisor job was then replaced by `kubelet-resource` on `/metrics/resource`, because the OrbStack kubelet returned only 11 machine-level series from `/metrics/cadvisor` and no per-container data.

{{file:monitoring/alert-rules.yaml}}

Alertmanager groups by alert name and colour and posts to `pv-alert-sink`, a 15-line webhook receiver that prints each notification as one JSON line, so notifications also reach Loki.
In run 1, `ShortLinkHighErrorRate` for green 1.1.0-rc1 reached Alertmanager and the receiver logged its resolution; the release script had already switched traffic back, which is the intended order (rollback first, page second).

The alerting drill (`scripts/alert-drill.sh`) stopped PostgreSQL for about 110 seconds under probe load.

**Verified output** (`evidence/alert-drill.log`, trimmed):

```text
[14:24:00] scale shortlink-db to 0 (simulated database outage)
[14:24:50] alerts:
    ShortLinkPodsNotReady shortlink-green-7486b5dc54-54vv2 pending
    ShortLinkDatabaseDown  firing
[14:25:15] alerts:
    ShortLinkPodsNotReady shortlink-green-7486b5dc54-zhj87 firing
    ...
    ShortLinkDatabaseDown  firing
[14:25:49] scale shortlink-db back to 1
[recovery] first ready response 9.2 s after the database was started
-- notifications received by the webhook (alert-sink)
{"receiver": "alert-sink", "status": "firing", "alertname": "ShortLinkDatabaseDown", ...
{"receiver": "alert-sink", "status": "firing", "alertname": "ShortLinkPodsNotReady", ...
{"receiver": "alert-sink", "status": "resolved", "alertname": "ShortLinkPodsNotReady", ...
{"receiver": "alert-sink", "status": "resolved", "alertname": "ShortLinkDatabaseDown", ...
```

![Figure 5: Prometheus alert rules during the database outage drill](../evidence/screenshots/prometheus-alerts-db-outage.png)

![Figure 6: Alertmanager groups routed to the alert-sink webhook](../evidence/screenshots/alertmanager-db-outage.png)

The Grafana dashboard is provisioned from `monitoring/grafana-dashboard.json` and shows database status, available replicas per colour, firing alerts, request rate, 5xx ratio and p95 latency by colour and version, restarts, CPU and memory by colour, and a Loki panel of 5xx log lines.

### 4.9 Centralized logging

Fluent Bit runs as a DaemonSet, tails the container logs of `pv-shortlink` (plus the alert receiver), adds Kubernetes metadata, merges the JSON log fields and ships to Loki with the labels `namespace`, `app`, `colour` and `container`.
Loki runs as a single binary with filesystem storage and 72 hours of retention.
This replaces EFK, which would not fit next to the other job on one node.

```text
[OUTPUT]
    Name        loki
    Match       kube.*
    Host        pv-loki.pv-monitoring.svc.cluster.local
    Port        3100
    Labels      job=fluent-bit, namespace=$kubernetes['namespace_name'], app=$kubernetes['labels']['app'], colour=$kubernetes['labels']['colour'], container=$kubernetes['container_name']
```

**Verified output** (two LogQL queries after run 1, `evidence/loki-trace-run1.log`):

```text
$ scripts/logql.sh 'sum by (version, colour, status) (count_over_time({namespace="pv-shortlink", app="shortlink"} | json | status >= 500 [20m]))'
{'colour': 'green', 'status': '500', 'version': '1.1.0-rc1'} total = 501

$ scripts/logql.sh '{namespace="pv-shortlink", app="shortlink", colour="green"} | json | status >= 500 | line_format ...'
   2026-11-26T08:29:22 GET /G05elH4 status=500 version=1.1.0-rc1 62.18ms
   2026-11-26T08:29:21 GET /G05elH4 status=500 version=1.1.0-rc1 0.23ms
```

Loki counted 501 server errors, all from green 1.1.0-rc1, which is exactly the 501 5xx responses the probe saw from outside.
Log timestamps in the `ts` field are UTC (08:29 UTC is 13:59 IST).

### 4.10 Security

| Control | Implementation | Evidence |
|---|---|---|
| SAST | bandit, medium and above | pipeline runs 6 and 10 |
| Dependency CVEs | pip-audit on the compiled transitive set | flask PYSEC-2026-2151 blocked run 4 |
| Image scan | Trivy, HIGH/CRITICAL with a fix | six HIGH blocked run 5, fixed in `1e1e3b9` |
| IaC scan | Trivy config on our files and on charts rendered with our values | run 8; chart values hardened in `b181bbe` |
| Secret scan | gitleaks over all commits | `28 commits scanned. no leaks found` |
| Secrets handling | passwords generated by `random_password`, stored only in Kubernetes Secrets and local git-ignored state | repository scan found them only in the state files |
| Containers | non-root, read-only root filesystem, all capabilities dropped, seccomp RuntimeDefault, no service-account token | `k8s/*.yaml`, enforced by Pod Security `restricted` |
| Network | default-deny NetworkPolicy with allow-list; enforced on this cluster | `evidence/netpol-test.log` |
| RBAC | `pv-deployer` Role scoped by `resourceNames` | `evidence/rbac-check.log` |

OrbStack's Kubernetes (k3s) enforces NetworkPolicy, which was verified directly rather than assumed.

**Verified output** (`evidence/netpol-test.log`):

```text
-- pod WITHOUT allow-list label (policy says: deny)
shortlink-db:5432 - no response
exit=2
-- pod WITH db-client=true (policy says: allow)
shortlink-db:5432 - accepting connections
exit=0
```

**Verified output** (`evidence/rbac-check.log`):

```text
pv-shortlink: can-i patch deployment/shortlink-green yes
pv-shortlink: can-i patch service/shortlink      yes
pv-shortlink: can-i delete deployment/shortlink-green no
pv-shortlink: can-i get secrets                  no
pv-shortlink: can-i patch statefulset/shortlink-db no
pv-shortlink: can-i create deployments           no
pv-shortlink: can-i list pods                    yes
pv-monitoring: can-i patch deployment/pv-grafana no
```

The only accepted IaC finding is KSV-0056 for this Role, recorded with its reason in `.trivyignore.yaml` and scoped to `k8s/rbac.yaml`.
The deployer must patch the two Service selectors to switch colours, and `resourceNames` limits it to those two Services, which the rule cannot see.

### 4.11 Recoverability

Each backup Job runs `pg_dump --format=custom`, checks with `pg_restore --list` that the `links` table data is in the dump, and only then renames it into place.
The disaster-recovery drill takes a fresh backup, drops the `links` table, restores the newest dump with a restore Job, and compares a fingerprint (row count plus an MD5 over every row).

**Verified output** (`evidence/dr-drill.log`):

```text
backup ok file=/backups/shortlink-20261126T085314Z.dump bytes=5079 rows_at_dump=186
fingerprint before: 186 rows, md5 4a535d9ddf6225bd66c252c2a1ffe620
== 2. disaster: DROP TABLE links
app after disaster: redirect HTTP 500, stats HTTP 500
== 3. restore from the newest dump
restoring /backups/shortlink-20261126T085314Z.dump
restored rows=186
fingerprint after:  186 rows, md5 4a535d9ddf6225bd66c252c2a1ffe620
VERIFY OK: data identical to the backup
sample link 3bbruoM -> HTTP 302
RTO (restore start -> first good redirect): 8.2 s
```

The measured RTO counts from the start of the restore to the first correct redirect, 8.2 seconds; detection time is not included.
The recovery point objective is bounded by the 15-minute backup schedule.

The self-healing drill (`scripts/selfheal-drill.sh`) ran the probe for 170 seconds against the live colour while it evicted pods through the Eviction API, deleted a pod, crashed the gunicorn process and finally deleted every live pod at once.
The first run showed 313 failed requests over 8 seconds after the process crash; the readiness probe was then tightened (Section 6) and the drill repeated.

| Phase | Before fix: failed / availability | After fix: failed / availability |
|---|---|---|
| Baseline (0 to 20 s) | 0 / 100.000% | 0 / 100.000% |
| PDB evictions (20 to 60 s) | 0 / 100.000% | 0 / 100.000% |
| Delete one pod (60 to 95 s) | 16 / 99.785% | 0 / 100.000% |
| Crash app process (95 to 130 s) | 313 / 95.604% (8 s) | 75 / 98.898% (2 s) |
| Delete all live pods (130 to 170 s) | 3 / 99.963% | 2 / 99.973% |
| Whole drill | 99.061% of 35,352 | 99.764% of 32,673 |

**Verified output** (PDB during the drill, `evidence/selfheal-drill-before-fix.log`):

```text
[t=20s] PDB: evict every live pod via the Eviction API
evicted shortlink-green-6945cf6957-8dsws
evicted shortlink-green-6945cf6957-cmqw6
evicted shortlink-green-6945cf6957-fmf2p
eviction of shortlink-green-6945cf6957-p9rpp refused: Cannot evict pod as it would violate the pod's disruption budget.
```

## 5 Results summary

| Area | Result | Measured value |
|---|---|---|
| Pipeline | ten gates, ten recorded runs | five blocked by real findings, all fixed; final run passes in about 4.5 min including a 180 s bake |
| Tests | unit and integration | 22 unit tests, coverage 82.47%; 3 integration tests on PostgreSQL 17 |
| Image | multi-stage, non-root | 171 MB, 0 fixable HIGH/CRITICAL after the fix |
| IaC | plan, apply, idempotency | 15 resources; second plan "No changes" in 1.8 s (was 5 min 10 s before vendoring charts) |
| Faulty release (run 1) | rolled back automatically | 81 s after switch; users saw errors for 21 s; availability 99.202% of 62,810 requests |
| Healthy release (run 2) | promoted | availability 100.000% of 70,951 requests, 0 connection errors |
| Logging | trace the bad release | Loki 501 errors = probe 501 errors, all green 1.1.0-rc1 |
| Alerting | DB outage drill | DatabaseDown and PodsNotReady fired, delivered and resolved |
| Backup and restore | verified dump, DR drill | RTO 8.2 s, 186 rows, identical MD5 |
| Self-healing | pods evicted, deleted and crashed under load | 99.764% availability; crash window cut from 8 s to 2 s |
| Database recovery | DB restarted after outage | app ready 9.2 s after the database started |
| HPA | CPU-based scale-out | 2 to 5 replicas under about 180 req/s, back to 2 afterwards |
| NetworkPolicy | enforced | unlabelled pod blocked, labelled pod allowed |

## 6 Problems found and fixed

| # | Problem as observed | Root cause | Fix | Commit |
|---|---|---|---|---|
| 1 | Lint gate failed on `random.random()` | ruff S311 does not read bandit's `nosec` | explicit `noqa: S311`, plus ruff format | `5731e11` |
| 2 | Unit stage: `File not found: app/requirements.txt` | relative path used after `cd app` | absolute paths in the runner | `2f1bc13` |
| 3 | pip-audit crashed with SIGABRT | it builds a venv with ensurepip, which aborted on this host | compile a full lock with uv, audit with `--disable-pip --no-deps` | `2617758` |
| 4 | flask 3.1.2 has PYSEC-2026-2151 | outdated pin | bump to 3.1.3 | `6a94724` |
| 5 | Six HIGH CVEs in the image | unpatched libzstd1; urllib3 and msgpack vendored in pip | `apt-get upgrade`, uninstall pip | `1e1e3b9` |
| 6 | Prometheus in CrashLoopBackOff | default 10 s scrape timeout above the 5 s interval | `scrape_timeout: 4s` | `c7aa6d5` |
| 7 | Prometheus scraped the other job's pods and alerted on them | chart defaults scrape the whole cluster | own scrape jobs limited to `pv-` namespaces | `7acbba9`, `feb3d72` |
| 8 | PodsNotReady fired for completed backup pods | Succeeded pods report ready=false | join on phase Running | `a0dca4e` |
| 9 | Grafana killed by its liveness probe | about 3 min of first-start SQLite migrations | PVC and 300 s initial delay | `8a02497` |
| 10 | Every `tofu plan` took 5 min 10 s | helm provider downloads full repository indexes | vendor pinned chart archives | `b5f8df2` |
| 11 | Grafana init container failed on second rollout | root `chown` denied on the PVC | disable it (fsGroup is enough), Recreate strategy | `59935b0` |
| 12 | CPU and memory panels empty | OrbStack kubelet has no per-container cAdvisor series | scrape `/metrics/resource` | `dfdd8b7` |
| 13 | TargetDown fired for pods that were only terminating | 30 s window too short | `for: 1m` | `2d86deb` |
| 14 | Trivy findings in our deployed charts | charts' defaults: writable roots, Secret access for KSM and Loki | hardened values; scan rendered charts | `b181bbe`, `9f620fc` |
| 15 | Deploy aborted: preview refused connections | `rollout status` returned before the scale-up was observed | wait for ready replicas and the preview answering | `d80821d` |
| 16 | 313 failed requests over 8 s after an app crash | readiness checked every 5 s with threshold 2 | every 2 s, threshold 1 | `ad03eee` |

## 7 Constraints and limitations

The cluster is a single OrbStack node shared with another job, so failure domains, multi-node scheduling and real load balancing are not demonstrated; the topology spread constraint is present but has no effect.
The node was restarted once during the work (all pods on the cluster restarted at about 13:43 IST), which shows up as restart counts on the dashboard.
GitHub Actions was not run; the workflow file is the specification and `scripts/pipeline.sh` is the equivalent that produced every recorded run.
The deploy job in the workflow assumes a self-hosted runner that can reach the cluster and Prometheus.
The fault in run 1 is injected with a time delay on purpose, so that it passes the preview analysis; a fault active from the start would be caught before the switch, which this report does not separately show.
After promotion the old colour is scaled to zero, so a later rollback needs a redeploy rather than an instant selector flip.
`kubectl apply -k k8s` after bootstrap would reset the colour Deployments; a GitOps controller would remove this split ownership.
The availability probe runs on the same Mac as the cluster, so it measures the service path but not real network conditions.
The HPA relies on a metrics-server that another job installed; it was reused, not installed by this project.
PostgreSQL is a single instance; backups are logical dumps on a PVC on the same node, so they protect against data loss inside the database but not against loss of the node.
Grafana allows anonymous read-only access so that screenshots can be taken headlessly, which is acceptable only on a local cluster.
Two names from upstream charts do not carry the `pv-` prefix (Service `loki-headless`); everything this project names itself does.
The gunicorn pin 22.0.0 passed pip-audit and Trivy at the time of the runs; the scanners' databases are the only CVE source used.

## 8 Conclusion

ShortLink goes from commit to production through ten automated gates, and every gate blocked at least one real problem or proved it could.
The blue-green release rejected a faulty build 81 seconds after the switch with 21 seconds of user-visible errors, and promoted the healthy build with 100% measured availability over 70,951 requests.
Metrics, alerts and logs agree with each other and with the external probe, down to the same count of 501 failed requests.
Backups are verified when taken, a full table loss was restored in 8.2 seconds with identical data, and the self-healing drill exposed and then fixed a slow readiness probe.
The sixteen problems in Section 6 were found by running the platform, not by reading it, which is the main lesson of the project.

## Appendix A: Repository structure

```text
capstone/
├── .github/workflows/ci-cd.yml    GitHub Actions equivalent of the pipeline
├── .trivyignore.yaml              one justified, scoped IaC exception
├── Dockerfile, .dockerignore
├── README.md                      bring-up, endpoints, drills, teardown
├── app/
│   ├── shortlink/app.py, store.py Flask API and PostgreSQL store
│   ├── tests/                     unit tests (fake store), integration tests (real PostgreSQL)
│   └── requirements*.txt, pyproject.toml
├── infra/
│   ├── charts/                    vendored Helm charts (pinned)
│   └── terraform/main.tf          namespaces, quota, secrets, Helm releases, alert receiver
├── k8s/                           Kustomize: colours, services, db, HPA, PDB, netpol, backup, RBAC
├── monitoring/                    chart values, alert rules, dashboard, alert receiver
├── scripts/
│   ├── pipeline.sh, rec.sh        local CI/CD runner and evidence recorder
│   ├── bluegreen.py, probe.py     release controller and availability probe
│   ├── restore.sh, dr-drill.sh    restore Job and disaster-recovery drill
│   ├── selfheal-drill.sh, alert-drill.sh, netpol-test.sh
│   └── chart.py, logql.sh, shot.sh
├── evidence/                      raw logs, probe CSVs, Prometheus data, screenshots/
└── report/                        this report and diagrams/
```

```text
f292cd9 Record evidence: pipeline runs, IaC, blue-green runs, drills, screenshots and chart
86607d5 Add README with bring-up, endpoints, drills and teardown
d404894 Add self-healing, alerting drill and Prometheus chart scripts
ad03eee Fix 8 s of refused connections after an app crash: readiness probe every 2 s, threshold 1
1897f4f Dashboard: aggregate CPU, memory and restarts by colour; one-line 5xx log panel
d80821d Fix blue-green race: wait for ready replicas and the preview answering before smoke tests
79e1444 Accept KSV-0056 for the deployer Role with a scoped, justified Trivy ignore
d08b13e Add LogQL query helper for Loki
9f620fc IaC gate: scan Helm charts rendered with our values instead of upstream defaults
b181bbe Harden monitoring charts after Trivy findings: read-only roots, no Secret access for KSM and Loki
2d86deb Fix ShortLinkTargetDown false positives for terminating pods: require 1m
dfdd8b7 Fix empty CPU/memory panels: scrape kubelet /metrics/resource; tidy dashboard thresholds
59935b0 Fix Grafana rollout: drop the root chown init container and use Recreate with the PVC
feb3d72 Fix scrape scoping: use the chart's scrapeConfigs map and scrape cAdvisor from the kubelet
d5a910a Add architecture diagram
2c7cce1 Add screenshot helper and NetworkPolicy enforcement test
b5f8df2 Vendor pinned Helm charts: remote index downloads made each plan take 5 minutes
8a02497 Fix Grafana liveness restarts during first-start migrations: PVC and longer initial delay
a0dca4e Fix ShortLinkPodsNotReady firing for completed backup Job pods
7acbba9 Scrape only this project's namespaces instead of the whole shared cluster
c14eb32 Release 1.1.0: optional custom alias when creating a short link
b93408e Add blue-green release script, availability probe, restore and DR drill scripts, GitHub Actions workflow
8245180 Add Kubernetes manifests: blue/green Deployments, PostgreSQL StatefulSet, HPA, PDB, NetworkPolicy, backups, RBAC
c7aa6d5 Fix Prometheus crash loop: scrape_timeout must not exceed the 5s scrape interval
35771e0 Provision namespaces, quotas, generated secrets and monitoring/logging stack with OpenTofu
1e1e3b9 Fix image scan: patch OS packages and remove pip from the runtime image
6a94724 Bump flask to 3.1.3 for PYSEC-2026-2151 found by pip-audit
2617758 Fix pipeline: audit a compiled lock file instead of building a pip venv
2f1bc13 Fix pipeline: resolve requirement files from the repo root
5731e11 Fix lint gate: mark fault-injection RNG as non-crypto and apply ruff format
ec0bedf Add evidence recorder and local CI/CD pipeline runner
9a8e0fd Containerise ShortLink as a non-root multi-stage image
710a69b Add ShortLink URL shortener API with unit and integration tests
```
