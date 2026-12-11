"""debug_link.sh's report: each build's wall seconds and xcodebuild's -showBuildTimingSummary categories, per arm the
p50 of its edit rounds. usage: report.py ROWS OUT_JSON N | report.py --categories XCODEBUILD_LOG"""
import datetime
import json
import os
import re
import socket
import statistics
import subprocess
import sys

# "SwiftCompile (3 tasks) | 12.345 seconds" (xcodebuild -showBuildTimingSummary)
SUMMARY = re.compile(r"^(\S+) \((\d+) tasks?\) \| ([0-9.]+) seconds", re.M)


def categories(xlog):
    try:
        text = open(xlog, errors="replace").read()
    except OSError:
        return {}
    cats = {}
    for name, _tasks, secs in SUMMARY.findall(text):
        cats[name] = round(cats.get(name, 0.0) + float(secs), 2)
    return cats


def main():
    if sys.argv[1:2] == ["--categories"]:
        cats = categories(sys.argv[2])
        top = sorted(cats.items(), key=lambda kv: -kv[1])[:10]
        print("debug_link   categories: " + ", ".join("%s %.1f" % kv for kv in top))
        return 0
    rows_path, out_path, n = sys.argv[1], sys.argv[2], int(sys.argv[3])
    builds = []
    for line in open(rows_path):
        arm, label, rc, wall, log = line.rstrip("\n").split("\t")
        xlog = log[: -len(".log")] + ".xcodebuild.log"
        builds.append({"arm": arm, "label": label, "rc": int(rc), "wall_s": float(wall),
                       "categories_s": categories(xlog)})
    arms = {}
    for b in builds:
        if b["label"].startswith("edit"):
            arms.setdefault(b["arm"], []).append(b)
    summary = {}
    for arm, rounds in arms.items():
        ok = [r for r in rounds if r["rc"] == 0]
        cats = sorted({c for r in ok for c in r["categories_s"]})
        summary[arm] = {
            "rounds_ok": len(ok),
            "edit_wall_p50_s": round(statistics.median([r["wall_s"] for r in ok]), 2) if ok else None,
            "edit_categories_p50_s": {c: round(statistics.median([r["categories_s"].get(c, 0.0) for r in ok]), 2)
                                      for c in cats},
        }
    try:
        commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    except OSError:
        commit = None
    model = subprocess.run(["sysctl", "-n", "hw.model"], capture_output=True, text=True).stdout.strip()
    cores = subprocess.run(["sysctl", "-n", "hw.ncpu"], capture_output=True, text=True).stdout.strip()
    failed = [b for b in builds if b["rc"] != 0]
    doc = {
        "schema": "dev-loop-ceiling/loop/v1", "loop": "debug_link", "commit": commit, "host": socket.gethostname(),
        "machine": {"model": model, "cores": cores},
        "measured_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "error": ("%d build(s) failed: %s" % (len(failed), ", ".join(b["arm"] + "/" + b["label"] for b in failed))
                  if failed else None),
        "rounds_per_arm": n, "arms": summary, "builds": builds,
    }
    with open(out_path, "w") as f:
        json.dump(doc, f, indent=1)
    for arm, s in summary.items():
        print("debug_link %s: edit p50 %s s; %s" % (arm, s["edit_wall_p50_s"], json.dumps(s["edit_categories_p50_s"])))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
