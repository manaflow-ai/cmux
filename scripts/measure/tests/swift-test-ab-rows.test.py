#!/usr/bin/env python3
"""scripts/measure/swift-test-ab.sh: a dashed prefix parses, and a test printing one line per size keeps each size's keys.

HomeChiefNamePassCostTests (cmux#62105) prints `HOME-SIDEBAR-PASS-COST n=50 us=.. ffi=..` for n = 50, 200 and 1000: the
old prefix check refused the dash, and the parser folded the three lines into one row, so only n=1000 survived.
"""
import os
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/measure/swift-test-ab.sh"
SHA_A, SHA_B = "a" * 40, "b" * 40


def parse_only(prefix):
    env = dict(os.environ, SWIFT_AB_PARSE_ONLY="1")
    args = [f"base={SHA_A}", f"head={SHA_B}", "package=Packages/macOS/CmuxNext", "filter=HomeChiefNamePassCostTests",
            f"prefix={prefix}"]
    return subprocess.run(["bash", str(SCRIPT), *args], env=env, capture_output=True, text=True, cwd=ROOT)


def parser_source():
    text = SCRIPT.read_text()
    match = re.search(r"<<'PY'\n(.*?)\nPY\n", text, re.S)
    assert match, "swift-test-ab.sh has no embedded parser"
    return match.group(1)


def run_parser(logs, rounds, prefix):
    with tempfile.TemporaryDirectory() as out:
        for name, body in logs.items():
            pathlib.Path(out, name).write_text(body)
        result = subprocess.run([sys.executable, "-I", "-", out, str(rounds), prefix], input=parser_source(),
                                capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    return {line.split()[2]: line for line in result.stdout.splitlines() if line.startswith("SWIFT-AB key ")}


def main():
    ok = parse_only("HOME-SIDEBAR-PASS-COST")
    assert ok.returncode == 0 and "prefix=HOME-SIDEBAR-PASS-COST" in ok.stdout, ok.stdout + ok.stderr
    assert parse_only("home").returncode == 2, "a lower-case prefix is still refused"
    assert parse_only("HOME;rm").returncode == 2, "a shell character is still refused"

    def log(us50, us1000):
        return (f"noise\nHOME-SIDEBAR-PASS-COST n=50 us={us50} ffi=0.0\n"
                f"HOME-SIDEBAR-PASS-COST n=1000 us={us1000} ffi=0.0\n")
    keys = run_parser({"base-1.log": log(100, 2000), "head-1.log": log(2, 3)}, 1, "HOME-SIDEBAR-PASS-COST")
    assert set(keys) == {"us@n=50", "ffi@n=50", "us@n=1000", "ffi@n=1000"}, sorted(keys)
    assert "base_p50 100.000" in keys["us@n=50"] and "head_p50 2.000" in keys["us@n=50"], keys["us@n=50"]
    assert "base_p50 2000.000" in keys["us@n=1000"] and "ratio_p50 0.0015" in keys["us@n=1000"], keys["us@n=1000"]

    # One line per run: keys stay unlabelled, as before.
    one = run_parser({"base-1.log": "MACSCREEN_PERF ms=10 p95=20\n", "head-1.log": "MACSCREEN_PERF ms=5 p95=10\n"}, 1,
                     "MACSCREEN_PERF")
    assert set(one) == {"ms", "p95"} and "ratio_p50 0.5000" in one["ms"], one
    print("swift-test-ab-rows: ok")


if __name__ == "__main__":
    main()
