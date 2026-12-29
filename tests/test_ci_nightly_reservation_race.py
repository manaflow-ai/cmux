#!/usr/bin/env python3
"""Replay: the 2026-12-10 Nightly stall on source 3422f101ec28 (16:12Z-17:38Z), a signer-reservation race.

- Owner run 48591556095 held the source's reservation (unadopted: job_id None). Its signer job nightly-next-one was
  refused at 16:55:32 by SIGNING_PACK ("waits for this mini to drain"); release-unadopted released it at 16:56:52.
- Push runs 48596190009 (16:53:50) and 48597550271 (16:56:07) read the owner as building and ended their admission
  as duplicates ("Signer reservation: Run 48591556095 attempt 1 is building this source").
- The owner's retry logged "push run takes the group's pending place, so no retry": it deferred to 48597550271,
  which had already ended as a duplicate. Nobody built the source.
- The owner-status reads ran without a token (4 of 60 anonymous calls left).

Each fix is checked against that sequence: (1) an owner whose signer job ended is finished, not building; (2) the
retry never defers to a head run that concluded as a duplicate; (3) the owner-status reads send the job's token.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import nightly_next_signer_admission as admission  # noqa: E402

SOURCE = "3422f101ec2817d446362d29555e465666237e1b"
OWNER = admission.Owner(48591556095, 1)
FIRST_DUP = admission.Owner(48596190009, 1)
SECOND_DUP = admission.Owner(48597550271, 1)
PUBLIC = admission.PUBLIC_PATH
SIGNER_JOB_ID = 149322627421
OWNER_SHA = "c" * 40
HEAD_SHA = "be3e5a9356ed" + "0" * 28
RETRY_SCRIPT = ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh"


class MemoryStore:
    def __init__(self):
        self.records = {}

    def read(self, key, **_kwargs):
        return self.records.get(key, (None, b"", 0))

    def put(self, key, body, *, etag, **_kwargs):
        if etag != self.read(key)[0]:
            return False
        self.records[key] = (hashlib.sha256(body).hexdigest(), body, 0)
        return True


class GitHubAt:
    """The public API as it read for the owner's attempt at one moment of the incident."""

    def __init__(self):
        self.signer = {"status": "in_progress", "conclusion": None}

    def __call__(self, path, *, paginate=False):
        attempt = f"{PUBLIC}/actions/runs/{OWNER.run_id}/attempts/{OWNER.attempt}"
        if path == attempt:
            return {"id": OWNER.run_id, "run_attempt": 1, "status": "in_progress", "conclusion": None}
        if path == f"{attempt}/jobs?per_page=100" and paginate:
            jobs = [
                {"name": "admit-nightly-next-source", "run_id": OWNER.run_id, "status": "completed",
                 "conclusion": "success"},
                {"name": "nightly-next-one", "id": SIGNER_JOB_ID, "run_id": OWNER.run_id, **self.signer},
            ]
            return [{"jobs": jobs}]
        raise AssertionError(path)


class AdmissionReplay(unittest.TestCase):
    def test_a_refused_signer_ends_the_owner_claim_and_its_late_release_is_fenced(self):
        store = MemoryStore()
        reservation = admission.Reservation(SOURCE, SOURCE, store=store)
        github = GitHubAt()

        def terminal(owner):
            return admission.exact_status(PUBLIC, admission.PUBLIC_API, owner, read_api=github)

        def acquire(owner):
            reservation.acquire(owner, wait=21600, terminal=terminal, exit_if_building=True,
                                clock=lambda: 0, sleep=lambda _s: None)

        acquire(OWNER)  # 16:30:48, the owner's admit job reserves the source
        # 16:53:50: the owner's signer still runs, so 48596190009 is a true duplicate.
        with self.assertRaisesRegex(admission.Duplicate, "Run 48591556095 attempt 1 is building this source"):
            acquire(FIRST_DUP)
        # 16:55:32 the signer is refused (SIGNING_PACK); the reservation is still held until 16:56:52.
        github.signer = {"status": "completed", "conclusion": "failure"}
        acquire(SECOND_DUP)  # 16:56:07: before the fix, Duplicate; now it takes the source over
        self.assertEqual(reservation.read()[1], SECOND_DUP)
        # 16:56:52 release-unadopted-nightly-next-source: a stale release cannot free the new owner's key.
        reservation.update(OWNER, adopt=False, sleep=lambda _s: None)
        self.assertEqual(reservation.read()[1], SECOND_DUP)

    def test_signer_states(self):
        github = GitHubAt()
        for signer, ended in (
            ({"status": "queued", "conclusion": None}, False),
            ({"status": "in_progress", "conclusion": None}, False),
            ({"status": "completed", "conclusion": "failure"}, True),
            ({"status": "completed", "conclusion": "cancelled"}, True),
            ({"status": "completed", "conclusion": "skipped"}, True),
        ):
            with self.subTest(signer=signer):
                github.signer = signer
                self.assertIs(admission.exact_status(PUBLIC, admission.PUBLIC_API, OWNER, read_api=github), ended)

    def test_an_unreadable_jobs_list_keeps_the_run_status(self):
        run = {"id": OWNER.run_id, "run_attempt": 1, "status": "in_progress", "conclusion": None}

        def api(path, *, paginate=False):
            if paginate:
                raise admission.AdmissionError("rate limited")
            return run

        self.assertFalse(admission.exact_status(PUBLIC, admission.PUBLIC_API, OWNER, read_api=api))


class TokenReplay(unittest.TestCase):
    PATH = f"{PUBLIC}/actions/runs/{OWNER.run_id}/attempts/1"

    def opener(self, *errors):
        opener = MagicMock()
        response = opener.open.return_value.__enter__.return_value
        response.read.return_value = b'{"id":48591556095}'
        response.headers = {}
        if errors:
            opener.open.side_effect = list(errors) + [opener.open.return_value]
        return opener

    def test_owner_status_reads_send_the_job_token(self):
        opener = self.opener()
        with patch.dict(os.environ, {"GH_TOKEN": "job-token"}), patch.object(
            admission.urllib.request, "build_opener", return_value=opener,
        ):
            admission.public_owner_response(self.PATH)
        request = opener.open.call_args.args[0]
        self.assertEqual(request.full_url, f"https://api.github.com/{self.PATH}")
        self.assertEqual(request.get_header("Authorization"), "Bearer job-token")

    def test_a_refused_token_falls_back_to_one_anonymous_read(self):
        from urllib.error import HTTPError
        opener = self.opener(HTTPError("https://api.github.com", 403, "", {}, None))
        with patch.dict(os.environ, {"GH_TOKEN": "job-token"}), patch.object(
            admission.urllib.request, "build_opener", return_value=opener,
        ):
            self.assertEqual(admission.public_owner_response(self.PATH), ({"id": OWNER.run_id}, ""))
        first, second = (c.args[0] for c in opener.open.call_args_list)
        self.assertEqual(first.get_header("Authorization"), "Bearer job-token")
        self.assertIsNone(second.get_header("Authorization"))


FAKE_GH = r'''#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
joined = " ".join(args)
with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(f"budget={os.environ.get('GH_BUDGET_WAIT_MAX_SECONDS', 'unset')} {joined}\n")
head, dup = os.environ["FAKE_HEAD"], int(os.environ["FAKE_DUP_RUN"])
if args[:2] == ["workflow", "run"]:
    sys.exit(0)
if "/actions/workflows/nightly.yml/runs" in joined:
    runs = [{"id": dup, "head_sha": head, "head_branch": "nightly-next"}] if f"head_sha={head}" in joined else []
    print(json.dumps({"workflow_runs": runs, "total_count": len(runs)}))
    sys.exit(0)
if f"/actions/runs/{dup}/jobs" in joined:
    print(json.dumps({"jobs": [
        {"name": "admit-nightly-next-source", "status": "completed", "conclusion": "success",
         "check_run_url": "https://api.github.com/repos/o/r/check-runs/149338675914"},
        {"name": "nightly-next-one", "status": "completed", "conclusion": "skipped"},
    ]}))
    sys.exit(0)
if "check-runs/149338675914/annotations" in joined:
    print(json.dumps([{"annotation_level": "notice", "message": os.environ["FAKE_NOTICE"]}]))
    sys.exit(0)
if "/jobs" in joined or "/actions/runs" in joined:
    print(json.dumps({"jobs": [], "workflow_runs": []}))
    sys.exit(0)
sys.exit(1)
'''


class RetryReplay(unittest.TestCase):
    def run_retry(self, notice):
        with tempfile.TemporaryDirectory() as tmp:
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            log = Path(tmp) / "gh.log"
            (bin_dir / "gh").write_text(FAKE_GH)
            # git ls-remote answers the moved nightly-next head (and the feat-cmux-next tip) with no API call.
            (bin_dir / "git").write_text(f'#!/bin/bash\nprintf "{HEAD_SHA}\\t%s\\n" "${{@: -1}}"\n')
            for f in bin_dir.iterdir():
                f.chmod(0o755)
            env = {
                **os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "GITHUB_REPOSITORY": "o/r",
                "SHA": OWNER_SHA, "RUN_ID": str(OWNER.run_id), "RUN_ATTEMPT": "1", "RETRY": "0",
                # short knob: 0 skips the handoff admit wait against a fake gh; the stub answers at once, no real call is bounded.
                "RETRY_BACKOFF_SECONDS": "0", "HANDOFF_ADMIT_WAIT_SECONDS": "0", "FAKE_GH_LOG": str(log),
                "FAKE_HEAD": HEAD_SHA, "FAKE_DUP_RUN": str(SECOND_DUP.run_id), "FAKE_NOTICE": notice,
            }
            done = subprocess.run(["bash", str(RETRY_SCRIPT)], env=env, capture_output=True, text=True, timeout=60)
            return done, log.read_text() if log.exists() else ""

    def test_the_retry_does_not_defer_to_a_head_run_that_ended_as_a_duplicate(self):
        done, calls = self.run_retry(
            f"Another live run is building source {SOURCE} and publishes it; this run ends as a duplicate")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("takes the group's pending place, so no retry", done.stdout)
        self.assertIn("ended as duplicates (48597550271)", done.stdout)
        self.assertIn("workflow run nightly.yml", calls)
        for line in calls.splitlines():
            if " api " in f" {line} ":
                self.assertTrue(line.startswith("budget=0 "), line)

    def test_a_head_run_that_builds_still_takes_the_pending_place(self):
        done, calls = self.run_retry("cmux-runner-pool: unprivileged runner by design")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("takes the group's pending place, so no retry", done.stdout)
        self.assertNotIn("workflow run nightly.yml", calls)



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
        or _os.environ.get("TEST_CI_NIGHTLY_RESERVATION_RACE_SERIAL") == "1"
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
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
