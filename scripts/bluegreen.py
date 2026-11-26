#!/usr/bin/env python3
"""Blue-green release with automated verification and automatic rollback.

1. Deploy the release to the idle colour and wait for the rollout.
2. Smoke-test it through the preview Service.
3. Analysis window: drive synthetic traffic at the preview Service and gate on
   the Prometheus error ratio and p95 latency of that colour and version.
4. Switch the live Service selector to the new colour.
5. Bake: keep watching the live colour; two consecutive breaches switch the
   selector back and scale the bad colour to zero.

kubectl runs as the namespaced ServiceAccount pv-deployer (see k8s/rbac.yaml).
Exit codes: 0 promoted, 1 failed before the switch, 2 rolled back after the switch.
"""

import argparse
import concurrent.futures as cf
import json
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

NS = "pv-shortlink"
AS = "system:serviceaccount:pv-shortlink:pv-deployer"
PROM = "http://localhost:19090"
LIVE_URL = "http://localhost:18080"
PREVIEW_URL = "http://localhost:18081"
PROBES = 'route!~"/healthz|/readyz|/metrics"'
T0 = time.time()


def say(msg):
    print(f"[{time.strftime('%H:%M:%S')} +{time.time() - T0:5.0f}s] {msg}", flush=True)


def kubectl(*args, capture=True):
    cmd = ["kubectl", "--context", "orbstack", "-n", NS, "--as", AS, *args]
    res = subprocess.run(cmd, capture_output=capture, text=True, check=False)
    if res.returncode != 0:
        raise RuntimeError(
            f"{' '.join(cmd)} failed: {res.stderr.strip() if capture else ''}"
        )
    return res.stdout


def http(method, url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(
        url, data=data, method=method, headers={"Content-Type": "application/json"}
    )
    opener = urllib.request.build_opener(NoRedirect)
    try:
        with opener.open(req, timeout=5) as r:
            return r.status, r.read(), r.headers
    except urllib.error.HTTPError as e:
        return e.code, e.read(), e.headers


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def prom(query):
    url = f"{PROM}/api/v1/query?" + urllib.parse.urlencode({"query": query})
    with urllib.request.urlopen(url, timeout=5) as r:
        result = json.load(r)["data"]["result"]
    return float(result[0]["value"][1]) if result else None


def colour_stats(colour, version, window):
    sel = f'colour="{colour}",version="{version}",{PROBES}'
    total = (
        prom(f"sum(increase(shortlink_http_requests_total{{{sel}}}[{window}]))") or 0.0
    )
    errors = (
        prom(
            f'sum(increase(shortlink_http_requests_total{{{sel},status=~"5.."}}[{window}]))'
        )
        or 0.0
    )
    p95 = prom(
        f"histogram_quantile(0.95, sum by (le) (increase(shortlink_http_request_duration_seconds_bucket{{{sel}}}[{window}])))"
    )
    ratio = errors / total if total else 0.0
    return total, ratio, p95


def set_selector(service, colour):
    kubectl(
        "patch",
        "service",
        service,
        "-p",
        json.dumps({"spec": {"selector": {"app": "shortlink", "colour": colour}}}),
    )


def scale(colour, replicas):
    kubectl("scale", f"deployment/shortlink-{colour}", f"--replicas={replicas}")


def wait_ready(colour, replicas, version, timeout=180):
    deadline = time.time() + timeout
    while time.time() < deadline:
        st = json.loads(kubectl("get", f"deployment/shortlink-{colour}", "-o", "json"))
        ready = st["status"].get("readyReplicas", 0) >= replicas
        if (
            ready
            and st["status"].get("observedGeneration", 0)
            >= st["metadata"]["generation"]
        ):
            try:
                status, body, _ = http("GET", f"{PREVIEW_URL}/healthz")
                if status == 200 and json.loads(body)["version"] == version:
                    return
            except OSError:
                pass
        time.sleep(1)
    raise RuntimeError(f"{colour} not ready with {version} after {timeout}s")


def smoke(base, version):
    status, body, _ = http("GET", f"{base}/healthz")
    assert status == 200 and json.loads(body)["version"] == version, (
        f"healthz {status} {body[:80]!r}"
    )
    status, _, _ = http("GET", f"{base}/readyz")
    assert status == 200, f"readyz {status}"
    status, body, _ = http(
        "POST", f"{base}/api/links", {"url": "https://example.com/smoke"}
    )
    assert status == 201, f"create {status}"
    code = json.loads(body)["code"]
    status, _, headers = http("GET", f"{base}/{code}")
    assert status == 302 and headers["Location"] == "https://example.com/smoke", (
        f"redirect {status}"
    )
    status, body, _ = http("GET", f"{base}/api/links/{code}")
    assert status == 200 and json.loads(body)["hits"] == 1, f"stats {status}"
    return code


def drive_traffic(base, seconds, rps=20):
    """Synthetic users: mostly redirects of one known code, some creates."""
    code = json.loads(
        http("POST", f"{base}/api/links", {"url": "https://example.com/analysis"})[1]
    )["code"]
    deadline = time.time() + seconds
    with cf.ThreadPoolExecutor(8) as pool:
        i = 0
        while time.time() < deadline:
            if i % 10 == 0:
                pool.submit(
                    http,
                    "POST",
                    f"{base}/api/links",
                    {"url": f"https://example.com/a/{i}"},
                )
            else:
                pool.submit(http, "GET", f"{base}/{code}")
            i += 1
            time.sleep(1 / rps)
    return i


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--image", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--fault-error-rate", default="0")
    ap.add_argument("--fault-latency-ms", default="0")
    ap.add_argument("--fault-after-seconds", default="0")
    ap.add_argument("--replicas", type=int, default=2)
    ap.add_argument("--analysis-seconds", type=int, default=45)
    ap.add_argument("--bake-seconds", type=int, default=180)
    ap.add_argument("--max-error-ratio", type=float, default=0.01)
    ap.add_argument("--max-p95-seconds", type=float, default=0.25)
    a = ap.parse_args()

    live = json.loads(kubectl("get", "service", "shortlink", "-o", "json"))["spec"][
        "selector"
    ]["colour"]
    idle = "green" if live == "blue" else "blue"
    say(f"live={live} idle={idle} release={a.version} image={a.image}")

    def abort(reason):
        say(f"ABORT before switch: {reason}; scaling {idle} to 0, live stays {live}")
        scale(idle, 0)
        sys.exit(1)

    # 1. deploy to idle colour
    env = [
        {"name": "APP_VERSION", "value": a.version},
        {"name": "FAULT_ERROR_RATE", "value": a.fault_error_rate},
        {"name": "FAULT_LATENCY_MS", "value": a.fault_latency_ms},
        {"name": "FAULT_AFTER_SECONDS", "value": a.fault_after_seconds},
    ]
    patch = {
        "spec": {
            "template": {
                "spec": {
                    "containers": [{"name": "shortlink", "image": a.image, "env": env}]
                }
            }
        }
    }
    kubectl("patch", f"deployment/shortlink-{idle}", "-p", json.dumps(patch))
    scale(idle, a.replicas)
    set_selector("shortlink-preview", idle)
    # "rollout status" alone returned before the scale-up was observed (the template was
    # patched while at 0 replicas), so also wait for ready replicas and for the preview
    # Service to answer with the new version.
    try:
        kubectl("rollout", "status", f"deployment/shortlink-{idle}", "--timeout=180s")
        wait_ready(idle, a.replicas, a.version)
    except RuntimeError as exc:
        abort(f"rollout failed: {exc}")
    say(
        f"deployed {a.version} to {idle} ({a.replicas} replicas ready, preview answering)"
    )

    # 2. smoke tests via preview
    try:
        code = smoke(PREVIEW_URL, a.version)
        say(f"smoke tests passed on preview (code {code})")
    except (AssertionError, OSError, KeyError, ValueError) as exc:
        abort(f"smoke test failed: {exc}")

    # 3. analysis window
    sent = drive_traffic(PREVIEW_URL, a.analysis_seconds)
    time.sleep(8)  # one more scrape after the last request
    total, ratio, p95 = colour_stats(idle, a.version, f"{a.analysis_seconds + 10}s")
    say(f"analysis: sent={sent} observed={total:.0f} error_ratio={ratio:.4f} p95={p95}")
    if total < sent * 0.5:
        abort("too little traffic observed by Prometheus")
    if ratio > a.max_error_ratio or (p95 or 0) > a.max_p95_seconds:
        abort(
            f"analysis gate failed (max error {a.max_error_ratio}, max p95 {a.max_p95_seconds}s)"
        )

    # 4. switch
    set_selector("shortlink", idle)
    set_selector("shortlink-preview", live)
    switched = time.time()
    say(f"SWITCHED live traffic {live} -> {idle}")

    # 5. bake
    breaches = 0
    while time.time() - switched < a.bake_seconds:
        time.sleep(10)
        total, ratio, p95 = colour_stats(idle, a.version, "30s")
        bad = total >= 20 and (ratio > 0.05 or (p95 or 0) > 0.3)
        breaches = breaches + 1 if bad else 0
        say(
            f"bake: req_30s={total:.0f} error_ratio={ratio:.4f} p95={p95} breaches={breaches}"
        )
        if breaches >= 2:
            set_selector("shortlink", live)
            set_selector("shortlink-preview", idle)
            say(
                f"ROLLED BACK live traffic {idle} -> {live} {time.time() - switched:.0f}s after switch"
            )
            scale(idle, 0)
            say(f"scaled {idle} to 0; release {a.version} rejected")
            sys.exit(2)

    scale(live, 0)
    say(f"PROMOTED {a.version} on {idle}; previous colour {live} scaled to 0")


if __name__ == "__main__":
    main()
