#!/usr/bin/env python3
"""Compare the App portion of the live daemon tests in a prepared macOS checkout.

Run once per arm, using fresh paths outside the checkout, then compare the JSON receipts.
  python3 scripts/cmux-next/compare-daemon-app.py control /tmp/app-control
  python3 scripts/cmux-next/compare-daemon-app.py subset /tmp/app-subset
  python3 scripts/cmux-next/compare-daemon-app.py compare /tmp/app-control /tmp/app-subset
The same-tree binary, GUI session and web assets must already be ready. No CI result is written.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "Packages/macOS/CmuxNext"
TOOLS = ROOT / "scripts/cmux-next"
PRODUCT = {"control": "CmuxNextAppTests", "subset": "CmuxNextDaemonAppTests"}
SWITCH = "CMUX_DAEMON_APP_SUBSET"


def check(ok, message):
    if not ok:
        raise ValueError(message)


def selection():
    workflow = (ROOT / ".github/workflows/cmux-next.yml").read_text()
    lines = re.findall(r"--test-product CmuxNextAppTests --filter '([\w|]+)'", workflow)
    check(len(lines) == 1, "expected one App filter")
    return lines[0]


def inventory(folder, suites, selected):
    """Read the simple @Test forms used by these suites, including extensions in other files."""
    methods, cases, found = {}, [], set()
    for path in folder.rglob("*.swift"):
        source = path.read_text()
        owners = re.findall(r"^(?:struct|extension|final class) (\w+)\b", source, re.M)
        hits = set(owners).intersection(suites)
        if not hits:
            continue
        check(len(hits) == 1 and path.relative_to(folder).as_posix() in selected, f"missing source {path.name}")
        suite = hits.pop()
        found.add(suite)
        tests = re.findall(r"@Test(?:\(arguments: (\[[^\n]+\])\))?\s+func (\w+)\(([^)]*)\)", source)
        check(len(tests) == len(re.findall(r"@Test\b", source)), f"unparsed tests in {path.name}")
        for args, name, param in tests:
            labels = param.split(":")[0].split()
            check(bool(args) == bool(param) and "," not in param, f"unsupported signature {name}")
            method = name + "(" + (labels[0] + ":" if param else "") + ")"
            check(method not in methods, f"ambiguous method {method}")
            methods[method] = suite
            if args:
                for arg in json.loads(args):
                    cases.append([suite + "/" + method, json.dumps(arg, ensure_ascii=False)])
    check(set(methods.values()) == found == set(suites), "suite missing")
    return {"methods": methods, "cases": sorted(cases)}


def verify(events, expected, product):
    """Swift Testing v0. Keep stable identities and outcomes, never raw diagnostics."""
    methods = expected["methods"]
    names = sorted(set(methods.values())) + [s + "/" + f for f, s in methods.items()]
    starts, finishes, cases, done, issues, runs = [], {}, [], [], [], []
    for line in events:
        item = json.loads(line)
        check(item["version"] == 0, "unexpected event format")
        if item["kind"] == "test":
            continue
        event = item["payload"]
        kind = event["kind"]
        if kind in ("runStarted", "runEnded"):
            runs.append(kind)
            if kind == "runEnded":
                check(event["messages"][0]["symbol"] in ("pass", "passWithKnownIssue"), "run failed")
            continue
        raw = event["testID"]
        check(raw.startswith(product + "."), "wrong test product")
        name = "/".join(raw[len(product)+1:].split("/")[:2])
        if kind == "testStarted":
            starts.append(name)
        elif kind == "testEnded":
            verdict = event["messages"][0]["symbol"]
            check(name not in finishes and verdict in ("pass", "passWithKnownIssue"), name)
            finishes[name] = verdict
        elif kind in ("testCaseStarted", "testCaseEnded"):
            dest = cases if kind == "testCaseStarted" else done
            dest.append([name, event["_testCase"]["displayName"]])
        elif kind == "issueRecorded":
            issue = event["issue"]
            check(issue["isKnown"], "unexpected issue")
            loc = issue["sourceLocation"]
            issues.append([name, event.get("_testCase", {}).get("displayName", ""),
                           Path(loc["fileID"]).name, loc["line"], loc["column"]])
        else:
            raise ValueError(f"unexpected test event {kind}")
    check(runs == ["runStarted", "runEnded"], "incomplete or repeated run")
    check(sorted(starts) == sorted(names) == sorted(finishes), "test inventory differs")
    check(sorted(cases) == sorted(done) == expected["cases"], "parameterized cases differ")
    check(bool(issues) == ("passWithKnownIssue" in finishes.values()), "incomplete issue inventory")
    return {"verdicts": finishes, "issues": sorted(issues)}


def graph(env):
    data = json.loads(subprocess.check_output(["swift", "package", "dump-package"], cwd=PKG, env=env))
    return {t["name"]: t for t in data["targets"]}


def check_graph(full, small):
    full = dict(full)
    small = dict(small)
    old = full.pop(PRODUCT["control"])
    new = dict(small.pop(PRODUCT["subset"]))
    paths = new.pop("sources")
    folder = PKG / new.pop("path")
    check(folder == PKG / "Tests/CmuxNextAppTests" and not old["exclude"], "unexpected paths")
    actual = [p.relative_to(folder) for p in folder.rglob("*.swift")]
    check(sorted(paths) == sorted(str(p) for p in actual if p.parts[0] not in new["exclude"]),
          "unexpected compile source partition")
    new.update(name=old["name"], exclude=[])
    check(new == old and full == small, "target graph changed")
    return paths


def audit():
    env = dict(os.environ, SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH="6", CMUX_NEXT_TEST_HANG_SECONDS="900")
    env.pop(SWITCH, None)
    check(env.get("CMUX_SWIFTPM_TARGET_LINUX") != "1", "requires the Apple package graph")
    opt = dict(env, CMUX_DAEMON_APP_SUBSET="1")
    default = graph(env)
    selected = check_graph(default, graph(opt))
    pattern = selection()
    expected = inventory(PKG / "Tests/CmuxNextAppTests", pattern.split("|"), selected)
    return {"inventory": expected, "selection": selected, "filter": pattern}, env, opt


def run(arm, out):
    check(sys.platform == "darwin" and not out.is_relative_to(ROOT), "use a fresh external path on macOS")
    check(os.getenv("CMUX_NEXT_FOLD_GENERATED") != "true", "use the full workflow for generated checks")
    head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    check(not subprocess.check_output(["git", "status", "--porcelain", "--untracked-files=normal"], cwd=ROOT),
          "use a clean checkout")
    inputs, env, opt = audit()
    expected, pattern = inputs["inventory"], inputs["filter"]
    binary = Path(subprocess.check_output([TOOLS / "pin-cmux-tui.sh", "path", "--tree"], cwd=ROOT, text=True).strip())
    check(binary.is_absolute() and binary.is_file() and os.access(binary, os.X_OK), "missing same-tree cmux-tui")
    env = opt if arm == "subset" else env
    env["CMUX_NEXT_TUI_TREE_PATH"] = str(binary)
    inputs.update({
        "head": head, "binary": hashlib.sha256(binary.read_bytes()).hexdigest(),
        "swift": subprocess.check_output(["swift", "--version"], text=True),
        "xcode": subprocess.check_output(["xcodebuild", "-version"], text=True),
    })
    out.mkdir(mode=0o700)
    row = {"arm": arm, "inputs": inputs, "product": PRODUCT[arm]}

    def record(phase):
        row["phase"] = phase
        (out / "receipt.json").write_text(json.dumps(row, indent=2, sort_keys=True) + "\n")

    started = time.monotonic()

    def execute(phase, args, cwd=PKG, limit=3600):
        record(phase)
        before = time.monotonic()
        remaining = min(limit, 3600 - (before - started))
        check(remaining > 0, "comparison time limit reached")
        with subprocess.Popen(args, cwd=cwd, env=env, start_new_session=True) as child:
            try:
                row["exit"] = child.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                os.killpg(child.pid, signal.SIGKILL)
                row["exit"] = 124
            row[phase + "_seconds"] = time.monotonic() - before
            if row["exit"]:
                record(phase + "_failed")
                raise SystemExit(row["exit"])

    scratch = ["--scratch-path", str(out / "build")]
    execute("build", ["swift", "build", *scratch, "--product", PRODUCT[arm]])
    record("preparing")
    env["CMUX_SWIFT_BIN_PATH"] = subprocess.check_output(
        ["swift", "build", *scratch, "--show-bin-path"], cwd=PKG, env=env, text=True, timeout=60).strip()
    execute("catalogs", [TOOLS / "compile-string-catalogs.sh"])
    execute("capabilities", [TOOLS / "check-daemon-capabilities.sh", "--binary", binary], cwd=ROOT, limit=120)
    events = out / "events.jsonl"
    execute("test", [TOOLS / "swift-test-with-hang-sampler.sh", *scratch, "--skip-build",
                     "--test-product", PRODUCT[arm], "--filter", pattern,
                     "--event-stream-version", "0", "--event-stream-output-path", str(events)], limit=1200)
    record("validating")
    check(hashlib.sha256(binary.read_bytes()).hexdigest() == inputs["binary"], "same-tree binary changed")
    with events.open() as stream:
        row["verdict"] = verify(stream, expected, PRODUCT[arm])
    record("complete")
    return 0


def compare(control, subset):
    check(control["inputs"] == subset["inputs"], "different inputs")
    for arm, r in (("control", control), ("subset", subset)):
        check(r["arm"] == arm and r["product"] == PRODUCT[arm], "wrong arm")
        check(r["phase"] == "complete" and r["exit"] == 0 and r["verdict"]["verdicts"], "red or partial run")
    check(control["verdict"] == subset["verdict"], "issue drift")
    return [(r["build_seconds"], r["test_seconds"]) for r in (control, subset)]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["control", "subset", "compare", "audit"])
    parser.add_argument("output", type=Path, nargs="?")
    parser.add_argument("second", type=Path, nargs="?")
    a = parser.parse_args()
    if a.action == "audit":
        print(json.dumps(audit()[0], indent=2, sort_keys=True))
    elif not a.output:
        parser.error("output directory required")
    elif a.action == "compare":
        if not a.second:
            parser.error("compare needs both output directories")
        print("(Build, test) seconds for control and subset", compare(*(
            json.loads((p / "receipt.json").read_text()) for p in (a.output, a.second))))
    else:
        sys.exit(run(a.action, a.output.resolve()))
