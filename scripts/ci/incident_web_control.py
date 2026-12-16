#!/usr/bin/env python3
"""Execute a pinned Webviews incident control in a prepared disposable checkout.

This is an opt-in, two-process historical detector replay, separate from the
current detector/CI audit. It does not fetch, install dependencies or dispatch
jobs. The caller prepares an isolated checkout of the receipt's control revision.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
INCIDENTS = ("composer-clear-compiled", "transcript-duplicate-worked-row")
LOCK = "webviews/bun.lock"
MAX_REPORT = 2 * 1024 * 1024


def blob(data: bytes) -> str:
    return hashlib.sha1(f"blob {len(data)}\0".encode("ascii") + data,
                        usedforsecurity=False).hexdigest()


def git(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", str(root), *args], text=True,
                                   stderr=subprocess.PIPE, timeout=30)


def safe_file(root: Path, path: str) -> Path:
    p = root / path
    if Path(path).is_absolute() or ".." in Path(path).parts or p.resolve() != p or not p.is_file():
        raise ValueError(f"expected a regular checkout file: {path}")
    return p


def inspect_report(report: Path, names: list[str], returncode: int, red: bool) -> dict:
    """Require the full named inventory and assertion failures, not just exit 1."""
    if not report.is_file() or report.stat().st_size > MAX_REPORT:
        return {"status": "inconclusive", "reason": "missing or oversized JUnit report"}
    try:
        data = report.read_bytes()
        text = data.decode("utf-8")
        if re.search(r"<!(?:DOCTYPE|ENTITY)\b", text, re.IGNORECASE):
            raise ValueError("unexpected XML declaration")
        tree = ET.fromstring(text)
        if tree.tag not in ("testsuites", "testsuite"):
            raise ValueError("unexpected JUnit root")
        cases = list(tree.iter("testcase"))
        actual = [case.get("name") for case in cases]
        if len(actual) != len(names) or set(actual) != set(names):
            raise ValueError("missing, duplicate or unexpected test case")
        # Suite-level errors/skips cannot be mistaken for clean per-test results.
        for parent in tree.iter():
            if parent.tag != "testcase" and any(c.tag in ("failure", "error", "skipped") for c in parent):
                raise ValueError("suite-level problem")
        results = {}
        for case in cases:
            problems = [c for c in case if c.tag in ("failure", "error", "skipped")]
            if not problems:
                status = "pass"
            elif len(problems) == 1 and problems[0].tag == "failure" and problems[0].get("type") == "AssertionError":
                status = "assertion_failure"
            else:
                status = "other_failure_or_skip"
            results[case.get("name")] = status
    except (OSError, UnicodeError, ET.ParseError, ValueError) as exc:
        return {"status": "inconclusive", "reason": str(exc)}
    expected = "assertion_failure" if red else "pass"
    matched = returncode == (1 if red else 0) and all(v == expected for v in results.values())
    survived = red and returncode == 0 and all(v == "pass" for v in results.values())
    return {"status": "matched" if matched else "survived" if survived else "inconclusive",
            "returncode": returncode, "tests": results, "report_sha256": hashlib.sha256(data).hexdigest()}


def run_control(checkout: Path, receipt: dict, bun: str, version: str, execute, timeout: int) -> dict:
    checkout = checkout.resolve()
    history, detector, control = receipt["history"], receipt["detector"], receipt["negative_control"]
    revision = control["revision"]
    if checkout == ROOT or Path(git(checkout, "rev-parse", "--show-toplevel").strip()).resolve() != checkout:
        raise ValueError("supply a separate disposable checkout root")
    if git(checkout, "rev-parse", "HEAD").strip() != revision or git(checkout, "status", "--porcelain=v1"):
        raise ValueError("checkout must be clean and at the exact control revision")
    deps = checkout / "webviews/node_modules"
    if not deps.is_dir() or deps.is_symlink():
        raise ValueError("prepare independent Webviews dependencies before replay")
    source = safe_file(checkout, control["path"])
    test = safe_file(checkout, detector["path"])
    lock = safe_file(checkout, LOCK)
    original = source.read_bytes()
    source_blob, test_blob, lock_blob = blob(original), blob(test.read_bytes()), blob(lock.read_bytes())
    for path, actual, expected in (
        (control["path"], source_blob, history["control_source_blob"]),
        (detector["path"], test_blob, history["control_detector_blob"]),
        (LOCK, lock_blob, lock_blob),
    ):
        if actual != expected or git(checkout, "rev-parse", f"{revision}:{path}").strip() != actual:
            raise ValueError(f"checkout byte identity mismatch: {path}")
    anchor, replacement = control["from"].encode(), control["to"].encode()
    if not anchor or anchor == replacement or original.count(anchor) != 1:
        raise ValueError("control anchor missing or ambiguous")
    mutated = original.replace(anchor, replacement, 1)
    rows = {}
    result = {"incident": receipt["id"], "control_revision": revision, "detector_blob": test_blob,
              "good_source_blob": source_blob, "mutated_source_blob": blob(mutated),
              "lock_blob": lock_blob, "bun_version": version, "legs": rows}

    def check_tree(expected: bytes, dirty: bool) -> None:
        if (git(checkout, "rev-parse", "HEAD").strip() != revision
                or safe_file(checkout, control["path"]).read_bytes() != expected
                or blob(safe_file(checkout, detector["path"]).read_bytes()) != test_blob
                or blob(safe_file(checkout, LOCK).read_bytes()) != lock_blob):
            raise ValueError("checkout, source, detector or lock changed during replay")
        status = git(checkout, "status", "--porcelain=v1").splitlines()
        if status != ([" M " + control["path"]] if dirty else []):
            raise ValueError("unexpected worktree changes during replay")

    def leg(side: str, directory: Path) -> None:
        report = directory / (side + ".xml")
        command = [bun, *detector["command"][1:], "--reporter=junit", "--reporter-outfile=" + str(report)]
        try:
            ran = execute(command, cwd=checkout / detector["cwd"], timeout=timeout,
                          capture_output=True, text=True, stdin=subprocess.DEVNULL)
            rows[side] = inspect_report(report, detector["red_tests"], ran.returncode, side == "red")
        except (OSError, subprocess.TimeoutExpired) as exc:
            rows[side] = {"status": "inconclusive", "reason": type(exc).__name__}

    with tempfile.TemporaryDirectory(prefix="incident-web-control-") as directory:
        try:
            source.write_bytes(mutated)
            check_tree(mutated, True)
            leg("red", Path(directory))
            check_tree(mutated, True)
        finally:
            # Never follow a replaced symlink out of the disposable checkout.
            safe_file(checkout, control["path"]).write_bytes(original)
        check_tree(original, False)
        leg("green", Path(directory))
        check_tree(original, False)
    matched = rows["red"]["status"] == rows["green"]["status"] == "matched"
    survived = rows["red"]["status"] == "survived" and rows["green"]["status"] == "matched"
    return {**result, "status": "verified_historical_control" if matched else "oracle_mismatch" if survived else "inconclusive",
            "source_restored": True,
            "limitations": "Pinned historical detector and single mutation; dependency bytes, current detector and CI reachability are separate evidence."}


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--incident", choices=INCIDENTS, required=True)
    parser.add_argument("--disposable-checkout", type=Path, required=True)
    parser.add_argument("--timeout", type=int, default=120)
    args = parser.parse_args(argv)
    if not 1 <= args.timeout <= 600:
        parser.error("timeout must be between 1 and 600 seconds")
    try:
        from ci_process_tree import run_bounded
        from incident_receipt_replay import validate
        receipt = json.loads((ROOT / "scripts/ci/incident-receipts" / (args.incident + ".json")).read_text())
        validate(receipt)
        bun = shutil.which("bun")
        if bun is None:
            raise ValueError("Bun is required in the approved test environment")
        version = subprocess.check_output([bun, "--version"], text=True, timeout=10).strip()
        report = run_control(args.disposable_checkout, receipt, bun, version, run_bounded, args.timeout)
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as exc:
        print(json.dumps({"status": "inconclusive", "reason": str(exc)}))
        return 2
    print(json.dumps(report, indent=2))
    return {"verified_historical_control": 0, "oracle_mismatch": 1, "inconclusive": 2}[report["status"]]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
