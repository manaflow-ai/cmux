#!/usr/bin/env python3
"""A PR perf budget's noise band, measured on reruns of the same commit (Leo, 2026-12-15: "making sure we're always
speedy/getting speedier!").

A budget test (webviews/test/transcript-scroll-budget-browser.test.ts) prints one line a metric per run:
  scroll-budget {"metric": ..., "n": ..., "values": [...], "median": ..., "p95": ...}
Give this the logs of N runs of one commit on one host class. For each metric it takes the run medians and their
noise, sigma = perf_changepoint.noise_sigma (the robust successive-difference sigma the perf cron's change points
use), and says whether the band is tight: k x sigma at most TIGHT of the budget (a count with sigma 0 is tight at
any budget). Only a tight metric is gated; the others keep printing. `--write` puts sigma, n, host and gated into
the bands file the test reads (webviews/test/scroll-budget-bands.tsv), keeping each row's budget and k.

  python3 scripts/cmux-next/perf_budget_band.py --host cmux-need-quiet-m run1.log run2.log ... [--write]
"""

import argparse
import json
import os
import statistics
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import perf_changepoint  # noqa: E402

PREFIX = "scroll-budget "
# A band is tight when k x sigma is at most this share of the budget.
TIGHT = 0.25
BANDS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "webviews", "test", "scroll-budget-bands.tsv")
HEADER = "# metric\tunit\tbudget\tk\tsigma\tn\thost\tgated\n"


def read_runs(texts):
    """Each run's summary rows by metric: {metric: [row, ...]} in run order (pure)."""
    runs = {}
    for text in texts:
        for line in text.splitlines():
            at = line.find(PREFIX)
            if at < 0:
                continue
            try:
                row = json.loads(line[at + len(PREFIX):])
            except ValueError:
                continue
            if isinstance(row, dict) and isinstance(row.get("metric"), str):
                runs.setdefault(row["metric"], []).append(row)
    return runs


def parse_bands(text):
    rows = {}
    for line in text.splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        metric, unit, budget, k, sigma, n, host, gated = line.split("\t")
        rows[metric] = {"metric": metric, "unit": unit, "budget": float(budget), "k": float(k), "sigma": float(sigma),
                        "n": int(n), "host": host, "gated": gated == "yes"}
    return rows


def tight(budget, k, sigma):
    """Whether a band of k x sigma is tight beside the budget (pure)."""
    if sigma == 0:
        return True
    return budget > 0 and k * sigma <= TIGHT * budget


def band(rows, budget, k):
    """One metric's band from its runs' rows (pure)."""
    medians = [float(row["median"]) for row in rows]
    sigma = perf_changepoint.noise_sigma(medians)
    return {
        "n": len(medians),
        "sigma": round(sigma, 4),
        "median": statistics.median(medians) if medians else 0.0,
        "min": min(medians, default=0.0),
        "max": max(medians, default=0.0),
        "limit": round(budget + k * sigma, 4),
        "gated": len(medians) >= perf_changepoint.POOL_MIN and tight(budget, k, sigma),
    }


def fmt(value):
    return ("%.4f" % value).rstrip("0").rstrip(".") if isinstance(value, float) else str(value)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("logs", nargs="+")
    ap.add_argument("--host", required=True, help="the host class every run ran on")
    ap.add_argument("--bands", default=BANDS)
    ap.add_argument("--write", action="store_true")
    args = ap.parse_args(argv)
    texts = []
    for path in args.logs:
        with open(path, encoding="utf-8", errors="replace") as fh:
            texts.append(fh.read())
    with open(args.bands, encoding="utf-8") as fh:
        bands = parse_bands(fh.read())
    runs = read_runs(texts)
    out = [HEADER]
    print("metric\tunit\tbudget\tn\tmedian\tmin\tmax\tsigma\tk\tlimit\tgated")
    for metric, row in bands.items():
        got = band(runs.get(metric, []), row["budget"], row["k"])
        print("\t".join(fmt(x) for x in (metric, row["unit"], row["budget"], got["n"], got["median"], got["min"],
                                          got["max"], got["sigma"], row["k"], got["limit"],
                                          "yes" if got["gated"] else "no")))
        out.append("\t".join(fmt(x) for x in (metric, row["unit"], row["budget"], row["k"], got["sigma"], got["n"],
                                              args.host, "yes" if got["gated"] else "no")) + "\n")
    if args.write:
        with open(args.bands, "w", encoding="utf-8") as fh:
            fh.writelines(out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
