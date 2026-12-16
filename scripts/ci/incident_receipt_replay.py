#!/usr/bin/env python3
"""Advisory incident replay against the current affected-test planner.

Run from a clean checkout:
  python3 scripts/ci/incident_receipt_replay.py [--historical] [--observation FILE]

The pilot covers Python linux-guard and ordinary Webviews Bun detectors.
Route selection, historical
red/green reproduction and observed CI execution are separate evidence. This
does not dispatch jobs, fetch revisions, or change merge policy. An observation
is a caller-supplied receipt from an inspected CI log, not an API attestation.
Exit 1: known gap; 2: incomplete evidence; 0: complete supplied receipt.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DEFAULT_RECEIPT = ROOT / "scripts/ci/incident-receipts/reload-relink-output.json"
RELOAD_TEST = "tests/test_reload_relink_keeps_output.py"
RELOAD_SOURCE = "scripts/reload.sh"
SHA = re.compile(r"[0-9a-f]{40}")
TEST_PATH = re.compile(r"tests/test_[a-zA-Z0-9_-]+\.py")
WEB_TEST_PATH = re.compile(r"webviews/(?:src|test)/[A-Za-z0-9._/-]+\.test\.(?:ts|tsx|js|jsx|mjs)")


def validate(receipt: dict) -> None:
    if receipt["version"] != 1:
        raise ValueError("unsupported receipt version")
    history, detector = receipt["history"], receipt["detector"]
    for key in ("culprit", "bad", "good", "bad_source_blob", "good_source_blob"):
        if not SHA.fullmatch(history[key]):
            raise ValueError(f"expected full Git identity: {key}")
    if history["bad"] == history["good"]:
        raise ValueError("bad and good revisions must differ")
    if detector["kind"] == "python" and detector["lane"] == "linux-guard":
        if not TEST_PATH.fullmatch(detector["path"]):
            raise ValueError("expected a tests/test_*.py detector")
        if detector["command"] != ["python3", detector["path"]]:
            raise ValueError("unexpected Python reproduction command")
        if not re.fullmatch(r"test_\w+", detector["red_test"]):
            raise ValueError("missing historical failure oracle")
    elif detector["kind"] == "web" and detector["lane"] == "webviews-bun":
        path = detector["path"]
        if not WEB_TEST_PATH.fullmatch(path) or ".." in Path(path).parts:
            raise ValueError("expected a Webviews test file")
        if detector["cwd"] != "webviews" or detector["command"] != ["bun", "test", "./" + path[len("webviews/"):]]:
            raise ValueError("unexpected Webviews reproduction command")
        if (not isinstance(detector["red_tests"], list) or not detector["red_tests"]
                or any(not isinstance(name, str) or not name.strip() for name in detector["red_tests"])
                or len(set(detector["red_tests"])) != len(detector["red_tests"])):
            raise ValueError("missing or duplicate Webviews failure oracles")
        control = receipt["negative_control"]
        for key in ("detector_revision", "control_source_blob", "control_detector_blob"):
            if not SHA.fullmatch(history[key]):
                raise ValueError(f"expected full control identity: {key}")
        if (control["kind"] != "single_text_replacement" or control["revision"] != history["detector_revision"]
                or control["path"] != history["source_path"] or control["path"] not in receipt["trigger_paths"]
                or not control["path"].startswith("webviews/src/") or not control["from"]
                or not isinstance(control["from"], str) or not isinstance(control["to"], str)
                or control["from"] == control["to"]):
            raise ValueError("invalid pinned Webviews negative control")
    else:
        raise ValueError("unsupported detector kind or lane")
    if not SHA.fullmatch(detector["recorded_blob"]):
        raise ValueError("expected full detector blob identity")
    if not receipt["id"] or not detector["id"] or not receipt["invariant"]:
        raise ValueError("missing identity or invariant")
    if not receipt["trigger_paths"] or any(
        not p or Path(p).is_absolute() or ".." in Path(p).parts
        for p in receipt["trigger_paths"]
    ):
        raise ValueError("expected repository-relative trigger paths")
    minimum = detector["minimum_tests"]
    if type(minimum) is not int or minimum < 1:
        raise ValueError("expected positive test count")
    if detector["kind"] == "web" and minimum < len(detector["red_tests"]):
        raise ValueError("test count cannot be smaller than the named failure oracles")


def route_status(detector: dict, present: bool, lanes: dict,
                 plan: dict | None, selected: dict | None) -> str:
    path = detector["path"]
    if not present:
        return "missing_detector"
    if path not in lanes:
        return "unregistered"
    if lanes[path] != detector["lane"]:
        return "wrong_lane"
    if plan is None or selected is None:
        return "unknown"
    kind = detector["kind"]
    key = path[len("webviews/"):] if kind == "web" else path
    if any(row["what"] in (path, key) for row in plan["not_run"]):
        return "not_selected"
    # A broad plan is not evidence by itself. Require an actual lane unit;
    # a wildcard counts only after checking the detector's lane inventory.
    chosen = selected.get(kind, set())
    if key in chosen or "*" in chosen:
        return "selected"
    return "not_selected"


def execution_status(detector: dict, head: str, blob: str | None,
                     observation: dict | None) -> str:
    if observation is None:
        return "unobserved"
    if observation.get("detector_id") != detector["id"]:
        return "wrong_detector"
    if observation.get("head") != head:
        return "wrong_head"
    if observation.get("lane") != detector["lane"]:
        return "wrong_lane"
    url = observation.get("url", "")
    if not re.fullmatch(
        r"https://github\.com/manaflow-ai/cmux/actions/runs/\d+/job/\d+", url
    ):
        return "missing_evidence"
    result = observation.get("result")
    if result in ("skipped", "cancelled"):
        return result
    if result not in ("pass", "fail"):
        return "inconclusive"
    if not blob or observation.get("detector_blob") != blob:
        return "wrong_detector_blob"
    return "reported_" + result


def git_bytes(root: Path, *args: str) -> bytes:
    return subprocess.check_output(["git", "-C", str(root), *args], stderr=subprocess.PIPE)


def git(root: Path, *args: str) -> str:
    return git_bytes(root, *args).decode().strip()


def historical_diff(root: Path, receipt: dict) -> dict:
    culprit = receipt["history"]["culprit"]
    try:
        paths = git(root, "diff", "--name-only", "--no-renames", culprit + "^1", culprit).splitlines()
    except subprocess.CalledProcessError:
        return {"status": "unavailable"}
    absent = sorted(set(receipt["trigger_paths"]) - set(paths))
    return {"status": "trigger_mismatch" if absent else "confirmed",
            "absent": absent, "changed_path_count": len(paths)}


def judge_run(returncode: int, output: str, detector: dict, expect_red: bool) -> bool:
    count = re.search(r"^Ran (\d+) tests? in ", output, re.MULTILINE)
    if not count or int(count[1]) < detector["minimum_tests"]:
        return False
    if re.search(r"\b(skipped|expected failure|unexpected success)", output, re.IGNORECASE):
        return False
    name = re.escape(detector["red_test"])
    if expect_red:
        return (returncode == 1
                and bool(re.search(r"^FAIL: " + name + r" \(", output, re.MULTILINE))
                and bool(re.search(r"^FAILED \(failures=1\)$", output, re.MULTILINE)))
    return (returncode == 0
            and bool(re.search(r"^" + name + r" \(.*\) \.\.\. ok$", output, re.MULTILINE))
            and bool(re.search(r"^OK$", output, re.MULTILINE)))


def historical_replay(root: Path, receipt: dict, head: str) -> dict:
    """Run the current detector on the exact two historical reload source blobs.

    No historical shell script is executed. Only the current test is run, in a
    private temporary directory containing the one source file that it reads.
    Other incident types need their own reviewed adapter.
    """
    detector, history = receipt["detector"], receipt["history"]
    if detector["kind"] == "web":
        return web_control_evidence(root, receipt)
    if detector["path"] != RELOAD_TEST:
        return {"status": "unsupported"}
    rows = []
    try:
        test_bytes = git_bytes(root, "show", f"{head}:{RELOAD_TEST}")
        for side in ("bad", "good"):
            rev = history[side]
            source_blob = git(root, "rev-parse", f"{rev}:{RELOAD_SOURCE}")
            if source_blob != history[side + "_source_blob"]:
                return {"status": "source_identity_mismatch", "side": side, "rows": rows}
            with tempfile.TemporaryDirectory(prefix="incident-reload-") as directory:
                scratch = Path(directory)
                for path, data in (
                    (RELOAD_TEST, test_bytes),
                    (RELOAD_SOURCE, git_bytes(root, "show", f"{rev}:{RELOAD_SOURCE}")),
                ):
                    target = scratch / path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(data)
                result = subprocess.run(
                    [sys.executable, RELOAD_TEST, "-v"], cwd=scratch, capture_output=True,
                    text=True, timeout=60, check=False
                )
                output = result.stdout + "\n" + result.stderr
                rows.append({"side": side, "revision": rev, "source_blob": source_blob,
                             "returncode": result.returncode,
                             "oracle_matched": judge_run(result.returncode, output, detector, side == "bad"),
                             "output_tail": output[-4000:]})
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as exc:
        return {"status": "inconclusive", "reason": type(exc).__name__, "rows": rows}
    return {"status": "verified" if all(row["oracle_matched"] for row in rows) else "oracle_mismatch",
            "rows": rows}


def web_control_evidence(root: Path, receipt: dict) -> dict:
    """Check historical identities and the precise mutation without executing old code.

    A reviewed Webviews runner in an isolated checkout is needed to execute this
    control. Its verified source evidence remains separate from red/green execution.
    """
    history, detector, control = receipt["history"], receipt["detector"], receipt["negative_control"]
    try:
        for rev, path, expected in (
            (history["bad"], history["source_path"], history["bad_source_blob"]),
            (history["good"], history["source_path"], history["good_source_blob"]),
            (control["revision"], control["path"], history["control_source_blob"]),
            (control["revision"], detector["path"], history["control_detector_blob"]),
        ):
            if git(root, "rev-parse", f"{rev}:{path}") != expected:
                return {"status": "source_identity_mismatch", "revision": rev, "path": path}
        source = git_bytes(root, "show", f"{control['revision']}:{control['path']}").decode()
        if source.count(control["from"]) != 1:
            return {"status": "oracle_mismatch", "reason": "control anchor absent or ambiguous"}
    except (subprocess.CalledProcessError, OSError, UnicodeError) as exc:
        return {"status": "inconclusive", "reason": type(exc).__name__}
    return {"status": "unsupported", "control_source": "confirmed",
            "reason": "isolated Webviews red/green runner required",
            "control": control, "cwd": detector["cwd"], "command": detector["command"]}


def detector_lanes(root: Path, detector: dict, planner) -> dict:
    if detector["kind"] == "python":
        return planner.python_lane_tests(root)
    path = detector["path"]
    relative = path[len("webviews/"):]
    if relative not in planner.web_tests(root):
        return {}
    return {path: "webviews-browser" if planner.is_browser_test(root, relative) else "webviews-bun"}


def overall(route: str, diff: str, historical: str, execution: str) -> str:
    if route in ("missing_detector", "unregistered", "wrong_lane", "not_selected") or diff == "trigger_mismatch":
        return "gap"
    if historical in ("source_identity_mismatch", "oracle_mismatch") or execution in ("reported_fail", "skipped"):
        return "gap"
    if (route, diff, historical, execution) == ("selected", "confirmed", "verified", "reported_pass"):
        return "receipt_complete"
    return "incomplete"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--receipt", type=Path, default=DEFAULT_RECEIPT)
    parser.add_argument("--historical", action="store_true")
    parser.add_argument("--observation", type=Path)
    args = parser.parse_args(argv)
    receipt = json.loads(args.receipt.read_text())
    validate(receipt)
    if git(ROOT, "status", "--porcelain"):
        parser.error("use a clean checkout so the planned tree is the reported head")
    head = git(ROOT, "rev-parse", "HEAD")
    detector = receipt["detector"]
    present = (ROOT / detector["path"]).is_file()
    blob = git(ROOT, "rev-parse", f"{head}:{detector['path']}") if present else None

    import affected_tests
    from affected_tests_replay import selected

    plan = None
    selection = None
    plan_error = None
    try:
        lanes = detector_lanes(ROOT, detector, affected_tests)
        # Plan the isolated historical trigger on today's graph. A large
        # original PR can select everything and hide a missing focused route.
        plan = affected_tests.plan(ROOT, head, head, receipt["trigger_paths"], 4, False)
        selection = selected(plan)
        route = route_status(detector, present, lanes, plan, selection)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        route = "missing_detector" if not present else "unknown"
        plan_error = str(exc)

    diff = historical_diff(ROOT, receipt)
    history = historical_replay(ROOT, receipt, head) if args.historical and present else {"status": "unobserved"}
    observation = json.loads(args.observation.read_text()) if args.observation else None
    execution = execution_status(detector, head, blob, observation)
    status = overall(route, diff["status"], history["status"], execution)
    print(json.dumps({
        "incident": receipt["id"], "head": head, "detector_id": detector["id"],
        "detector_blob": blob, "detector_changed": blob != detector["recorded_blob"],
        "trigger_paths": receipt["trigger_paths"], "historical_diff": diff,
        "route": route, "route_error": plan_error,
        "broad_plan": plan["all"] if plan is not None else None,
        "plan_reasons": plan["reasons"] if plan is not None else [],
        "historical_replay": history, "execution": execution,
        "supplied_observation": observation, "status": status,
    }, indent=2))
    return {"gap": 1, "incomplete": 2, "receipt_complete": 0}[status]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
