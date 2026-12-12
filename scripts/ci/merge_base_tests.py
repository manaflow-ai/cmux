#!/usr/bin/env python3
"""merge_base_tests: the Python tests a PR's red job failed, run at the PR's merge-base on cmux-ci, as a receipt.

A job of a workflow the base never runs (a PR-only job: hq's 'Fleet rule lints', 'Changed test files') has no base
verdict, and other PRs' heads stand in for one (base_red_excuse.other_pr_peer_verdict) only when this PR changes none
of the workflow's files. A PR that does was refused "its red is its own" whatever the red was: hq#54852 (it edits
.github/workflows/blob-size-check.yml, a path skills-tests.yml names) and hq#54543 (skills-tests.yml and
scripts/ci/ci-extra-runs.txt), both 2026-12-11, red on tools/test_unbounded_calls_lint.py and
tests/test_runner_label_policy.py, tests main failed too. The verdict that red needs is the same tests at the
merge-base: base_red_excuse.workflow_edit_base_verdict reads it here (read), and a read with no receipt starts one
(spawn: this file's `run`, detached), keyed by repo, merge-base and command, so every PR on that merge-base with the
same failed tests shares one run, and the next check reads it, as test_compile_base_verdict's fleet compile does.

  merge_base_tests.py run --repo R --sha MERGE_BASE --command CMD
      runs `cmux-ci test --route fleet --at MERGE_BASE -- bash -c CMD` from this host's clone of R and writes the
      receipt: exit 0 SUCCESS, 1 FAILURE, 3 no verdict (no receipt; the next read starts it again)

Detector: tests/test_base_red_excuse_workflow_edit_merge_base.py.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path

RECEIPT_ENV = "MERGE_BASE_TESTS_DIR"
ENABLE_ENV = "MERGE_BASE_TESTS"  # on; "0" reads receipts but starts no run
RECEIPT_MAX_AGE_S = 24 * 3600  # a merge-base never changes; the age bounds the cache
RUNNING_MAX_AGE_S = 3600  # a run started this long ago with no receipt is gone: the next read starts it again
TEST_TIMEOUT_S = 900
STEP_BUDGET_S = TEST_TIMEOUT_S + 1200  # the test's bound plus the fleet's queue wait
SHA40 = re.compile(r"[0-9a-f]{40}")
VERDICTS = ("SUCCESS", "FAILURE")
CI_LINE = re.compile(r"cmux-ci test: (SUCCESS|FAILURE)\b(?:.*?job=([0-9a-zA-Z]+))?")
# unittest's header of a failed test: `FAIL: test_x (module.Class.test_x)` (3.11+) or `(module.Class)` before.
FAILED_TEST = re.compile(r"\b(FAIL|ERROR): (?P<test>\w+) \((?P<where>[\w.]+)\)")
# A traceback frame in an Actions workspace (/home/runner/work/R/R/, a self-hosted runner's _work/R/R/).
FRAME = re.compile(r'File "[^"]*?/_?work/[^/"]+/[^/"]+/(?P<path>[^"]+\.py)", line \d+')
FRAME_LOOKAHEAD = 12  # lines after a FAIL header its first frame is looked for in


def failed_tests(text: str) -> dict[str, list[str]]:
    """{repo path of a test file: its failed tests as `Class.test`} from the unittest output in TEXT: each FAIL or
    ERROR header with the first traceback frame after it that is a workspace file. A header with no frame (a crash, a
    timeout) or a frame outside the workspace names nothing; {} when nothing is named."""
    lines = (text or "").splitlines()
    found: dict[str, set[str]] = {}
    for i, line in enumerate(lines):
        if (header := FAILED_TEST.search(line)) is None:
            continue
        where = header["where"].split(".")
        test = header["test"]
        cls = where[-2] if where[-1] == test and len(where) >= 2 else where[-1]
        if not re.fullmatch(r"[A-Za-z_]\w*", cls) or cls == test:
            continue
        for frame_line in lines[i + 1:i + 1 + FRAME_LOOKAHEAD]:
            if (frame := FRAME.search(frame_line)) is not None:
                found.setdefault(frame["path"], set()).add(f"{cls}.{test}")
                break
    return {path: sorted(tests) for path, tests in sorted(found.items())}


def command(tests: dict[str, list[str]]) -> str:
    """One bash script that runs each file's TESTS with unittest from the file's directory, every file even after a
    red, and fails when any did."""
    parts = ["set -o pipefail", "rc=0"]
    for path, names in sorted(tests.items()):
        folder, stem = os.path.dirname(path) or ".", os.path.basename(path)[:-3]
        ids = " ".join(shlex.quote(f"{stem}.{name}") for name in names)
        parts.append(f"(cd {shlex.quote(folder)} && python3 -m unittest -v {ids}) || rc=1")
    parts.append("exit $rc")
    return "\n".join(parts)


def receipt_dir() -> Path:
    return Path(os.environ.get(RECEIPT_ENV) or "~/.cache/glaeda/gh/land/merge-base-tests").expanduser()


def key(repo: str, sha: str, script: str) -> str:
    return hashlib.sha256(f"{repo.lower()}@{sha.lower()}\0{script}".encode()).hexdigest()[:24]


def read_receipt(repo: str, sha: str, script: str, now: float | None = None) -> dict | None:
    """The whole receipt of SCRIPT at SHA of REPO, under RECEIPT_MAX_AGE_S old; else None."""
    try:
        r = json.loads((receipt_dir() / f"{key(repo, sha, script)}.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if (not isinstance(r, dict) or str(r.get("repo", "")).lower() != repo.lower() or r.get("sha") != sha
            or r.get("command") != script or r.get("verdict") not in VERDICTS
            or not isinstance(r.get("failed"), dict)):
        return None
    if (now if now is not None else time.time()) - float(r.get("at") or 0) > RECEIPT_MAX_AGE_S:
        return None
    return r


def spawn(repo: str, sha: str, script: str, now: float | None = None, popen=subprocess.Popen) -> str:
    """Start this file's `run` for SCRIPT at SHA, detached, unless one started under RUNNING_MAX_AGE_S ago; what
    happened, in words."""
    if os.environ.get(ENABLE_ENV) == "0":
        return f"{ENABLE_ENV}=0 starts no run"
    now = now if now is not None else time.time()
    folder = receipt_dir()
    running = folder / f"{key(repo, sha, script)}.running"
    try:
        started = float(running.read_text(encoding="utf-8").split()[0])
    except (OSError, ValueError, IndexError):
        started = None  # no marker: no run
    if started is not None and now - started < RUNNING_MAX_AGE_S:
        return f"its cmux-ci run started {int(now - started)} s ago"
    try:
        folder.mkdir(parents=True, exist_ok=True)
        running.write_text(f"{now}\n", encoding="utf-8")
        with open(folder / f"{key(repo, sha, script)}.log", "ab") as log:
            popen([sys.executable, str(Path(__file__).resolve()), "run", "--repo", repo, "--sha", sha,
                   "--command", script], stdout=log, stderr=log, stdin=subprocess.DEVNULL, start_new_session=True)
    except OSError as why:
        return f"its cmux-ci run could not start ({why})"
    return "its cmux-ci run started now"


def read(repo: str, sha: str, tests: dict[str, list[str]], now: float | None = None,
         popen=subprocess.Popen) -> tuple[str, str, dict[str, list[str]]]:
    """(word, reason, the failed tests by module: unittest_ids) of TESTS run at SHA: ("pass"|"fail", ...) from a
    receipt, else ("none", what the read started) with {}."""
    script = command(tests)
    if not SHA40.fullmatch(sha or "") or not tests:
        return "none", "no merge-base or no test to run", {}
    r = read_receipt(repo, sha, script, now)
    if r is None:
        return "none", spawn(repo, sha, script, now, popen), {}
    word = "pass" if r["verdict"] == "SUCCESS" else "fail"
    return word, f"cmux-ci job {r.get('ci_job') or '?'} at {sha[:12]}", r["failed"]


# -- the runner ------------------------------------------------------------------------------------------------------

def default_checkout(repo: str) -> Path:
    """This host's own clone of REPO (cmux-ci test runs from a checkout whose origin is REPO)."""
    path = receipt_dir() / "git" / repo.replace("/", "__")
    if not (path / ".git").exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "clone", "-q", "--no-checkout", "--filter=blob:none", f"https://github.com/{repo}.git",
                        str(path)], check=True, timeout=1800)
    return path


def run(repo: str, sha: str, script: str, checkout: Path | None = None, runner=subprocess.run) -> int:
    folder = receipt_dir()
    running = folder / f"{key(repo, sha, script)}.running"
    try:
        checkout = checkout or default_checkout(repo)
        got = runner(["git", "-C", str(checkout), "fetch", "-q", "origin", sha], capture_output=True, text=True,
                     timeout=600)
        if got.returncode != 0:
            print(f"merge_base_tests: no verdict: fetch {sha[:12]}: {(got.stderr or '').strip()[:300]}",
                  file=sys.stderr)
            return 3
        argv = [os.environ.get("CMUX_CI") or "cmux-ci", "test", "--route", "fleet", "--at", sha,
                "--timeout", str(TEST_TIMEOUT_S), "--", "bash", "-c", script]
        got = runner(argv, cwd=checkout, capture_output=True, text=True, timeout=STEP_BUDGET_S)
        said = CI_LINE.search(f"{got.stderr or ''}\n{got.stdout or ''}")
        if said is None:
            print(f"merge_base_tests: cmux-ci gave no verdict (exit {got.returncode}): "
                  f"{(got.stderr or got.stdout or '').strip()[-400:]}", file=sys.stderr)
            return 3
        receipt = {"repo": repo, "sha": sha, "command": script, "verdict": said.group(1),
                   "failed": unittest_ids(f"{got.stdout or ''}\n{got.stderr or ''}"),
                   "ci_job": said.group(2) or "", "exit": got.returncode, "at": time.time()}
        path = folder / f"{key(repo, sha, script)}.json"
        folder.mkdir(parents=True, exist_ok=True)
        tmp = path.with_suffix(".tmp")
        tmp.write_text(json.dumps(receipt, indent=1), encoding="utf-8")
        tmp.replace(path)
        print(f"merge_base_tests: {said.group(1)} {repo} at {sha[:12]}; receipt {path}")
        return 0 if said.group(1) == "SUCCESS" else 1
    finally:
        try:
            running.unlink()
        except OSError:
            pass


def unittest_ids(text: str) -> dict[str, list[str]]:
    """{module: its failed tests as `Class.test`} from TEXT's FAIL and ERROR headers: the run's own unittest output
    (command runs `python3 -m unittest stem.Class.test`, so the module is the file's stem)."""
    found: dict[str, set[str]] = {}
    for header in FAILED_TEST.finditer(text or ""):
        where = header["where"].split(".")
        test = header["test"]
        cls = where[-2] if where[-1] == test and len(where) >= 2 else where[-1]
        module = where[-3] if where[-1] == test and len(where) >= 3 else (where[-2] if len(where) >= 2 else "")
        if module and cls != test:
            found.setdefault(module, set()).add(f"{cls}.{test}")
    return {module: sorted(tests) for module, tests in sorted(found.items())}


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="merge_base_tests.py")
    sub = ap.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--repo", required=True)
    r.add_argument("--sha", required=True)
    r.add_argument("--command", required=True)
    r.add_argument("--checkout", type=Path)
    a = ap.parse_args(argv)
    if not SHA40.fullmatch(a.sha):
        ap.error("--sha takes a full sha")
    return run(a.repo, a.sha, a.command, a.checkout)


if __name__ == "__main__":
    sys.exit(main())
