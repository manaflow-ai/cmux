#!/usr/bin/env python3
"""Swift build profile: where a cmux Mac build's time goes, on one harness, per chip.

Leo, 2026-11-30: "pls do profile all manner of stuff new rfd time!" (RFD "Profile everything", part 2: Swift builds).

What it measures, each run on the same scheme and flags as scripts/cmux-next/check-release-compile.sh:
  cold      a fresh DerivedData each run
  warm      a no-change rebuild of a kept DerivedData
  one-edit  touch one file (--edit-file, default a leaf view), rebuild: the incremental invalidation fan-out, i.e. how
            many Swift files and modules one edit recompiles
Each mode runs --runs times (default 8; the RFD asks n>=8) and reports p50/p95 wall time.
--function-timings adds -debug-time-function-bodies and -warn-long-expression-type-checking, and the report lists the
slowest function bodies and expressions, summed over files and modules.
--cores pcores passes -jobs = the P-core count (hw.perflevel0.physicalcpu), so the same chip can be compared
P-cores only against all cores.

Output: one JSON receipt (--out, default .build/swift-build-profile/<host>-<chip>.json) plus a markdown row per mode
for the per-chip table that job routing reads. `--table A.json B.json ...` joins receipts into that table.

macOS only (xcodebuild). Run it on a fleet Mac through cmux-ci, never on air-blue, cosmic-gray, cmux34 or cmux16.
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
COMPILE = ROOT / "scripts/cmux-next/check-release-compile.sh"
DEFAULT_EDIT = "Sources/ContentView.swift"
FORBIDDEN_HOSTS = {"air-blue", "cosmic-gray", "cmux34", "cmux16"}

# xcodebuild -showBuildTimingSummary / plain log lines.
COMPILE_RE = re.compile(r"^(?:SwiftCompile|CompileSwift) \S+ \S+ (?P<file>\S+\.swift)", re.M)
MODULE_RE = re.compile(r"^(?:SwiftEmitModule|EmitSwiftModule|SwiftDriver(?: Compilation)?) \S+ \S+ (?P<module>\S+)", re.M)
# -debug-time-function-bodies: "12.34ms\t/path/File.swift:10:5\tinstance method foo()"
BODY_RE = re.compile(r"^(?P<ms>\d+(?:\.\d+)?)ms\t(?P<loc>[^\t]+\.swift:\d+:\d+)\t(?P<what>.+)$", re.M)
EXPR_RE = re.compile(r"(?P<loc>[^\s:]+\.swift:\d+:\d+): warning: expression took (?P<ms>\d+(?:\.\d+)?)ms to type-check")


def sysctl(name: str) -> str:
    try:
        return subprocess.check_output(["sysctl", "-n", name], text=True, stderr=subprocess.DEVNULL).strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def chip() -> dict[str, object]:
    return {
        "host": platform.node().split(".")[0],
        "chip": sysctl("machdep.cpu.brand_string") or platform.processor(),
        "pcores": int(sysctl("hw.perflevel0.physicalcpu") or 0),
        "ecores": int(sysctl("hw.perflevel1.physicalcpu") or 0),
        "memory_gb": round(int(sysctl("hw.memsize") or 0) / 2**30),
        "xcode": (subprocess.run(["xcodebuild", "-version"], capture_output=True, text=True).stdout.split("\n") or [""])[0],
    }


def pct(values: list[float], q: float) -> float:
    ordered = sorted(values)
    if not ordered:
        return 0.0
    index = min(len(ordered) - 1, max(0, round(q * (len(ordered) - 1))))
    return round(ordered[index], 2)


def build(derived: Path, env: dict[str, str], log: Path) -> tuple[float, str]:
    start = time.monotonic()
    with log.open("w") as out:
        code = subprocess.run(["bash", str(COMPILE), *env.pop("_ARGS", "").split(), str(derived)],
                              cwd=ROOT, env=env, stdout=out, stderr=subprocess.STDOUT).returncode
    seconds = time.monotonic() - start
    if code != 0:
        sys.exit(f"swift-build-profile: build failed (exit {code}); log {log}")
    return seconds, log.read_text(errors="replace")


def fan_out(text: str) -> dict[str, int]:
    return {"swift_files": len(set(COMPILE_RE.findall(text))), "modules": len(set(MODULE_RE.findall(text)))}


def slowest(texts: list[str], top: int) -> dict[str, list[dict[str, object]]]:
    bodies: dict[tuple[str, str], float] = {}
    exprs: dict[str, float] = {}
    for text in texts:
        for m in BODY_RE.finditer(text):
            key = (m["loc"].replace(str(ROOT) + "/", ""), m["what"].strip())
            bodies[key] = max(bodies.get(key, 0.0), float(m["ms"]))
        for m in EXPR_RE.finditer(text):
            loc = m["loc"].replace(str(ROOT) + "/", "")
            exprs[loc] = max(exprs.get(loc, 0.0), float(m["ms"]))
    by_file: dict[str, float] = {}
    for (loc, _), ms in bodies.items():
        f = loc.rsplit(":", 2)[0]
        by_file[f] = by_file.get(f, 0.0) + ms
    rank = lambda d: sorted(d.items(), key=lambda kv: -kv[1])[:top]
    return {
        "bodies": [{"loc": k[0], "what": k[1], "ms": v} for k, v in rank(bodies)],
        "expressions": [{"loc": k, "ms": v} for k, v in rank(exprs)],
        "files": [{"file": k, "ms": round(v, 1)} for k, v in rank(by_file)],
    }


def run(args: argparse.Namespace) -> dict[str, object]:
    info = chip()
    if info["host"] in FORBIDDEN_HOSTS:
        sys.exit(f"swift-build-profile: {info['host']} is not a build host (Leo's Macs, cmux34, cmux16); use a fleet Mac")
    base_env = dict(os.environ)
    flags = ""
    if args.cores == "pcores" and info["pcores"]:
        base_env["CMUX_XCODEBUILD_JOBS"] = str(info["pcores"])
    if args.function_timings:
        flags = "--function-timings"
    work = Path(tempfile.mkdtemp(prefix="swift-build-profile-"))
    modes: dict[str, dict[str, object]] = {}
    keep_texts: list[str] = []
    for mode in args.modes:
        seconds: list[float] = []
        fan: list[dict[str, int]] = []
        kept = work / "dd-kept"
        if mode in ("warm", "one-edit") and not kept.exists():
            build(kept, {**base_env, "_ARGS": flags}, work / "prime.log")
        for i in range(args.runs):
            env = {**base_env, "_ARGS": flags}
            if mode == "cold":
                derived = work / f"dd-cold-{i}"
            else:
                derived = kept
                if mode == "one-edit":
                    os.utime(ROOT / args.edit_file)
            s, text = build(derived, env, work / f"{mode}-{i}.log")
            seconds.append(s)
            fan.append(fan_out(text))
            if args.function_timings and mode == "cold" and i == 0:
                keep_texts.append(text)
            if mode == "cold":
                shutil.rmtree(derived, ignore_errors=True)  # the run's own fresh DerivedData, made just above
        modes[mode] = {
            "n": len(seconds), "seconds": [round(s, 2) for s in seconds],
            "p50": pct(seconds, 0.5), "p95": pct(seconds, 0.95),
            "mean": round(statistics.fmean(seconds), 2),
            "fan_out": fan[-1] if fan else {},
        }
    receipt: dict[str, object] = {
        "schema": "swift-build-profile/v1", "rev": subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT,
                                                                   capture_output=True, text=True).stdout.strip(),
        "cores": args.cores, "edit_file": args.edit_file, **info, "modes": modes,
    }
    if keep_texts:
        receipt["slowest"] = slowest(keep_texts, args.top)
    return receipt


def table(paths: list[Path]) -> str:
    rows = ["| host | chip | P/E cores | cores used | mode | n | p50 s | p95 s | files rebuilt | modules |",
            "|---|---|---|---|---|---|---|---|---|---|"]
    for p in paths:
        r = json.loads(p.read_text())
        for mode, m in r["modes"].items():
            fo = m.get("fan_out", {})
            rows.append(f"| {r['host']} | {r['chip']} | {r['pcores']}/{r['ecores']} | {r['cores']} | {mode} | {m['n']} "
                        f"| {m['p50']} | {m['p95']} | {fo.get('swift_files', '')} | {fo.get('modules', '')} |")
    return "\n".join(rows)


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--runs", type=int, default=8)
    ap.add_argument("--modes", nargs="+", default=["cold", "warm", "one-edit"], choices=["cold", "warm", "one-edit"])
    ap.add_argument("--cores", choices=["all", "pcores"], default="all")
    ap.add_argument("--edit-file", default=DEFAULT_EDIT)
    ap.add_argument("--function-timings", action="store_true")
    ap.add_argument("--top", type=int, default=25)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--table", nargs="+", type=Path, help="join receipts into the per-chip markdown table and exit")
    args = ap.parse_args(argv)
    if args.table:
        print(table(args.table))
        return 0
    if args.runs < 1:
        ap.error("--runs must be at least 1")
    receipt = run(args)
    out = args.out or ROOT / ".build/swift-build-profile" / f"{receipt['host']}-{args.cores}.json"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(receipt, indent=2) + "\n")
    print(table([out]))
    print(f"receipt: {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
