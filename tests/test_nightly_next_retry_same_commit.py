#!/usr/bin/env python3
"""Detector: the loop's retry is not dispatched while another run builds the same nightly-next commit.

retry-ask-push-group.sh and slot-left-retry.sh ask a same-commit check (`REPO SHA RUN_ID --building`) and read
"no answer" as "retry". cmux-infra#1777 (2026-12-08) put the appcast proof, whose CLI takes only a sha, at the
name they called, so argparse failed (exit 2, stderr discarded) and every retry was dispatched: run 48347851786's
retry 48356768685 of e616fae8 started at 17:03Z (2026-12-09) while 48351372508 and 48354577031 of e616fae8 were
building. This runs both scripts end to end against a fake gh. It fails if the check stops answering (renamed,
CLI drift, a crash) as well as if the scripts stop asking it.
"""
from __future__ import annotations

import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SHA = "e616fae8ab97f37cb3ce869af94ff9a23c6104ad"
OTHER_RUN = 48351372508

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(" ".join(args) + "\n")
joined = " ".join(args)
if args[:2] == ["workflow", "run"]:
    sys.exit(0)
if "git/ref/heads/" in joined:
    print(os.environ["FAKE_SHA"])
    sys.exit(0)
if "/actions/workflows/nightly.yml/runs" in joined:
    runs = json.loads(os.environ["FAKE_RUNS"])
    print(json.dumps({"workflow_runs": runs}))
    sys.exit(0)
if "/jobs" in joined:
    print(json.dumps({"jobs": json.loads(os.environ["FAKE_JOBS"])}))
    sys.exit(0)
sys.exit(1)
'''


COPIED = ("scripts/ci/nightly-steps/retry-ask-push-group.sh", "scripts/ci/nightly-steps/slot-left-retry.sh",
          "scripts/ci/nightly_next_same_sha_run.py", "scripts/ci/nightly_next_head_handoff.py", "scripts/ci/nightly_next_retry_guard.py",
          "scripts/ci/nightly_next_retry_exhausted.py", "scripts/ci/timeout.sh",
          "scripts/ci/ci_process_tree.py")


def building_jobs() -> list[dict]:
    return [{"name": "nightly-next-one", "status": "in_progress", "steps": [
        {"name": "Leave the push slot to a newer nightly-next push", "status": "completed", "conclusion": "success"},
        {"name": "Build nightly app (Release)", "status": "in_progress", "conclusion": None}]}]


def run_step(script: str, *, other_building: bool, extra_env: dict[str, str]) -> tuple[list[str], str]:
    with tempfile.TemporaryDirectory() as tmp:
        gh = Path(tmp) / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        log = Path(tmp) / "calls"
        runs = [{"id": OTHER_RUN, "head_sha": SHA, "head_branch": "nightly-next", "event": "workflow_dispatch",
                 "status": "in_progress"}] if other_building else []
        env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", FAKE_GH_LOG=str(log), FAKE_SHA=SHA,
                   FAKE_RUNS=json.dumps(runs), FAKE_JOBS=json.dumps(building_jobs()), GH_TOKEN="t",
                   RETRY_BACKOFF_SECONDS="0", **extra_env)
        tree = Path(tmp) / "tree"
        for rel in COPIED:
            (tree / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / rel, tree / rel)
        # origin-net.sh lives in the cmux checkout this tree overlays: a remote that never answers stands in.
        stub = tree / "scripts/cmux-next/lib/origin-net.sh"
        stub.parent.mkdir(parents=True, exist_ok=True)
        stub.write_text("remote_refs() { return 1; }\n")
        done = subprocess.run(["bash", str(tree / "scripts/ci/nightly-steps" / script)], env=env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=120)
        calls = log.read_text().splitlines() if log.exists() else []
        return calls, done.stdout + done.stderr


SCRIPTS = {
    "retry-ask-push-group.sh": {"RETRY": "", "SHA": SHA, "RUN_ID": "48347851786", "RUN_ATTEMPT": "1",
                                "GITHUB_REPOSITORY": "o/r"},
    # An unreadable nightly-next remote (the stub) counts as not moved, so the script reaches the same-commit check.
    "slot-left-retry.sh": {"RETRY": "", "TIP_SHA": SHA, "REPOSITORY": "o/r", "GITHUB_RUN_ID": "48347851786",
                           },
}


def dispatched(calls: list[str]) -> list[str]:
    return [c for c in calls if c.startswith("workflow run nightly.yml")]


class RetrySkipsACommitAnotherRunBuilds(unittest.TestCase):
    def test_no_retry_while_another_run_builds_the_commit(self):
        for script, env in SCRIPTS.items():
            with self.subTest(script=script):
                calls, out = run_step(script, other_building=True, extra_env=env)
                self.assertEqual(dispatched(calls), [], out)
                self.assertIn(f"run {OTHER_RUN} (building) already has this commit", out)

    def test_retry_when_no_other_run_has_the_commit(self):
        # The control: the same fake, with no other run, still dispatches, so the check above is what stopped it.
        for script, env in SCRIPTS.items():
            with self.subTest(script=script):
                calls, out = run_step(script, other_building=False, extra_env=env)
                self.assertEqual(len(dispatched(calls)), 1, out)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_NIGHTLY_NEXT_RETRY_SAME_COMMIT_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in errs:
        _sys.stderr.write("=" * 70 + f"\nERROR: {label}\n" + "-" * 70 + f"\n{tb}")
    for label, tb in fails:
        _sys.stderr.write("=" * 70 + f"\nFAIL: {label}\n" + "-" * 70 + f"\n{tb}")
    _sys.stderr.write("-" * 70 + f"\nRan {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        parts = []
        if fails:
            parts.append(f"failures={len(fails)}")
        if errs:
            parts.append(f"errors={len(errs)}")
        if skips:
            parts.append(f"skipped={len(skips)}")
        joined = ", ".join(parts)
        _sys.stderr.write(f"FAILED ({joined})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
