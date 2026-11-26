"""Chart both blue-green runs from real Prometheus range queries.

Usage: uv run --no-project --with matplotlib scripts/chart.py <start-epoch> <end-epoch>
Writes evidence/bluegreen-prometheus.json (raw query results) and
report/diagrams/bluegreen-runs.png.
"""

import datetime as dt
import json
import re
import sys
import urllib.parse
import urllib.request

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402

PROM = "http://localhost:19090/api/v1/query_range"
U = 'route!~"/healthz|/readyz|/metrics"'
QUERIES = {
    "rate": f"sum by (colour, version) (rate(shortlink_http_requests_total{{{U}}}[30s]))",
    "errors": f'sum by (colour, version) (rate(shortlink_http_requests_total{{status=~"5..",{U}}}[30s]))',
    "p95": f"histogram_quantile(0.95, sum by (le, colour) (rate(shortlink_http_request_duration_seconds_bucket{{{U}}}[30s])))",
}
COLOURS = {"blue": "#2f6fb0", "green": "#3b8a4f"}


def query(expr, start, end):
    qs = urllib.parse.urlencode({"query": expr, "start": start, "end": end, "step": 5})
    with urllib.request.urlopen(f"{PROM}?{qs}", timeout=30) as r:
        return json.load(r)["data"]["result"]


def events():
    out = []
    for log, run in (("bluegreen-run1-faulty.log", "run 1"), ("pipeline-run10-deploy.log", "run 2")):
        for line in open(f"evidence/{log}"):
            m = re.match(r"\[(\d\d:\d\d:\d\d) .*\] (SWITCHED|ROLLED BACK|PROMOTED)", line)
            if m:
                t = dt.datetime.strptime(f"2026-11-26 {m[1]}", "%Y-%m-%d %H:%M:%S")
                out.append((t, f"{run}: {m[2].lower()}"))
    return out


def main(start, end):
    data = {k: query(q, start, end) for k, q in QUERIES.items()}
    json.dump(data, open("evidence/bluegreen-prometheus.json", "w"))
    fig, axes = plt.subplots(3, 1, figsize=(11, 7.4), sharex=True)

    def series(r):
        x, y, last = [], [], None
        for t, v in r["values"]:
            if last is not None and float(t) - last > 15:  # break the line across scrape gaps
                x.append(dt.datetime.fromtimestamp(last + 5))
                y.append(float("nan"))
            x.append(dt.datetime.fromtimestamp(float(t)))
            y.append(float(v))
            last = float(t)
        return x, y

    for r in data["rate"]:
        x, y = series(r)
        c = r["metric"].get("colour", "?")
        axes[0].plot(x, y, color=COLOURS.get(c), lw=1.6, ls="--" if "rc" in r["metric"].get("version", "") else "-",
                     label=f"{c} {r['metric'].get('version')}")
    totals = {(r["metric"]["colour"], r["metric"]["version"]): dict(r["values"]) for r in data["rate"]}
    for r in data["errors"]:
        key = (r["metric"]["colour"], r["metric"]["version"])
        x, y = [], []
        for t, v in r["values"]:
            tot = float(totals.get(key, {}).get(t, 0))
            if tot:
                x.append(dt.datetime.fromtimestamp(float(t)))
                y.append(100 * float(v) / tot)
        axes[1].plot(x, y, color=COLOURS.get(key[0]), lw=1.6, label=f"{key[0]} {key[1]}")
    for r in data["p95"]:
        x, y = series(r)
        c = r["metric"].get("colour", "?")
        axes[2].plot(x, [v * 1000 for v in y], color=COLOURS.get(c), lw=1.4, label=c)

    axes[0].set_ylabel("requests/s")
    axes[1].set_ylabel("5xx ratio (%)")
    axes[1].axhline(5, color="#b03030", lw=0.8, ls=":")
    axes[1].text(axes[1].get_xlim()[0], 5.5, " bake threshold 5%", color="#b03030", fontsize=8)
    axes[2].set_ylabel("p95 latency (ms)")
    for i, (t, label) in enumerate(events()):
        for ax in axes:
            ax.axvline(t, color="#555", lw=0.8, ls="--")
        axes[0].text(t, 1.03 + 0.1 * (i % 2), label, transform=axes[0].get_xaxis_transform(), ha="center",
                     fontsize=7.5, color="#333")
    for ax in axes:
        ax.grid(alpha=0.3)
        ax.legend(loc="upper left", bbox_to_anchor=(1.0, 1.0), fontsize=8, frameon=False)
        for s in ("top", "right"):
            ax.spines[s].set_visible(False)
    axes[2].xaxis.set_major_formatter(matplotlib.dates.DateFormatter("%H:%M"))
    axes[2].set_xlabel("time (IST, 26 Nov 2026)")
    fig.tight_layout()
    fig.savefig("report/diagrams/bluegreen-runs.png", dpi=160)
    print("wrote report/diagrams/bluegreen-runs.png and evidence/bluegreen-prometheus.json")


if __name__ == "__main__":
    main(int(sys.argv[1]), int(sys.argv[2]))
