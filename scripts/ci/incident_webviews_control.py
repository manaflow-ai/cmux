#!/usr/bin/env python3
"""Replay a pinned Webviews negative control in a prepared disposable checkout.

No checkout creation, installation, fetch, app launch or merge-policy change.
Run only in an approved isolated test environment with its own dependencies.
The historical control uses the detector-introduction tree, not today's detector.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[2]
INCIDENTS = ("composer-clear-compiled", "transcript-duplicate-worked-row")
LOCK = "webviews/bun.lock"
MAX_REPORT = 1024 * 1024


def git(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", str(root), *args], text=True,
                                   stderr=subprocess.PIPE, timeout=15).rstrip("\n")


def local_file(root: Path, relative: str) -> Path:
    path = root / relative
    if path.resolve() != path or not path.is_file() or root not in path.parents:
        raise ValueError("expected a regular, checkout-local file")
    return path


def blob(data: bytes) -> str:
    digest = hashlib.sha1(usedforsecurity=False)
    digest.update(f"blob {len(data)}\0".encode("ascii"))
    digest.update(data)
    return digest.hexdigest()


def replace_source(root: Path, relative: str, data: bytes) -> None:
    """Replace only this checkout's regular file, without modifying hardlinked bytes."""
    path = local_file(root, relative)
    mode = stat.S_IMODE(path.stat().st_mode)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        scratch = Path(stream.name)
        try:
            stream.write(data)
            stream.close()
            scratch.chmod(mode)
            scratch.replace(path)
        finally:
            scratch.unlink(missing_ok=True)


def report_file_matches(value: str | None, cwd: Path, expected: Path) -> bool:
    if not value:
        return False
    path = Path(value)
    if not path.is_absolute() and path.parts[:1] == ("webviews",):
        path = cwd.parent / path
    else:
        path = cwd / path
    return path.resolve() == expected


def judge_junit(data: bytes, code: int, detector: dict, cwd: Path, red: bool) -> dict:
    """Single-file, named-test oracle for the two pinned top-level test suites."""
    if len(data) > MAX_REPORT or re.search(rb"<!(?:DOCTYPE|ENTITY)", data, re.I):
        return {"matched": False, "reason": "unsafe_or_oversize_report"}
    try:
        root = ET.fromstring(data)
    except ET.ParseError:
        return {"matched": False, "reason": "invalid_report"}
    suites = [root] if root.tag == "testsuite" else list(root.findall("testsuite"))
    if root.tag not in ("testsuite", "testsuites") or len(suites) != 1:
        return {"matched": False, "reason": "wrong_suite_count"}
    suite = suites[0]
    expected_file = cwd.parent / detector["path"]
    if not report_file_matches(suite.get("file") or suite.get("name"), cwd, expected_file):
        return {"matched": False, "reason": "wrong_suite_file"}
    if suite.findall("testsuite") or len(list(root.iter("testcase"))) != len(suite.findall("testcase")):
        return {"matched": False, "reason": "unexpected_nested_cases"}
    cases = {}
    for case in suite.findall("testcase"):
        name = case.get("name", "")
        if not name or name in cases or (case.get("file") and not report_file_matches(case.get("file"), cwd, expected_file)):
            return {"matched": False, "reason": "ambiguous_case_identity"}
        failures = case.findall("failure")
        if case.findall("error") or case.findall("skipped") or len(failures) > 1:
            cases[name] = "inconclusive"
        elif failures:
            cases[name] = "assertion_failure" if failures[0].get("type") == "AssertionError" else "inconclusive"
        else:
            cases[name] = "pass"
    if any(node.tag in ("error", "failure", "skipped") for node in suite) or any(
        node.tag in ("error", "failure", "skipped") for node in root
    ):
        return {"matched": False, "reason": "suite_level_problem", "cases": cases}
    # Require exactly the recorded cases: no silent filter, skip, duplicate or unrelated failure.
    names = set(detector["red_tests"])
    matched = (set(cases) == names and len(cases) >= detector["minimum_tests"]
               and code == (1 if red else 0)
               and all(value == ("assertion_failure" if red else "pass") for value in cases.values()))
    return {"matched": matched, "reason": "matched" if matched else "named_case_or_exit_mismatch", "cases": cases}


def check_state(root: Path, receipt: dict, expected_source: str, lock_blob: str, *, mutated: bool) -> None:
    history, detector, control = receipt["history"], receipt["detector"], receipt["negative_control"]
    if git(root, "rev-parse", "HEAD") != control["revision"]:
        raise ValueError("checkout identity changed")
    expected_status = " M " + control["path"] if mutated else ""
    if git(root, "status", "--porcelain=v1", "--untracked-files=all") != expected_status:
        raise ValueError("checkout contains changes outside the requested control")
    for path, expected in ((control["path"], expected_source),
                           (detector["path"], history["control_detector_blob"]), (LOCK, lock_blob)):
        if blob(local_file(root, path).read_bytes()) != expected:
            raise ValueError("source, detector or lockfile identity differs")


def run_control(root: Path, receipt: dict, run_phase) -> dict:
    """Run green, red, restored green; preserve the control's exact source bytes."""
    root = root.resolve()
    history, detector, control = receipt["history"], receipt["detector"], receipt["negative_control"]
    if root == ROOT or Path(git(root, "rev-parse", "--show-toplevel")).resolve() != root:
        raise ValueError("supply a separate disposable checkout root")
    if subprocess.run(["git", "-C", str(root), "symbolic-ref", "-q", "HEAD"],
                      capture_output=True, timeout=15).returncode != 1:
        raise ValueError("the disposable checkout must have a detached HEAD")
    modules = root / "webviews/node_modules"
    if not modules.is_dir() or modules.resolve() != modules:
        raise ValueError("prepare independent Webviews dependencies first")
    lock_blob = git(root, "rev-parse", f"{control['revision']}:{LOCK}")
    source = local_file(root, control["path"])
    original = source.read_bytes()
    good = history["control_source_blob"]
    check_state(root, receipt, good, lock_blob, mutated=False)
    before, after = control["from"].encode(), control["to"].encode()
    if original.count(before) != 1:
        raise ValueError("control anchor absent or ambiguous")
    negative = original.replace(before, after, 1)
    bad = blob(negative)
    result = {"incident": receipt["id"], "detector_id": detector["id"],
              "control_revision": control["revision"], "control_detector_blob": history["control_detector_blob"],
              "lock_blob": lock_blob, "good_source_blob": good, "mutated_source_blob": bad, "phases": []}

    def phase(name: str, expected_source: str, red: bool) -> bool:
        check_state(root, receipt, expected_source, lock_blob, mutated=red)
        observed = run_phase(root, detector, red)
        result["phases"].append({"phase": name, "source_blob": expected_source, **observed})
        check_state(root, receipt, expected_source, lock_blob, mutated=red)
        return observed["matched"]

    if not phase("initial_green", good, False):
        return {**result, "status": "incomplete", "reason": "initial_green_failed"}
    try:
        try:
            replace_source(root, control["path"], negative)
            red_ok = phase("negative_control", bad, True)
        finally:
            replace_source(root, control["path"], original)
        restored_ok = phase("restored_green", good, False)
    except (ValueError, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        return {**result, "status": "incomplete", "reason": type(exc).__name__}
    return {**result, "status": "verified_negative_control" if red_ok and restored_ok else "incomplete"}


def bun_phase(root: Path, detector: dict, red: bool, bun: str, timeout: int) -> dict:
    from ci_process_tree import run_bounded

    cwd = root / "webviews"
    with tempfile.TemporaryDirectory(prefix="incident-webviews-") as tmp:
        work = Path(tmp)
        report = work / "junit.xml"
        env = {"PATH": os.environ.get("PATH", ""), "HOME": tmp, "TMPDIR": tmp,
               "CI": "1", "NO_COLOR": "1", "LANG": "C.UTF-8"}
        command = [bun, *detector["command"][1:], "--reporter=junit", f"--reporter-outfile={report}"]
        started = time.monotonic()
        try:
            # Output stays on the isolated runner; the receipt retains named results and hashes only.
            with (work / "console.log").open("wb") as log:
                proc = run_bounded(command, cwd=cwd, env=env, timeout=timeout, stdout=log,
                                   stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        except subprocess.TimeoutExpired:
            return {"matched": False, "reason": "timeout"}
        except OSError:
            return {"matched": False, "reason": "runner_unavailable"}
        if not report.is_file() or report.stat().st_size > MAX_REPORT:
            return {"matched": False, "reason": "missing_or_oversize_junit", "returncode": proc.returncode}
        data = report.read_bytes()
        return {**judge_junit(data, proc.returncode, detector, cwd, red), "returncode": proc.returncode,
                "elapsed_ms": round((time.monotonic() - started) * 1000), "junit_sha256": hashlib.sha256(data).hexdigest()}


def main(argv: list[str]) -> int:
    from incident_receipt_replay import validate

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--incident", choices=INCIDENTS, required=True)
    parser.add_argument("--checkout", type=Path, required=True, help="prepared disposable detached checkout")
    parser.add_argument("--timeout", type=int, default=120, metavar="SECONDS")
    args = parser.parse_args(argv)
    if not 1 <= args.timeout <= 600:
        parser.error("timeout must be between 1 and 600 seconds")
    try:
        receipt = json.loads((ROOT / "scripts/ci/incident-receipts" / (args.incident + ".json")).read_text())
        validate(receipt)
        bun = shutil.which("bun")
        if not bun:
            raise ValueError("Bun is unavailable")
        version = subprocess.check_output([bun, "--version"], text=True, timeout=5).strip()
        result = run_control(args.checkout, receipt,
                             lambda root, detector, red: bun_phase(root, detector, red, bun, args.timeout))
        result["bun_version"] = version
    except (ValueError, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        print(json.dumps({"incident": args.incident, "status": "incomplete", "reason": str(exc)}))
        return 2
    print(json.dumps(result, indent=2))
    return 0 if result["status"] == "verified_negative_control" else 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
