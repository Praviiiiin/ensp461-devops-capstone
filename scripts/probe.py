#!/usr/bin/env python3
"""Availability probe: hammers the live endpoint like a user and reports what it saw.

Usage: probe.py --seconds 300 --out evidence/probe-x.csv [--url http://localhost:18080]
Each request is a redirect of a known short code (no redirect following). A request
counts as available when it returns 302; 5xx and connection errors count against it.
Writes per-second rows (t, ok, err5xx, conn_err, versions seen) and prints a summary.
"""

import argparse
import collections
import csv
import json
import threading
import time
import urllib.error
import urllib.request


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


OPENER = urllib.request.build_opener(NoRedirect)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://localhost:18080")
    ap.add_argument("--seconds", type=int, default=300)
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()

    req = urllib.request.Request(
        f"{a.url}/api/links",
        data=json.dumps({"url": "https://example.com/probe"}).encode(),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    code = json.load(urllib.request.urlopen(req, timeout=5))["code"]
    buckets = collections.defaultdict(
        lambda: {"ok": 0, "err5xx": 0, "conn_err": 0, "other": 0, "slow": 0}
    )
    lock = threading.Lock()
    start = time.time()
    stop = start + a.seconds

    def worker():
        while time.time() < stop:
            t0 = time.time()
            try:
                OPENER.open(f"{a.url}/{code}", timeout=3)
                kind = "other"  # a 2xx here would be wrong for a redirect
            except urllib.error.HTTPError as e:
                kind = (
                    "ok" if e.code == 302 else ("err5xx" if e.code >= 500 else "other")
                )
            except OSError:
                kind = "conn_err"
            dt = time.time() - t0
            with lock:
                b = buckets[int(t0 - start)]
                b[kind] += 1
                b["slow"] += dt > 0.5
            time.sleep(0.02)

    threads = [threading.Thread(target=worker) for _ in range(a.workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    with open(a.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["second", "epoch", "ok", "err5xx", "conn_err", "other", "slow"])
        for s in sorted(buckets):
            b = buckets[s]
            w.writerow(
                [
                    s,
                    int(start + s),
                    b["ok"],
                    b["err5xx"],
                    b["conn_err"],
                    b["other"],
                    b["slow"],
                ]
            )
    tot = {
        k: sum(b[k] for b in buckets.values())
        for k in ("ok", "err5xx", "conn_err", "other", "slow")
    }
    n = tot["ok"] + tot["err5xx"] + tot["conn_err"] + tot["other"]
    bad_seconds = sum(
        1 for b in buckets.values() if b["err5xx"] or b["conn_err"] or b["other"]
    )
    print(
        f"probe {a.url} {a.seconds}s: requests={n} ok={tot['ok']} 5xx={tot['err5xx']} conn_errors={tot['conn_err']} other={tot['other']} "
        f"slow(>0.5s)={tot['slow']} availability={100 * tot['ok'] / n:.3f}% seconds_with_errors={bad_seconds}"
    )


if __name__ == "__main__":
    main()
