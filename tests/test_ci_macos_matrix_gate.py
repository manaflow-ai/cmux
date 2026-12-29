#!/usr/bin/env python3
"""A nightly whose macOS VM matrix fails, or never reports, is not published.

NIGHTLY 4690968277401 stopped in dyld before main on every macOS 15 Mac; the fresh-home launch smoke ran on the
nightly Mac's macOS 27 and passed it. nightly.yml's macos-matrix-nightly job runs
scripts/ci/nightly-steps/macos-matrix-gate.sh on the VM host: it takes the DMG the signing job hands over, and for one
macOS at a time fetches the pinned image, runs scripts/fuzz/macos-matrix/vm.sh --suite basics, and deletes the image
(Lawrence, 2026-12-03: "the gate runs on lead-mac-2 as its own fleet job, and nightly publish waits on that job's
verdict"). These cases run its decisions (scripts/ci/macos_matrix_gate.py), the script itself with a stand-in Tart,
and the workflow: both publish paths wait for a pass, and anything else (a fail, no job, a cancelled or skipped job,
no verdict in time) publishes nothing.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import http.server
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import zipfile
from pathlib import Path
from unittest.mock import patch

import yaml
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
import macos_matrix_gate as gate  # noqa: E402
import nightly_runner_preflight as preflight  # noqa: E402
from cmux_next_expr import evaluate  # noqa: E402
import workflow_jobs  # noqa: E402
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4


TOOL = ROOT / "scripts/ci/macos_matrix_gate.py"
GATE = ROOT / "scripts/ci/nightly-steps/macos-matrix-gate.sh"
IMAGES = ROOT / "scripts/fuzz/macos-matrix/images.json"
NIGHTLY = ROOT / ".github/workflows/nightly.yml"
STEP = "macOS matrix from the DMG (VMs of each supported macOS)"
MATRIX_JOB = "macos-matrix-nightly"
LEG_JOB = "macos-matrix-vm"
FALLBACK_JOB = "macos-matrix-vm-fallback"
HANDOFF = "Hand the final DMG to the macOS matrix job"
WAIT = "Wait for the macOS matrix job's verdict"
MARKER = "macOS matrix passed"
ARTIFACT = "macos-matrix-dmg-${{ github.run_attempt }}"
RECOVERED_ARTIFACT = "macos-matrix-dmg-recovered-${{ github.run_attempt }}"
VERIFY_JOBS = ("nightly-next-one", "verify-final-dmg-nightly", "verify-recovered-nightly-next")


def tool(*args: str) -> str:
    run = subprocess.run([sys.executable, "-I", str(TOOL), *args], capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
    return run.stdout.strip()


def row(verdict: str, failed: list[str] | None = None, crashes: int = 0) -> dict:
    return {"verdict": verdict, "os": "15.7.7", "failed_steps": failed or [], "crashes": crashes, "suite": "basics"}


class GateDecisionsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def attempt(self, n: int, rows: dict) -> None:
        (self.dir / f"attempt-{n}").mkdir()
        (self.dir / f"attempt-{n}/matrix.json").write_text(json.dumps(rows))

    def verdict(self, majors: str) -> str:
        return tool("verdict", "--dir", str(self.dir), "--majors", majors, "--summary", str(self.dir / "summary.md"))

    def test_a_major_that_fails_twice_holds_the_build_and_is_named(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL", ["launch"], crashes=1)})
        self.attempt(2, {"15": row("FAIL", ["launch"], crashes=1)})
        self.assertEqual(self.verdict("14,15"), "fail")
        first = (self.dir / "summary.md").read_text().splitlines()[0]
        self.assertIn("macOS 15", first)
        self.assertIn("launch", first)

    def test_a_major_that_passes_its_second_attempt_passes(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL", ["omnibar"])})
        self.attempt(2, {"15": row("PASS")})
        self.assertEqual(self.verdict("14,15"), "pass")

    def test_no_verdict_is_cannot_run_but_a_fail_still_holds(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("NO-VERDICT")})
        self.assertEqual(self.verdict("14,15"), "cannot-run")
        self.attempt(2, {"26": row("FAIL", ["split"])})
        self.assertEqual(self.verdict("14,15,26"), "fail")

    def test_a_major_that_never_ran_is_cannot_run(self) -> None:
        self.attempt(1, {"14": row("PASS")})
        self.assertEqual(self.verdict("14,27"), "cannot-run")

    def test_failed_lists_only_the_failing_majors(self) -> None:
        self.attempt(1, {"14": row("PASS"), "15": row("FAIL"), "26": row("NO-VERDICT"), "27": row("FAIL")})
        self.assertEqual(tool("failed", "--matrix", str(self.dir / "attempt-1/matrix.json")), "15,27")
        self.attempt(2, {"15": row("PASS")})
        self.assertEqual(tool("failed", "--matrix", str(self.dir / "attempt-2/matrix.json")), "-")

    def test_a_lane_without_a_verdict_never_hides_the_other_lanes_fail(self) -> None:
        """Lane b left no matrix.json (cut, or vm.sh died): its majors are NO-VERDICT, and lane a's FAIL holds."""
        (self.dir / "attempt-1").mkdir()
        (self.dir / "attempt-1/matrix-a.json").write_text(json.dumps({"14": row("PASS"), "15": row("FAIL", ["launch"], 1)}))
        (self.dir / "attempt-1/matrix-b.json").write_text(tool("no-verdict", "--majors", "26,27", "--reason", "cut"))
        tool("merge", "--out", str(self.dir / "attempt-1/matrix.json"),
             str(self.dir / "attempt-1/matrix-a.json"), str(self.dir / "attempt-1/matrix-b.json"))
        self.assertEqual(self.verdict("14,15,26,27"), "fail")
        rows = json.loads((self.dir / "attempt-1/matrix.json").read_text())
        self.assertEqual(rows["27"]["verdict"], "NO-VERDICT")

    def test_majors_are_the_cached_pins_the_host_can_run(self) -> None:
        images = json.loads(IMAGES.read_text())["images"]
        by_major = {i["major"]: i for i in images}
        self.assertTrue({"14", "14.0", "15", "26", "27"} <= set(by_major), "every supported major and the 14.0 floor have a pinned image")
        self.assertEqual(by_major["14.0"]["guest_os"], "14.0", "the floor is the 14.0 release itself (its AppKit differs from 14.8's)")
        cached = self.dir / "cached.txt"
        cached.write_text("\n".join(f"{by_major[m]['ref']}@{by_major[m]['digest']}" for m in ("14", "27")) + "\n")
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "27.0.1", "--cached-file", str(cached)),
                         "14,27 14.0,15,26")
        # A macOS 27 guest needs a macOS 27 host.
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "26.6", "--cached-file", str(cached)),
                         "14 14.0,15,26,27")
        cached.write_text("")
        self.assertEqual(tool("majors", "--images", str(IMAGES), "--host-os", "27.0.1", "--cached-file", str(cached)),
                         "- 14,14.0,15,26,27")



class FakeClock:
    def __init__(self) -> None:
        self.now = 0.0

    def clock(self) -> float:
        return self.now

    def sleep(self, seconds: float) -> None:
        self.now += max(seconds, 1.0)


def job(name: str, status: str = "completed", conclusion: str | None = "success", marker: str | None = "success",
        runner: str = "lead-mac-2") -> dict:
    steps = [{"name": "Check every supported macOS, one at a time", "conclusion": conclusion}]
    if marker is not None:
        steps.append({"name": MARKER, "conclusion": marker})
    return {"id": 7, "name": name, "status": status, "conclusion": conclusion if status == "completed" else None,
            "runner_name": runner, "steps": steps}


class AwaitVerdictTest(unittest.TestCase):
    """The signing job's wait for the matrix job (await-job) fails closed: only a finished job whose pass marker ran
    lets the build go on; a failure, a missing job, a cancelled or skipped job, no answer in time, or an unreadable
    API all stop it."""

    def wait(self, answers: list, hold_s: float = 3600) -> tuple[bool, str]:
        clock = FakeClock()
        replies = iter(answers)
        last = [None]

        def fetch() -> list:
            reply = next(replies, last[0])
            last[0] = reply
            if isinstance(reply, Exception):
                raise reply
            return reply

        return gate.await_job(fetch, MATRIX_JOB, MARKER, hold_s, clock=clock.clock, sleep=clock.sleep, interval_s=60)

    def test_a_pass_lets_the_build_go_on(self) -> None:
        ok, why = self.wait([[job(MATRIX_JOB, "queued", runner="")], [job(MATRIX_JOB, "in_progress")], [job(MATRIX_JOB)]])
        self.assertTrue(ok, why)

    def test_a_failed_matrix_holds_the_build(self) -> None:
        ok, why = self.wait([[job(MATRIX_JOB, conclusion="failure", marker="skipped")]])
        self.assertFalse(ok)
        self.assertIn("failure", why)

    def test_a_missing_matrix_job_holds_the_build(self) -> None:
        ok, why = self.wait([[job("nightly-next-one", "in_progress")]])
        self.assertFalse(ok)
        self.assertIn("not in this run", why)

    def test_a_cancelled_or_skipped_matrix_job_holds_the_build(self) -> None:
        for conclusion in ("cancelled", "skipped", "timed_out"):
            ok, _ = self.wait([[job(MATRIX_JOB, conclusion=conclusion, marker=None)]])
            self.assertFalse(ok, conclusion)

    def test_a_spent_rate_limit_is_waited_out_and_named(self) -> None:
        """A spent REST bucket comes back at its reset: it does not count toward the failed reads, so an hour of
        refusals does not drop a build that passes; any other refusal still holds it after a few reads."""
        import email.message
        import urllib.error

        def refused(code: int, message: str, remaining: str) -> urllib.error.HTTPError:
            headers = email.message.Message()
            headers["X-RateLimit-Remaining"] = remaining
            return urllib.error.HTTPError("u", code, "x", headers, io.BytesIO(json.dumps({"message": message}).encode()))

        spent = [refused(403, "API rate limit exceeded for installation ID 1.", "0") for _ in range(30)]
        ok, why = self.wait([*spent, [job(MATRIX_JOB)]])
        self.assertTrue(ok, why)
        ok, why = self.wait([refused(404, "Not Found", "4000") for _ in range(6)])
        self.assertFalse(ok)
        self.assertIn("Not Found", why, "the log names GitHub's reason")

    def test_success_without_the_pass_marker_holds_the_build(self) -> None:
        """The job ends green when the nightly handed it no DMG; that is not a pass of this build."""
        ok, _ = self.wait([[job(MATRIX_JOB, marker="skipped")]])
        self.assertFalse(ok)
        ok, _ = self.wait([[job(MATRIX_JOB, marker=None)]])
        self.assertFalse(ok)

    def test_no_verdict_in_time_holds_the_build(self) -> None:
        ok, why = self.wait([[job(MATRIX_JOB, "queued", runner="")]], hold_s=600)
        self.assertFalse(ok)
        self.assertIn("10 min", why)

    def test_an_unreadable_api_holds_the_build(self) -> None:
        ok, why = self.wait([RuntimeError("HTTP 502")])
        self.assertFalse(ok)
        self.assertIn("502", why)


class AwaitDmgTest(unittest.TestCase):
    """The matrix job waits for the handed-over DMG, and stops waiting when no job of the run can still hand it over."""

    def wait(self, artifacts: list, jobs: list, wait_s: float = 3600) -> tuple[str, str]:
        clock = FakeClock()
        arts, runs = iter(artifacts), iter(jobs)
        seen = {"a": [], "j": []}

        def fetch_artifacts() -> list:
            seen["a"] = next(arts, seen["a"])
            return seen["a"]

        def fetch_jobs() -> list:
            seen["j"] = next(runs, seen["j"])
            return seen["j"]

        return gate.await_artifact(fetch_artifacts, fetch_jobs, self.names, self.producers, wait_s,
                                   clock=clock.clock, sleep=clock.sleep, interval_s=60)

    names = ["macos-matrix-dmg-1"]
    producers = ["nightly-next-one"]

    def test_the_dmg_is_found_once_it_is_handed_over(self) -> None:
        state, value = self.wait([[], [], [{"id": 41, "name": "macos-matrix-dmg-1", "expired": False}]],
                                 [[job("nightly-next-one", "in_progress")]])
        self.assertEqual((state, value), ("found", "macos-matrix-dmg-1 41"))

    def test_a_recovered_build_is_checked_only_once_the_own_build_cannot_come(self) -> None:
        """publish-select-build.sh publishes the run's own build over a recovered one, so the matrix checks the
        recovered DMG only when every producer finished without the own one."""
        self.names = ["macos-matrix-dmg-1", "macos-matrix-dmg-recovered-1"]
        self.producers = ["Verify final nightly DMG", "verify-recovered-nightly-next"]
        recovered = {"id": 52, "name": "macos-matrix-dmg-recovered-1", "digest": "sha256:ab"}
        own = {"id": 53, "name": "macos-matrix-dmg-1"}
        running = [job("Verify final nightly DMG (arm64)", "in_progress"), job("verify-recovered-nightly-next")]
        state, value = self.wait([[recovered], [recovered], [recovered], [recovered, own]], [running])
        self.assertEqual((state, value), ("found", "macos-matrix-dmg-1 53"))
        done = [job("Verify final nightly DMG (arm64)", conclusion="failure"), job("verify-recovered-nightly-next")]
        state, value = self.wait([[recovered]], [running, done])
        self.assertEqual((state, value), ("found", "macos-matrix-dmg-recovered-1 52 sha256:ab"))

    def test_a_signing_job_that_ended_without_a_dmg_ends_the_wait(self) -> None:
        state, why = self.wait([[]], [[job("nightly-next-one", "in_progress")], [job("nightly-next-one", conclusion="failure")]])
        self.assertEqual(state, "gone", why)

    def test_the_wait_is_bounded(self) -> None:
        state, _ = self.wait([[]], [[job("nightly-next-one", "in_progress")]], wait_s=900)
        self.assertEqual(state, "timeout")


class ArtifactHandoffTest(unittest.TestCase):
    name = "macos-matrix-nightly dmg wait"
    skipped = {"name": name, "run_id": 4321, "status": "completed", "conclusion": "skipped"}

    def test_cli_uses_one_short_exact_attempt_query(self) -> None:
        with patch.dict("os.environ", {"GH_TOKEN": "test", "GITHUB_REPOSITORY": "owner/repo",
                                       "GITHUB_RUN_ID": "4321", "GITHUB_RUN_ATTEMPT": "2"}):
            with patch.object(gate, "api", return_value={"total_count": 1, "jobs": [self.skipped]}) as api:
                self.assertEqual(gate.main(["artifact-consumer-skipped", "--job", self.name]), 0)
        api.assert_called_once_with("repos/owner/repo/actions/runs/4321/attempts/2/jobs?per_page=100",
                                    "test", timeout=5)

    def test_every_unproved_skip_keeps_the_upload(self) -> None:
        for label, response in {
            "absent": {"total_count": 0, "jobs": []},
            "different name": {"total_count": 1, "jobs": [dict(self.skipped, name=self.name + " other")]},
            "different run": {"total_count": 1, "jobs": [dict(self.skipped, run_id=1234)]},
            "previous attempt": {"total_count": 1, "jobs": [dict(self.skipped, run_attempt=1)]},
            "queued": {"total_count": 1, "jobs": [dict(self.skipped, status="queued", conclusion=None)]},
            "ran": {"total_count": 1, "jobs": [dict(self.skipped, conclusion="success")]},
            "ambiguous": {"total_count": 2, "jobs": [self.skipped, self.skipped]},
            "partial": {"total_count": 101, "jobs": [self.skipped]},
            "unknown": {"jobs": [self.skipped]},
            "malformed": {"total_count": 2, "jobs": [self.skipped, {}]},
        }.items():
            with self.subTest(label=label), patch.object(gate, "api", return_value=response):
                self.assertFalse(gate.artifact_consumer_skipped("owner/repo", "test", "4321", "2", self.name))

    def test_refused_or_timed_out_lookup_keeps_the_upload(self) -> None:
        refusal = self.enterContext(urllib.error.HTTPError("", 403, "Forbidden", None, io.BytesIO()))
        for error in (refusal, TimeoutError(), ValueError()):
            with self.subTest(error=error), patch.object(gate, "api", side_effect=error) as api:
                self.assertFalse(gate.artifact_consumer_skipped("owner/repo", "test", "4321", "2", self.name))
                self.assertEqual(api.call_count, 1)

    def test_cli_tries_pool_spares_before_job_token_and_falls_through_on_403(self) -> None:
        seen = []
        refusal = self.enterContext(urllib.error.HTTPError("", 403, "Forbidden", None, io.BytesIO()))

        def fake_api(path: str, token: str, *, timeout: float = 30):
            seen.append((path, token, timeout))
            if token == "pool1":
                raise refusal
            return {"total_count": 1, "jobs": [self.skipped]}

        with patch.dict("os.environ", {"GH_TOKEN": "job", "GH_TOKEN_SPARES": "pool1 pool2",
                                       "GITHUB_REPOSITORY": "owner/repo",
                                       "GITHUB_RUN_ID": "4321", "GITHUB_RUN_ATTEMPT": "2"}):
            with patch.object(gate, "api", side_effect=fake_api):
                self.assertEqual(gate.main(["artifact-consumer-skipped", "--job", self.name]), 0)
        self.assertEqual(
            seen,
            [
                ("repos/owner/repo/actions/runs/4321/attempts/2/jobs?per_page=100", "pool1", 5),
                ("repos/owner/repo/actions/runs/4321/attempts/2/jobs?per_page=100", "pool2", 5),
            ],
        )

    def test_cli_falls_back_to_job_token_when_all_spares_are_rate_limited(self) -> None:
        seen = []
        limit = self.enterContext(urllib.error.HTTPError("", 429, "Too Many Requests", None, io.BytesIO()))

        def fake_api(_path: str, token: str, *, timeout: float = 30):
            seen.append(token)
            if token != "job":
                raise limit
            return {"total_count": 1, "jobs": [self.skipped]}

        with patch.dict("os.environ", {"GH_TOKEN": "job", "GH_TOKEN_SPARES": "pool1 pool2",
                                       "GITHUB_REPOSITORY": "owner/repo",
                                       "GITHUB_RUN_ID": "4321", "GITHUB_RUN_ATTEMPT": "2"}):
            with patch.object(gate, "api", side_effect=fake_api):
                self.assertEqual(gate.main(["artifact-consumer-skipped", "--job", self.name]), 0)
        self.assertEqual(seen, ["pool1", "pool2", "job"])


class PoolDecisionsTest(unittest.TestCase):
    """The pool's retry route and aggregator (2026-12-04): a host problem moves a major to another host; a fail never
    does; the build passes only when every images.json major passed somewhere."""

    MAJORS = [i["major"] for i in json.loads(IMAGES.read_text())["images"]]

    def leg(self, major: str, verdict: str, kind: str = "primary", host: str = "h", checked: str = "own") -> dict:
        return {"major": major, "host": host, "leg": kind, "verdict": verdict, "reason": "", "seconds": 1,
                "checked": checked if verdict == "pass" else ""}

    def test_retry_routes_noroom_cannot_run_and_silent_legs_never_a_fail(self) -> None:
        route = [{"major": m, "host": "a", "slots": 1, "leg": "primary", "fallback": "b", "fallback_slots": 2}
                 for m in ("27", "26", "15", "14", "14.0")]
        route[4]["fallback"] = ""
        legs = [self.leg("27", "noroom"), self.leg("26", "fail"), self.leg("15", "pass"), self.leg("14.0", "noroom")]
        # 14 reported nothing (its runner died); 14.0 has no fallback label.
        self.assertEqual(gate.retry_route(route, legs),
                         [{"i": 0, "major": "27", "host": "b", "slots": 2, "leg": "fallback"},
                          {"i": 1, "major": "14", "host": "b", "slots": 2, "leg": "fallback"}])
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "out"
            tool("retry-route", "--route", json.dumps(route), "--legs", d, "--github-output", str(out))
            lines = dict(line.split("=", 1) for line in out.read_text().splitlines())
        self.assertEqual((lines["host_0"], lines["host_1"]), ("b", "b"))
        self.assertEqual(len(json.loads(lines["retry"])), 4, "nothing reported: every major with a fallback")

    def test_a_fallback_pass_replaces_a_primary_noroom(self) -> None:
        legs = [self.leg(m, "pass") for m in self.MAJORS if m != "27"]
        legs += [self.leg("27", "noroom", host="a"), self.leg("27", "pass", "fallback", host="b")]
        verdict, checked, rows = gate.aggregate(self.MAJORS, legs)
        self.assertEqual((verdict, checked), ("pass", "own"))
        self.assertEqual(next(r for r in rows if r["major"] == "27")["host"], "b")
        self.assertIn("| 27 | b | fallback | pass |", gate.aggregate_summary(verdict, rows))

    def test_a_fail_is_never_overridden_and_a_missing_major_holds_the_build(self) -> None:
        legs = [self.leg(m, "pass") for m in self.MAJORS if m != "15"]
        self.assertEqual(gate.aggregate(self.MAJORS, legs)[0], "cannot-run", "a major no leg reported")
        fail = legs + [self.leg("15", "fail"), self.leg("15", "pass", "fallback")]
        self.assertEqual(gate.aggregate(self.MAJORS, fail)[0], "fail")
        noroom = legs + [self.leg("15", "noroom")]
        self.assertEqual(gate.aggregate(self.MAJORS, noroom)[0], "cannot-run", "noroom with no fallback pass")
        none = legs + [self.leg("15", "none")]
        self.assertEqual(gate.aggregate(self.MAJORS, none)[0], "none")

    def test_legs_that_checked_different_builds_are_not_a_pass(self) -> None:
        legs = [self.leg(m, "pass") for m in self.MAJORS[:-1]] + [self.leg(self.MAJORS[-1], "pass", checked="recovered")]
        self.assertEqual(gate.aggregate(self.MAJORS, legs)[:2], ("cannot-run", "-"))

    def test_macos_14_and_intel_never_hold_the_nightly(self) -> None:
        """Leo, 2026-12-05: the publish gate's blocking set is current macOS on Apple Silicon only."""
        self.assertFalse(any(gate.blocks_publish(m) for m in ("14", "14.0", "13", "12.7")))
        self.assertTrue(all(gate.blocks_publish(m) for m in ("15", "26", "27")))
        self.assertFalse(any(gate.blocks_publish("26", arch) for arch in ("x86_64", "intel", "amd64", "x64")))
        self.assertTrue(gate.blocks_publish("26", "arm64"))
        blocking = [m for m in self.MAJORS if gate.blocks_publish(m)]
        self.assertTrue(blocking and all(int(m.split(".")[0]) >= 15 for m in blocking), blocking)
        legs = [self.leg(m, "pass" if gate.blocks_publish(m) else "fail") for m in self.MAJORS]
        verdict, checked, rows = gate.aggregate(self.MAJORS, legs)
        self.assertEqual((verdict, checked), ("pass", "own"))
        self.assertTrue(all(r.get("report_only") for r in rows if not gate.blocks_publish(r["major"])))
        self.assertIn("report-only", gate.aggregate_summary(verdict, rows))
        intel = [self.leg(m, "pass") for m in self.MAJORS] + [self.leg("26-intel", "fail")]
        self.assertEqual(gate.aggregate(self.MAJORS + ["26-intel"], intel, {"26-intel": "x86_64"})[0], "pass")
        legs = [self.leg(m, "pass") for m in self.MAJORS if gate.blocks_publish(m)]
        self.assertEqual(gate.aggregate(self.MAJORS, legs)[0], "pass")
        legs = [self.leg(m, "fail" if m == "15" else "pass") for m in self.MAJORS]
        self.assertEqual(gate.aggregate(self.MAJORS, legs)[0], "fail")

    def test_the_cli_reads_the_downloaded_legs(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            for m in self.MAJORS:
                leg_dir = Path(d) / f"macos-matrix-leg-1-{m}-primary"
                leg_dir.mkdir()
                (leg_dir / "leg.json").write_text(json.dumps(self.leg(m, "pass")))
            self.assertEqual(tool("aggregate", "--images", str(IMAGES), "--legs", d), "pass own")
            self.assertEqual(tool("retry-route", "--route", json.dumps([{"major": "27", "host": "a", "fallback": "b"}]),
                                  "--legs", d), "[]")
            out, summary = Path(d) / "out", Path(d) / "summary.md"
            self.assertEqual(tool("aggregate", "--images", str(IMAGES), "--legs", d, "--summary", str(summary),
                                  "--github-output", str(out)), "pass own")
            self.assertEqual(out.read_text(), "verdict=pass\nchecked=own\nreport_only_failed=\n")
            self.assertIn("| 27 |", summary.read_text())
            (Path(d) / "macos-matrix-leg-1-27-primary/leg.json").write_text(json.dumps(self.leg("27", "fail")))
            run = subprocess.run([sys.executable, "-I", str(TOOL), "aggregate", "--images", str(IMAGES), "--legs", d,
                                  "--github-output", str(out)], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run.returncode, 1, "a fail holds the build")
            self.assertIn("::error", run.stdout)
            self.assertIn("verdict=fail", out.read_text().splitlines()[2:])

    def test_await_job_waits_for_the_aggregator_while_its_legs_run(self) -> None:
        """The aggregator is listed only once its legs finished, which takes longer than the 5 min grace."""
        clock = FakeClock()
        leg_running = [job(f"{MATRIX_JOB} leg 27 (primary)", "in_progress")]
        answers = iter([leg_running] * 30 + [[job(f"{MATRIX_JOB} leg 27 (primary)")], [job(MATRIX_JOB)]])
        ok, why = gate.await_job(lambda: next(answers), MATRIX_JOB, MARKER, 3600, clock=clock.clock, sleep=clock.sleep,
                                 interval_s=60)
        self.assertTrue(ok, why)
        answers = iter([leg_running] * 3 + [[job(f"{MATRIX_JOB} leg 27 (primary)")]] * 100)
        clock = FakeClock()
        ok, why = gate.await_job(lambda: next(answers), MATRIX_JOB, MARKER, 3600, clock=clock.clock,
                                 sleep=clock.sleep, interval_s=60)
        self.assertFalse(ok)
        self.assertIn("not in this run", why)


class _GateFixture:
    """Isolated stand-in Tart/vm.sh/df/hdiutil/ditto environment for one SequentialGateTest case."""

    def __init__(self, directory: Path, *, failing_tart: bool = False) -> None:
        self.dir = directory
        self.bin = self.dir / "bin"
        self.bin.mkdir(parents=True)
        self.log = self.dir / "calls.log"
        self.free_kb = self.dir / "free-kb"
        self.free_kb.write_text(str(300 * 1024 * 1024))
        self.verdicts = self.dir / "verdicts.json"
        self.verdicts.write_text("{}")
        stand_ins = {
            "sw_vers": "echo 27.0.1",
            "df": f'echo "Filesystem 1024-blocks Used Available Capacity Mounted"; echo "/dev/x 1 1 $(cat {self.free_kb}) 1% /"',
            "hdiutil": 'case "$1" in attach) mkdir -p "$5/cmux NIGHTLY.app";; esac; exit 0',
            "ditto": 'echo zip > "${@: -1}"',
        }
        for name, body in stand_ins.items():
            (self.bin / name).write_text(f"#!/bin/bash\n{body}\n")
            (self.bin / name).chmod(0o755)
        # tart: `pull REF` records a cached digest in this TART_HOME; `list --source oci` prints them.
        self.tart = self.dir / "tart"
        if failing_tart:
            self.tart.write_text("#!/bin/bash\nexit 1\n")
        else:
            self.tart.write_text(f"""#!/bin/bash
echo "tart $* home=$(basename "$TART_HOME")" >> {self.log}
case "$1" in
  pull) [ -f {self.dir}/pull-sleep ] && sleep "$(cat {self.dir}/pull-sleep)"; mkdir -p "$TART_HOME"; echo "${{@: -1}}" >> "$TART_HOME/cached" ;;
  list) [ "$2 $3" = "--source oci" ] && cat "$TART_HOME/cached" 2>/dev/null ;;
esac
exit 0
""")
        self.tart.chmod(0o755)
        # vm.sh: one major per call; writes matrix.json with the verdict verdicts.json names (PASS by default).
        self.vm = self.dir / "vm.sh"
        self.vm.write_text(f"""#!/bin/bash
major=""; work=""
while [ $# -gt 0 ]; do case "$1" in --majors) major=$2; shift;; --work) work=$2; shift;; esac; shift; done
echo "vm $major home=$(basename "$TART_HOME") cached=$(grep -c . "$TART_HOME/cached" 2>/dev/null)" >> {self.log}
run="$work/run"; mkdir -p "$run/$major"
if [ "$(cat {self.verdicts})" = "{{}}" ]; then
  v="PASS"
else
  v=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get(sys.argv[2], "PASS"))' {self.verdicts} "$major")
fi
echo "{{\\"$major\\": {{\\"verdict\\": \\"$v\\", \\"os\\": \\"x\\", \\"failed_steps\\": []}}}}" > "$run/matrix.json"
echo "artifacts: $run"
""")
        self.vm.chmod(0o755)
        self.dmg = self.dir / "app.dmg"
        self.dmg.write_bytes(b"dmg")
        # cmux-disk: records its call; sets free space to what reclaim-to-kb names (nothing freed when absent).
        self.reclaim_to_kb = self.dir / "reclaim-to-kb"
        self.reclaimer = self.dir / "cmux-disk"
        self.reclaimer.write_text(f"""#!/bin/bash
echo "reclaim $*" >> {self.log}
[ -f {self.reclaim_to_kb} ] && cp {self.reclaim_to_kb} {self.free_kb}
exit 0
""")
        self.reclaimer.chmod(0o755)
        self.output = ""

    def run_gate(self, *args: str, **extra: str) -> subprocess.CompletedProcess:
        runner_temp = self.dir / "runner-temp"
        runner_temp.mkdir(exist_ok=True)
        output = self.dir / "output"
        env = {"PATH": f"{self.bin}:/usr/bin:/bin", "RUNNER_TEMP": str(runner_temp), "GITHUB_OUTPUT": str(output),
               "GITHUB_STEP_SUMMARY": str(self.dir / "summary.md"), "NIGHTLY_MATRIX_TART_BIN": str(self.tart),
               "NIGHTLY_MATRIX_ROOT": str(self.dir / "root"), "NIGHTLY_MATRIX_VM_SH": str(self.vm),
               "NIGHTLY_MATRIX_RECLAIM_BIN": str(self.reclaimer), "NIGHTLY_MATRIX_FREE_DF": "1",
               "NIGHTLY_MATRIX_HOST_LABEL": "cmux-macos-vm-test", **extra}
        if output.exists():
            output.unlink()
        run = subprocess.run(["bash", str(GATE), *args, str(self.dmg)], env=env, capture_output=True, text=True,
                             timeout=120, stdin=subprocess.DEVNULL)
        self.output = output.read_text() if output.exists() else ""
        return run

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    def leg(self) -> dict:
        return json.loads((self.dir / "runner-temp/macos-matrix/leg.json").read_text())

    def run_against_api(self, waiter_status: str = "in_progress", *args: str) -> tuple[subprocess.CompletedProcess, str, list]:
        """The gate on its --artifact path against a stand-in GitHub API; the waiting signing job in `waiter_status`."""
        blob_buf = io.BytesIO()
        with zipfile.ZipFile(blob_buf, "w") as zf:
            zf.writestr("cmux-nightly-next-arm64.dmg", b"dmg")
        blob = blob_buf.getvalue()
        digest = "sha256:" + hashlib.sha256(blob).hexdigest()
        seen: list[tuple[str, str]] = []

        class Api(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def do_GET(self) -> None:  # noqa: N802
                seen.append((self.path.split("?")[0], self.headers.get("Authorization") or ""))
                if self.path.startswith("/repos/o/r/actions/runs/7/artifacts"):
                    body = json.dumps({"artifacts": [{"id": 41, "name": "macos-matrix-dmg-1", "digest": digest}]}).encode()
                elif self.path.startswith("/repos/o/r/actions/artifacts/41/zip"):
                    self.send_response(302)
                    self.send_header("Location", f"http://127.0.0.1:{self.server.server_port}/blob/41")
                    self.end_headers()
                    return
                elif self.path == "/blob/41":
                    body = blob
                else:
                    body = json.dumps({"jobs": [job("nightly-next-one", waiter_status)]}).encode()
                self.send_response(200)
                self.end_headers()
                self.wfile.write(body)

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Api)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        try:
            runner_temp = self.dir / "runner-temp"
            runner_temp.mkdir(exist_ok=True)
            output = self.dir / "output"
            env = {"PATH": f"{self.bin}:/usr/bin:/bin", "RUNNER_TEMP": str(runner_temp), "GITHUB_OUTPUT": str(output),
                   "GITHUB_STEP_SUMMARY": str(self.dir / "summary.md"), "NIGHTLY_MATRIX_TART_BIN": str(self.tart),
                   "NIGHTLY_MATRIX_ROOT": str(self.dir / "root"), "NIGHTLY_MATRIX_VM_SH": str(self.vm),
                   "GH_TOKEN": "t0ken", "GITHUB_API_URL": f"http://127.0.0.1:{server.server_port}",
                   "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "1",
                   "NIGHTLY_MATRIX_WAITER_JOB": "nightly-next-one", "NIGHTLY_MATRIX_FREE_DF": "1",
                   "NIGHTLY_MATRIX_RECLAIM_BIN": str(self.reclaimer)}
            run = subprocess.run(
                ["bash", str(GATE), *args, "--artifact", "own=macos-matrix-dmg-1,recovered=macos-matrix-dmg-recovered-1",
                 "--producers", "nightly-next-one"],
                env=env, capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL,
            )
            return run, output.read_text() if output.exists() else "", seen
        finally:
            server.shutdown()
            thread.join()
            server.server_close()


class SequentialGateTest(unittest.TestCase):
    """The gate on the VM host: one macOS at a time, fetch its pinned image, run it, delete it, then the next, and never
    fetch an image that would take the host under its free-disk floor. Runs the real script with a stand-in Tart, vm.sh,
    df, hdiutil and ditto; no VM starts."""

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="macos-matrix-gate-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        # Pre-create all fixture directories and executable stubs on the main thread before spawning workers
        # so no worker writes an executable script while another worker forks.
        # Schedule the slowest sleep-bearing cases first so they overlap with the fast cases.
        names = (
            "pull_warm_background",
            "pull_warm_disabled",
            "router_vm_slots",
            "slot_dead_takeover",
            "cached_for_next",
            "changed_pin",
            "cross_disk_floor",
            "reclaim_then_fetch",
            "image_volume_room",
            "full_image_volume",
            "host_with_room",
            "major_fails_twice",
            "single_major_leg",
            "leg_noroom",
            "live_job_inuse",
            "api_handed_over",
            "api_host_noroom",
            "api_tart_down",
            "api_no_waiter",
        )
        fixtures = {
            name: _GateFixture(base_dir / name, failing_tart=(name == "api_tart_down"))
            for name in names
        }

        def run_case(name: str):
            fx = fixtures[name]
            if name == "cached_for_next":
                run1 = fx.run_gate()
                out1, calls1 = fx.output, fx.calls()
                cached_dirs = sorted(p.name for p in (fx.dir / "root/cache").glob("*"))
                if fx.log.exists():
                    fx.log.unlink()
                run2 = fx.run_gate()
                return name, (run1, out1, calls1, cached_dirs, run2, fx.output, fx.calls())
            if name == "pull_warm_background":
                (fx.dir / "pull-sleep").write_text("3")
                run1 = fx.run_gate("--majors", "26", NIGHTLY_MATRIX_PULL_SECONDS="1", NIGHTLY_MATRIX_LEG="fallback")
                out1, leg1 = fx.output, fx.leg()
                root = fx.dir / "root"
                warming_now = (root / "warming/26").exists()
                inuse_now = bool(list((root / "inuse").glob("26@*")))
                for _ in range(200):
                    if not (root / "warming/26").exists():
                        break
                    time.sleep(0.1)
                warming_after = (root / "warming/26").exists()
                warm_log = (root / "warm-26.log").read_text() if (root / "warm-26.log").exists() else ""
                cached_26 = (root / "cache/26/cached").read_text().split() if (root / "cache/26/cached").exists() else []
                (fx.dir / "pull-sleep").unlink()
                if fx.log.exists():
                    fx.log.unlink()
                run2 = fx.run_gate("--majors", "26")
                out2, calls2 = fx.output, fx.calls()
                return name, (run1, out1, leg1, warming_now, inuse_now, warming_after, warm_log, cached_26,
                              run2, out2, calls2)
            if name == "pull_warm_disabled":
                root = fx.dir / "root"
                (fx.dir / "pull-sleep").write_text("3")
                run3 = fx.run_gate("--majors", "26", NIGHTLY_MATRIX_PULL_SECONDS="1", NIGHTLY_MATRIX_LEG="fallback",
                                   NIGHTLY_MATRIX_WARM_SECONDS="0")
                return name, (run3, fx.output, (root / "cache/26").exists())
            if name == "changed_pin":
                home = fx.dir / "root/cache/15"
                home.mkdir(parents=True)
                (home / "cached").write_text("ghcr.io/cirruslabs/macos-sequoia-base@sha256:" + "0" * 64 + "\n")
                stale = fx.dir / "root/cache/13"  # a major images.json no longer names
                stale.mkdir(parents=True)
                run = fx.run_gate()
                return name, (run, stale.exists(), (home / "cached").read_text().split())
            if name == "cross_disk_floor":
                fx.free_kb.write_text(str(110 * 1024 * 1024))
                run = fx.run_gate()
                return name, (run, fx.output, fx.calls())
            if name == "reclaim_then_fetch":
                fx.free_kb.write_text(str(135 * 10**9 // 1024))
                fx.reclaim_to_kb.write_text(str(300 * 1024 * 1024))
                run = fx.run_gate()
                return name, (run, fx.output, fx.calls())
            if name == "image_volume_room":
                volume = fx.dir / "vol"
                (volume / "cmux-macos-matrix").mkdir(parents=True)
                fx.free_kb.write_text(str(60 * 1024 * 1024))
                run = fx.run_gate(NIGHTLY_MATRIX_ROOT=str(volume / "cmux-macos-matrix"), NIGHTLY_MATRIX_IMAGE_VOLUME=str(volume))
                return name, (run, fx.output, fx.calls())
            if name == "full_image_volume":
                volume = fx.dir / "vol"
                (volume / "cmux-macos-matrix").mkdir(parents=True)
                fx.free_kb.write_text(str(10 * 1024 * 1024))
                run = fx.run_gate(NIGHTLY_MATRIX_ROOT=str(volume / "cmux-macos-matrix"), NIGHTLY_MATRIX_IMAGE_VOLUME=str(volume))
                return name, (run, fx.output, fx.calls())
            if name == "host_with_room":
                run = fx.run_gate()
                return name, (run, fx.calls())
            if name == "major_fails_twice":
                fx.verdicts.write_text(json.dumps({"15": "FAIL"}))
                run = fx.run_gate()
                return name, (run, fx.calls())
            if name == "single_major_leg":
                run = fx.run_gate("--majors", "15")
                return name, (run, fx.output, fx.calls(), fx.leg(),
                              list((fx.dir / "root/inuse").iterdir()), list((fx.dir / "root/slots").iterdir()))
            if name == "leg_noroom":
                fx.free_kb.write_text(str(110 * 1024 * 1024))
                run1 = fx.run_gate("--majors", "26")
                out1, calls1, leg1 = fx.output, fx.calls(), fx.leg()
                run2 = fx.run_gate()
                return name, (run1, out1, calls1, leg1, run2, fx.output)
            if name == "slot_dead_takeover":
                slots = fx.dir / "root/slots"
                live = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL)
                try:
                    (slots / "vm1").mkdir(parents=True)
                    (slots / "vm1/pid").write_text(str(live.pid))
                    run1 = fx.run_gate("--majors", "15", NIGHTLY_MATRIX_VM_SLOTS="1", NIGHTLY_MATRIX_SLOT_WAIT_SECONDS="1")
                    out1, calls1, holder_pid = fx.output, fx.calls(), (slots / "vm1/pid").read_text()
                finally:
                    if live.poll() is None:
                        live.kill()
                    live.wait()
                # A wait of 0: the dead holder's slot is taken in the pass that frees it, never left for a deadline check
                # that a tick of SECONDS already crossed (the noroom of cmux-infra run 48358880840).
                # short knob: 0 skips the slot wait: the dead holder slot is taken in the pass that frees it, no bound on a real call.
                run2 = fx.run_gate("--majors", "15", NIGHTLY_MATRIX_VM_SLOTS="1", NIGHTLY_MATRIX_SLOT_WAIT_SECONDS="0")
                return name, (run1, out1, calls1, holder_pid, str(live.pid), run2, fx.output)
            if name == "router_vm_slots":
                slots = fx.dir / "root/slots"
                live = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL)
                try:
                    (slots / "vm1").mkdir(parents=True)
                    (slots / "vm1/pid").write_text(str(live.pid))
                    run1 = fx.run_gate("--majors", "15", NIGHTLY_MATRIX_VM_SLOTS="2", NIGHTLY_MATRIX_SLOT_WAIT_SECONDS="1")
                    out1 = fx.output
                    run2 = fx.run_gate("--majors", "15", NIGHTLY_MATRIX_VM_SLOTS="1", NIGHTLY_MATRIX_SLOT_WAIT_SECONDS="1")
                    out2 = fx.output
                finally:
                    if live.poll() is None:
                        live.kill()
                    live.wait()
                return name, (run1, out1, run2, out2)
            if name == "live_job_inuse":
                live = subprocess.Popen(["sleep", "60"], stdin=subprocess.DEVNULL)
                try:
                    pulling = fx.dir / "root/cache/14"  # a cut-looking home: no finished pull of its pin yet
                    pulling.mkdir(parents=True)
                    (pulling / "partial").write_text("x")
                    (fx.dir / "root/inuse").mkdir(parents=True)
                    (fx.dir / "root/inuse" / f"14@{live.pid}").write_text("")
                    dead = fx.dir / "root/cache/13"  # no live user: swept
                    dead.mkdir(parents=True)
                    (fx.dir / "root/inuse/13@999999").write_text("")
                    fx.free_kb.write_text(str(110 * 1024 * 1024))
                    run = fx.run_gate("--majors", "15")
                    return name, (run, pulling.exists(), (pulling / "partial").exists(), dead.exists(),
                                  (fx.dir / "root/inuse/13@999999").exists(), fx.output, fx.calls())
                finally:
                    if live.poll() is None:
                        live.kill()
                    live.wait()
            if name == "api_handed_over":
                run, out, seen = fx.run_against_api()
                return name, (run, out, seen, (fx.dir / "runner-temp/macos-matrix/dmg").exists())
            if name == "api_host_noroom":
                fx.free_kb.write_text(str(110 * 1024 * 1024))
                run, out, seen = fx.run_against_api("in_progress", "--majors", "26")
                return name, (run, out, seen)
            if name == "api_tart_down":
                run, out, seen = fx.run_against_api("in_progress", "--majors", "26")
                return name, (run, out, seen)
            if name == "api_no_waiter":
                run, out, _ = fx.run_against_api(waiter_status="completed")
                return name, (run, out, fx.log.read_text() if fx.log.exists() else "")
            raise AssertionError(f"unknown case {name}")

        cls._cases = {}
        workers = min(len(names), 10, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for name, outcome in pool.map(run_case, names):
                cls._cases[name] = outcome

    def test_each_macos_is_fetched_once_and_its_image_stays_cached_for_the_next_nightly(self) -> None:
        """Leo, 2026-12-03: keep the pinned images on the VM host and clone them per run, instead of a 34.7 GB, 13.5 min
        download per version per night."""
        run1, out1, calls1, cached_dirs, run2, out2, calls2 = self._cases["cached_for_next"]
        self.assertEqual(run1.returncode, 0, run1.stdout + run1.stderr)
        self.assertIn("verdict=pass", out1)
        majors = [i["major"] for i in json.loads(IMAGES.read_text())["images"]]
        # The largest image first (it comes down while the build is still signed), then the rest by size.
        majors.sort(key=lambda m: -gate.need_gb(IMAGES, m))
        self.assertEqual(majors[0], "27")
        events = [c.split()[1] for c in calls1 if c.startswith("vm ") or c.startswith("tart pull")]
        # pull, run, pull, run...: each image comes down once, the largest first.
        self.assertEqual(events, [e for m in majors for e in ("pull", m)])
        for line in (c for c in calls1 if c.startswith("vm ")):
            self.assertIn("cached=1", line, "each run sees only its own image")
        self.assertEqual(cached_dirs, sorted(majors), "the pinned images stay cached")
        # The next nightly fetches nothing: every major runs on its cached image.
        self.assertEqual(run2.returncode, 0, run2.stdout + run2.stderr)
        self.assertIn("verdict=pass", out2)
        self.assertFalse(any(c.startswith("tart pull") for c in calls2), calls2)
        self.assertEqual(sorted(c.split()[1] for c in calls2 if c.startswith("vm ")), sorted(majors))

    def test_a_changed_pin_or_a_cut_pull_is_deleted_and_fetched_again(self) -> None:
        run, stale_exists, cached_15 = self._cases["changed_pin"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertFalse(stale_exists)
        pinned = next(i for i in json.loads(IMAGES.read_text())["images"] if i["major"] == "15")
        self.assertEqual(cached_15, [f"{pinned['ref']}@{pinned['digest']}"])

    def test_a_fetch_that_would_cross_the_disk_floor_is_refused_and_holds_the_build(self) -> None:
        run, output, calls = self._cases["cross_disk_floor"]
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertNotIn("tart pull", "\n".join(calls))
        self.assertIn("floor", run.stdout)
        self.assertNotIn("verdict=pass", output)
        self.assertTrue(any(c.startswith("reclaim --pressure --apply --need ") for c in calls),
                        "the host's reclaimer was asked for room before the fetch was refused")

    def test_a_host_short_of_the_floor_makes_room_then_fetches(self) -> None:
        """Run 47187656696 (2026-12-03): lead-mac-2 had 135 GB free, 8 GB short of macOS 27's 43 GB image plus
        the 100 GB floor; the gate refused it without asking the host's reclaimer, and the nightly was not published."""
        run, output, calls = self._cases["reclaim_then_fetch"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=pass", output)
        first_reclaim = next(i for i, c in enumerate(calls) if c.startswith("reclaim "))
        first_pull = next(i for i, c in enumerate(calls) if c.startswith("tart pull"))
        self.assertLess(first_reclaim, first_pull, calls)
        need = gate.need_gb(IMAGES, "27")
        self.assertEqual(calls[first_reclaim], f"reclaim --pressure --apply --need {need + 100}")

    def test_the_image_volume_is_counted_by_its_own_room_not_the_data_volumes_floor(self) -> None:
        """hq mini-ops/ops/vm-image-volume.sh: the VM image cache has its own quota volume. A cache there needs the
        image's size free on the volume, not the 100 GB floor of the data volume (Leo, 2026-12-04: "ok then")."""
        run, output, calls = self._cases["image_volume_room"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=pass", output)
        self.assertFalse(any(c.startswith("reclaim ") for c in calls), "the data volume's reclaimer is not asked")

    def test_a_full_image_volume_is_refused_naming_the_volume(self) -> None:
        run, output, calls = self._cases["full_image_volume"]
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("VM image volume", run.stdout)
        self.assertNotIn("tart pull", "\n".join(calls))
        self.assertFalse(any(c.startswith("reclaim ") for c in calls))

    def test_a_host_with_room_asks_no_reclaimer(self) -> None:
        run, calls = self._cases["host_with_room"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertFalse(any(c.startswith("reclaim ") for c in calls))

    def test_a_major_that_fails_twice_holds_the_build_and_is_run_again_before_its_image_goes(self) -> None:
        run, calls = self._cases["major_fails_twice"]
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn("::error", run.stdout)
        runs_15 = [i for i, c in enumerate(calls) if c.startswith("vm 15 ")]
        self.assertEqual(len(runs_15), 2, calls)
        self.assertFalse(any(c.startswith("tart pull") for c in calls[runs_15[0]:runs_15[1]]), "attempt 2 reuses the image")

    def test_majors_checks_only_the_named_major_and_writes_its_leg(self) -> None:
        run, output, calls, leg, inuse_items, slot_items = self._cases["single_major_leg"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=pass", output)
        self.assertEqual([c.split()[1] for c in calls if c.startswith("vm ")], ["15"])
        self.assertEqual([c for c in calls if c.startswith("tart pull")][0].split("@")[0],
                         "tart pull --concurrency 4 ghcr.io/cirruslabs/macos-sequoia-base")
        self.assertEqual((leg["major"], leg["host"], leg["leg"], leg["verdict"]), ("15", "cmux-macos-vm-test", "primary", "pass"))
        self.assertEqual(inuse_items, [], "its in-use marker goes with it")
        self.assertEqual(slot_items, [], "its slots go with it")

    def test_a_leg_with_no_room_says_noroom_so_another_host_takes_it(self) -> None:
        """The failover trigger: an image that would cross the floor even after eviction and the reclaimer is the
        host's problem, not the build's."""
        run1, out1, calls1, leg1, run2, out2 = self._cases["leg_noroom"]
        self.assertEqual(run1.returncode, 0, run1.stdout + run1.stderr)
        self.assertIn("verdict=noroom", out1)
        self.assertNotIn("tart pull", "\n".join(calls1))
        self.assertEqual((leg1["major"], leg1["verdict"]), ("26", "noroom"))
        self.assertIn("floor", leg1["reason"])
        # The whole matrix on one host (no --majors) has no fallback: it still holds the build.
        self.assertEqual(run2.returncode, 1, run2.stdout + run2.stderr)
        self.assertIn("verdict=noroom", out2)

    def test_a_pull_its_bound_cuts_is_noroom_and_goes_on_to_warm_the_host_for_the_next_run(self) -> None:
        """2026-12-16 (runs 49652413124, 49685353712): macOS 26's fallback host pulled at 1 to 4 MB/s, each leg cut its
        26.9 GB pull at 1200 s and deleted it, so every night began at 0% and the leg failed 9 nights of 13. A cut pull
        is the host's problem (noroom, exit 0) and goes on outside the job, so the next leg there finds it cached."""
        (run1, out1, leg1, warming_now, inuse_now, warming_after, warm_log, cached_26,
         run2, out2, calls2) = self._cases["pull_warm_background"]
        run3, out3, cache_26_after_off = self._cases["pull_warm_disabled"]
        self.assertEqual(run1.returncode, 0, run1.stdout + run1.stderr)
        self.assertIn("verdict=noroom", out1)
        self.assertEqual((leg1["major"], leg1["leg"], leg1["verdict"]), ("26", "fallback", "noroom"))
        self.assertIn("in the background", leg1["reason"])
        self.assertTrue(warming_now, "the warm runs on after the leg ended")
        self.assertTrue(inuse_now, "and marks its major in use, so no gate sweeps it")
        self.assertFalse(warming_after, warm_log)
        self.assertIn("done", warm_log)
        pinned = next(i for i in json.loads(IMAGES.read_text())["images"] if i["major"] == "26")
        self.assertEqual(cached_26, [f"{pinned['ref']}@{pinned['digest']}"])
        # The next leg routed here checks on the warmed image and fetches nothing.
        self.assertEqual(run2.returncode, 0, run2.stdout + run2.stderr)
        self.assertIn("verdict=pass", out2)
        self.assertFalse(any(c.startswith("tart pull") for c in calls2), calls2)
        # Off (NIGHTLY_MATRIX_WARM_SECONDS=0): a cut pull is deleted and cannot-run, as before.
        self.assertEqual(run3.returncode, 1, run3.stdout + run3.stderr)
        self.assertIn("verdict=cannot-run", out3)
        self.assertFalse(cache_26_after_off)

    def test_no_free_vm_slot_is_noroom_and_a_dead_holders_slot_is_taken_over(self) -> None:
        run1, out1, calls1, holder_pid, live_pid, run2, out2 = self._cases["slot_dead_takeover"]
        self.assertEqual(run1.returncode, 0, run1.stdout + run1.stderr)
        self.assertIn("verdict=noroom", out1)
        self.assertFalse(any(c.startswith("vm ") for c in calls1))
        self.assertEqual(holder_pid, live_pid, "a live holder's slot is never taken")
        self.assertEqual(run2.returncode, 0, run2.stdout + run2.stderr)
        self.assertIn("verdict=pass", out2)

    def test_the_routers_vm_slots_bound_the_vms_on_a_host(self) -> None:
        run1, out1, run2, out2 = self._cases["router_vm_slots"]
        # Two slots (the label has two online runners): one held, the other free.
        self.assertIn("verdict=pass", out1, run1.stdout + run1.stderr)
        # One slot, held.
        self.assertIn("verdict=noroom", out2, run2.stdout + run2.stderr)

    def test_a_major_a_live_job_uses_is_never_swept_or_evicted(self) -> None:
        """Two legs share a host: one job's startup sweep and LRU eviction never take the image (or a pull in
        progress) of a major another live job on the host uses."""
        run, pulling_exists, partial_exists, dead_exists, dead_marker_exists, output, calls = self._cases["live_job_inuse"]
        self.assertTrue(pulling_exists, run.stdout + run.stderr)
        self.assertTrue(partial_exists)
        self.assertFalse(dead_exists)
        self.assertFalse(dead_marker_exists, "a dead job's marker goes")
        self.assertIn("verdict=noroom", output)
        self.assertFalse(any("home=14" in c and ("delete" in c or "stop" in c) for c in calls))

    def test_the_gate_is_a_shell_script_that_parses(self) -> None:
        subprocess.run(["bash", "-n", str(GATE)], check=True, stdin=subprocess.DEVNULL, timeout=30)

    def test_the_handed_over_dmg_is_fetched_with_the_token_and_checked(self) -> None:
        """The job's path: wait for the artifact, download it (the token goes to the API only, never to the storage
        host), check it, and say which build was checked. The signing guard unsets GH_TOKEN before any app code, so
        the GitHub reads must not depend on the environment after it."""
        run, out, seen, dmg_dir_exists = self._cases["api_handed_over"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=pass", out)
        self.assertIn("checked=own", out)
        api_calls = [auth for path, auth in seen if not path.startswith("/blob/")]
        self.assertTrue(api_calls)
        self.assertTrue(all(auth == "Bearer t0ken" for auth in api_calls), seen)
        self.assertEqual([auth for path, auth in seen if path.startswith("/blob/")], [""], "no token to the storage host")
        self.assertFalse(dmg_dir_exists, "the DMG is not part of the evidence")

    def test_a_host_without_room_says_noroom_before_the_dmg_wait(self) -> None:
        """Host preflight (2026-12-03, runs 47187656696..47231628853): a host short of disk said so only after the DMG
        came, so every nightly waited out its build to learn it. The leg now ends noroom before it asks for the DMG."""
        run, out, seen = self._cases["api_host_noroom"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=noroom", out)
        self.assertIn("host preflight", run.stdout)
        self.assertFalse([path for path, _ in seen if "/artifacts" in path], "no DMG wait after a failed preflight")

    def test_a_host_whose_tart_does_not_answer_cannot_run_before_the_dmg_wait(self) -> None:
        run, out, seen = self._cases["api_tart_down"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=cannot-run", out)
        self.assertFalse([path for path, _ in seen if "/artifacts" in path], "no DMG wait after a failed preflight")

    def test_a_job_nobody_waits_for_any_more_fetches_nothing(self) -> None:
        """A matrix job that got the host after its signing job stopped waiting (it queued behind another run's)
        downloads no image: nobody would read the verdict."""
        run, out, log_text = self._cases["api_no_waiter"]
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn("verdict=none", out)
        self.assertNotIn("pull", log_text)


class MatrixJobWiringTest(unittest.TestCase):
    """The VMs run in their own job on the VM host; the signing Macs only hand over the DMG and wait for the verdict."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = yaml.safe_load(NIGHTLY.read_text(encoding="utf-8"))["jobs"]

    def steps(self, name: str) -> tuple[list, list]:
        steps = self.jobs[name]["steps"]
        return steps, [s.get("name") for s in steps]

    def test_each_major_runs_as_a_leg_on_its_pool_host_and_a_fallback_leg_retries_it(self) -> None:
        """Leo, 2026-12-04: "A host problem why dont we move them to more macs too?" Each major is a leg on the host
        runner-preflight routed it to; a leg with no room runs again on its fallback host; the aggregator decides."""
        self.assertEqual(self.jobs[LEG_JOB]["steps"], self.jobs[FALLBACK_JOB]["steps"], "one step list, two matrices")
        for name, outputs in ((LEG_JOB, "needs.runner-preflight.outputs.vm_host_"),
                              (FALLBACK_JOB, "needs.macos-matrix-retry-route.outputs.host_")):
            with self.subTest(job=name):
                leg = self.jobs[name]
                # The leg's label as a placement job's output by its index (the single-host-fallbacks check settles
                # that; it cannot settle matrix.host), one branch per leg nightly_runner_preflight can place.
                self.assertEqual(workflow_jobs.runs_on(leg), "${{ " + " || ".join(
                    f"matrix.i == {i} && {outputs}{i}" for i in range(preflight.VM_LEGS_MAX)) + " }}")
                producer = "runner-preflight" if name == LEG_JOB else "macos-matrix-retry-route"
                for i in range(preflight.VM_LEGS_MAX):
                    self.assertIn(f"{outputs.split('.')[-1]}{i}", self.jobs[producer]["outputs"])
                self.assertFalse(leg["strategy"]["fail-fast"])
                self.assertNotIn("concurrency", leg, "the gate's own VM slots share a host, not one job per host")
                self.assertNotIn("nightly-next-one", leg["needs"], "it runs beside the signing job, not after it")
                self.assertTrue(str(leg["name"]).startswith(f"{MATRIX_JOB} "), "await-job waits while a leg runs")
                steps, names = self.steps(name)
                check = next(s for s in steps if "macos-matrix-gate.sh" in str(s.get("run", "")))
                self.assertIn("--majors \"$MAJOR\"", check["run"])
                self.assertEqual(check["env"]["NIGHTLY_MATRIX_LEG"], "${{ matrix.leg }}")
                self.assertEqual(check["env"]["NIGHTLY_MATRIX_VM_SLOTS"], "${{ matrix.slots }}")
                self.assertEqual(check["env"]["NIGHTLY_MATRIX_HOST_LABEL"], "${{ matrix.host }}")
                self.assertEqual(check["env"]["MAJOR"], "${{ matrix.major }}")
                self.assertIn(ARTIFACT, str(check.get("env", {})) + check["run"])
                self.assertNotIn("continue-on-error", check)
                uploads = [s for s in steps if "upload-artifact" in str(s.get("uses", ""))]
                self.assertEqual({u["with"]["name"] for u in uploads},
                                 {"macos-matrix-${{ github.run_attempt }}-${{ matrix.major }}-${{ matrix.leg }}",
                                  "macos-matrix-leg-${{ github.run_attempt }}-${{ matrix.major }}-${{ matrix.leg }}"})
                for u in uploads:
                    self.assertEqual(u["if"], "always()", "hashFiles() sees only the workspace, never runner.temp")
                bounds = int(check["env"]["NIGHTLY_MATRIX_DMG_WAIT_MINUTES"]) + int(check["env"]["NIGHTLY_MATRIX_SECONDS"]) // 60
                self.assertGreaterEqual(check["timeout-minutes"], bounds + 5)
                self.assertGreaterEqual(leg["timeout-minutes"], check["timeout-minutes"] + 5)
        primary = self.jobs[LEG_JOB]
        self.assertEqual(primary["strategy"]["matrix"]["include"], "${{ fromJSON(needs.runner-preflight.outputs.vm_route) }}")
        self.assertIn("needs.runner-preflight.outputs.vm_host != 'offline'", primary["if"],
                      "no online pool host skips the legs instead of leaving them queued for a day")
        self.assertEqual(self.jobs["runner-preflight"]["outputs"]["vm_route"], "${{ steps.census.outputs.vm_route }}")
        self.assertEqual(self.jobs[FALLBACK_JOB]["strategy"]["matrix"]["include"],
                         "${{ fromJSON(needs.macos-matrix-retry-route.outputs.retry) }}")
        self.assertIn("!= '[]'", self.jobs[FALLBACK_JOB]["if"])
        route = self.jobs["macos-matrix-retry-route"]
        self.assertIn(LEG_JOB, route["needs"])
        self.assertIn("always()", route["if"])
        self.assertIn("retry-route", str(route["steps"]))

    def test_the_aggregator_keeps_the_verdict_and_the_marker(self) -> None:
        matrix = self.jobs[MATRIX_JOB]
        for need in (LEG_JOB, "macos-matrix-retry-route", FALLBACK_JOB, "runner-preflight"):
            self.assertIn(need, matrix["needs"])
        self.assertTrue(matrix["if"].startswith("!cancelled() && "), "it runs after a leg failed, to say why")
        self.assertIn("needs.runner-preflight.outputs.vm_host != 'offline'", matrix["if"])
        # A cheap runner: the Nightly's own control runner (*nightly-control-runner: owned, nightly-only, no secrets),
        # never the saturated xl pool (cmux#79668, tests/test_nightly_light_jobs_not_xl.py). The anchor is compared
        # where it is defined, whichever job carries it (runner-preflight until cmux#80773 moved it to
        # nightly-handoff-gate's runner_label), so a move of the anchor is no red and a different expression is.
        anchors = [line.split("&nightly-control-runner ", 1)[1].strip() for line in NIGHTLY.read_text().splitlines()
                   if "&nightly-control-runner " in line]
        defined = [value for value in anchors if gh_expressions.EXPRESSION.fullmatch(value)]
        self.assertEqual(len(defined), 1, "one *nightly-control-runner anchor")
        runs_on = workflow_jobs.runs_on(matrix)
        self.assertEqual(runs_on, defined[0], "a cheap runner")
        self.assertIn("CI_NIGHTLY_ONLY_RUNNER", runs_on)
        self.assertNotIn("cmux-need-xl", runs_on)
        steps, names = self.steps(MATRIX_JOB)
        agg = next(s for s in steps if "aggregate" in str(s.get("run", "")))
        self.assertEqual(agg["id"], "matrix")
        self.assertIn('--github-output "$GITHUB_OUTPUT"', agg["run"])
        self.assertEqual(matrix["outputs"]["verdict"], "${{ steps.matrix.outputs.verdict }}")
        self.assertEqual(matrix["outputs"]["checked"], "${{ steps.matrix.outputs.checked }}")
        marker = steps[names.index(MARKER)]
        self.assertIn("verdict == 'pass'", marker["if"])
        self.assertNotIn("always()", marker["if"])

    def test_no_signing_mac_runs_a_vm(self) -> None:
        for name in VERIFY_JOBS:
            steps, names = self.steps(name)
            self.assertNotIn(STEP, names, name)
            self.assertFalse(any("macos-matrix-gate.sh" in str(s.get("run", "")) for s in steps), name)

    def test_only_blocking_one_job_legs_stop_when_signing_finishes(self) -> None:
        steps, _ = self.steps(LEG_JOB)
        check = next(s for s in steps if "macos-matrix-gate.sh" in str(s.get("run", "")))
        waiter = check["env"]["NIGHTLY_MATRIX_WAITER_JOB"]
        for one_job, blocks, expected in (
            ("true", "", ""),
            ("true", "1", "nightly-next-one"),
            ("false", "", ""),
            ("false", "1", ""),
        ):
            with self.subTest(one_job=one_job, blocks=blocks):
                self.assertEqual(evaluate(waiter, {
                    "needs.decide.outputs.one_job": one_job,
                    "vars.MACOS_MATRIX_BLOCKS": blocks,
                }), expected)

    def test_each_verify_path_hands_over_the_dmg_it_publishes(self) -> None:
        for name, dmg, artifact in (("nightly-next-one", "final-dmg/", ARTIFACT),
                                    ("verify-final-dmg-nightly", "final-dmg/", ARTIFACT),
                                    ("verify-recovered-nightly-next", "recovered/", RECOVERED_ARTIFACT)):
            steps, names = self.steps(name)
            hand = steps[names.index(HANDOFF)]
            self.assertEqual(hand["with"]["name"], artifact, name)
            self.assertIn(dmg, hand["with"]["path"], name)
            # A failed handoff still fails the job: a soft first try is followed by its retry
            # (tests/test_nightly_artifact_uploads_retry.py), which is not soft.
            if hand.get("continue-on-error"):
                retry = steps[names.index(HANDOFF) + 1]
                self.assertIn(f"steps.{hand['id']}.outcome == 'failure'", retry["if"], name)
                self.assertEqual(retry["with"]["name"], artifact, name)
                self.assertNotIn("continue-on-error", retry, name)
            verify = next(i for i, n in enumerate(names) if n and n.startswith("Verify ") and "DMG artifact" in n)
            self.assertLess(verify, names.index(HANDOFF), name)

    def test_the_signing_job_waits_for_a_pass_before_any_key_or_publish_step(self) -> None:
        steps, names = self.steps("nightly-next-one")
        wait = names.index(WAIT)
        step = steps[wait]
        self.assertIn("await-job", step["run"])
        self.assertIn(MATRIX_JOB, step["run"])
        self.assertNotIn("continue-on-error", step)
        # cmux#73956 and the daily matrix (Leo: "we can just put those like in daily or so instead of e ery nightly
        # run"): signing waits on the matrix only when vars.MACOS_MATRIX_BLOCKS is set, and a not-due skip is no hold.
        self.assertEqual(step["if"], "needs.decide.outputs.should_publish == 'true' && !env.LEFT_SLOT && "
                         "vars.MACOS_MATRIX_BLOCKS", "it runs whenever this job may publish and the matrix blocks")
        self.assertIn("--daily", step["run"])
        self.assertLess(names.index(HANDOFF), wait)
        self.assertLess(wait, names.index("Refuse stray processes before the Sparkle key"))
        publish = [i for i, n in enumerate(names) if n and (n.startswith("Publish ") or n == "Upload nightly-next appcasts to R2")]
        self.assertTrue(publish)
        for i in publish:
            self.assertLess(wait, i, names[i])
            condition = str(steps[i].get("if", ""))
            self.assertNotRegex(condition, r"always\(\)|failure\(\)|!cancelled\(\)",
                                f"{names[i]} must be skipped once the wait failed")
            self.assertIn("needs.decide.outputs.should_publish == 'true'", condition,
                          f"{names[i]} must not run when the wait was skipped")

    def test_only_the_proven_skip_disables_the_one_job_handoff(self) -> None:
        steps, names = self.steps("nightly-next-one")
        probe = next(s for s in steps if s.get("id") == "matrix-dmg-consumer")
        self.assertTrue(probe["continue-on-error"])
        self.assertIn("artifact-consumer-skipped --job 'macos-matrix-nightly dmg wait'", probe["run"])
        self.assertLess(steps.index(probe), names.index(HANDOFF))
        self.assertEqual(steps[names.index(HANDOFF)]["if"],
                         "${{ !env.LEFT_SLOT && steps.matrix-dmg-consumer.outputs.skipped != 'true' }}")
        wait = self.jobs["macos-matrix-dmg"]
        self.assertIn("macos-matrix-dmg", self.jobs[LEG_JOB]["needs"])
        self.assertEqual(wait["if"], self.jobs[LEG_JOB]["if"])
        self.assertNotIn("macos-matrix-dmg", self.jobs["nightly-next-one"]["needs"])

    def test_publish_nightly_publishes_a_nightly_next_build_only_on_a_pass(self) -> None:
        publish = self.jobs["publish-nightly"]
        self.assertIn(MATRIX_JOB, publish["needs"])
        built = {"needs.decide.result": "success", "needs.decide.outputs.should_build": "true",
                 "needs.decide.outputs.should_publish": "true",
                 "github.event_name": "push", "needs.build-sign-notarize-nightly.result": "success",
                 "needs.verify-signed-nightly.result": "success", "needs.verify-final-dmg-nightly.result": "success"}

        def publishes(track: str, result: str, verdict: str, blocks: str = "1") -> bool:
            return bool(evaluate(publish["if"], {**built, "needs.decide.outputs.track": track,
                                                 f"needs.{MATRIX_JOB}.result": result,
                                                 f"needs.{MATRIX_JOB}.outputs.verdict": verdict,
                                                 "vars.MACOS_MATRIX_BLOCKS": blocks}))

        # By default (vars.MACOS_MATRIX_BLOCKS unset, cmux#73956) the matrix never holds a publish: it runs daily.
        for result, verdict in (("failure", "fail"), ("skipped", ""), ("", "")):
            self.assertTrue(publishes("nightly-next", result, verdict, blocks=""), (result, verdict))
        # With it set, the wiring below holds: only a pass publishes.

        self.assertTrue(publishes("nightly-next", "success", "pass"))
        self.assertFalse(publishes("nightly-next", "failure", "fail"))
        self.assertFalse(publishes("nightly-next", "success", ""), "a job that checked nothing is not a pass")
        self.assertFalse(publishes("nightly-next", "skipped", ""), "a skipped matrix job is not a pass")
        self.assertFalse(publishes("nightly-next", "", ""), "a missing matrix job is not a pass")
        self.assertFalse(publishes("nightly-next", "cancelled", ""))
        self.assertTrue(publishes("nightly", "skipped", ""), "the classic nightly has no cmux NEXT matrix")
        steps, names = self.steps("publish-nightly")
        check = steps[names.index("Refuse a build the macOS matrix did not check")]
        self.assertLess(names.index("Select the build to publish"), names.index(check["name"]))
        self.assertEqual(check["env"]["CHECKED"], f"${{{{ needs.{MATRIX_JOB}.outputs.checked }}}}")
        self.assertEqual(check["env"]["SOURCE"], "${{ steps.source.outputs.source }}")
        first_publish = min(i for i, n in enumerate(names) if n and n.startswith("Publish ") and n != check["name"])
        self.assertLess(names.index(check["name"]), first_publish)
        for checked, source, ok in (("own", "own", 0), ("own", "recovered", 1), ("", "own", 1), ("recovered", "recovered", 0)):
            run = subprocess.run(["bash", "-c", check["run"]], env={"CHECKED": checked, "SOURCE": source, "PATH": "/usr/bin:/bin"},
                                 capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run.returncode, ok, (checked, source))

    def test_the_wait_covers_the_whole_check(self) -> None:
        """The signing job waits longer than the matrix job's check takes once it has the DMG, so a slow pass is never
        cut; both fit inside their jobs."""
        steps, names = self.steps("nightly-next-one")
        hold = int(re.search(r"--hold-minutes (\d+)", steps[names.index(WAIT)]["run"]).group(1))
        check = next(s for s in self.jobs[LEG_JOB]["steps"] if "macos-matrix-gate.sh" in str(s.get("run", "")))
        self.assertGreaterEqual(hold * 60, int(check["env"]["NIGHTLY_MATRIX_SECONDS"]) + 600)
        self.assertLessEqual(hold + 60, int(self.jobs["nightly-next-one"]["timeout-minutes"]))

    def test_the_gate_reaps_the_clone_of_every_pinned_image(self) -> None:
        """vm.sh names a clone fuzz-<major>-<pid>; the 14.0 floor's name has a dot, and a clone left behind holds
        disk on the VM host."""
        pattern = re.search(r"grep -E '(\^fuzz-[^']+)'", GATE.read_text(encoding="utf-8")).group(1)
        for image in json.loads(IMAGES.read_text())["images"]:
            self.assertRegex(f"fuzz-{image['major']}-48213", pattern)
        self.assertNotRegex("fuzz-14-48213-copy", pattern)




class DailyMatrix(unittest.TestCase):
    """Leo, 2026-12-04: "we can just put those like in daily or so instead of e ery nightly run"."""

    def _gate(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("macos_matrix_gate_daily", ROOT / "scripts/ci/macos_matrix_gate.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_due_when_no_run_today_checked(self):
        gate = self._gate()
        runs = [{"id": 1}, {"id": 2}]
        jobs = {1: [{"name": "macos-matrix-nightly", "status": "completed", "conclusion": "skipped"}], 2: []}
        self.assertTrue(gate.due(runs, lambda r: jobs[r], "macos-matrix-nightly", "3")[0])

    def test_not_due_after_a_pass_or_fail_or_running(self):
        gate = self._gate()
        # Each is a run's job as the REST API lists it (name, status, conclusion), not a workflow job.
        for status, conclusion in (("completed", "success"), ("completed", "failure"), ("in_progress", None)):
            api_record = {"name": "macos-matrix-nightly", "status": status, "conclusion": conclusion}
            runs = [{"id": 7}]
            jobs = {7: [api_record]}
            self.assertFalse(gate.due(runs, lambda r: jobs[r], "macos-matrix-nightly", "8")[0], api_record)

    def test_own_run_and_cancelled_do_not_count(self):
        gate = self._gate()
        runs = [{"id": 8}, {"id": 9}]
        jobs = {8: [{"name": "macos-matrix-nightly", "status": "in_progress"}],
                9: [{"name": "macos-matrix-nightly", "status": "completed", "conclusion": "cancelled"}]}
        self.assertTrue(gate.due(runs, lambda r: jobs[r], "macos-matrix-nightly", "8")[0])

    def test_a_leg_or_a_running_dmg_wait_holds_the_day(self):
        # Leo, 2026-12-06: "WHY IS EVERYTHING RUNNING EVERY FUCKING BUILD": the aggregate is not running while the
        # legs run, so the legs and the DMG wait count too.
        gate = self._gate()
        for job in ({"name": "macos-matrix-nightly leg 26 (primary)", "status": "in_progress"},
                    {"name": "macos-matrix-nightly leg 15 (fallback)", "status": "completed", "conclusion": "failure"},
                    {"name": "macos-matrix-nightly dmg wait", "status": "in_progress"}):
            self.assertFalse(gate.due([{"id": 7}], lambda r: [job], "macos-matrix-nightly", "8")[0], job)
        for job in ({"name": "macos-matrix-nightly dmg wait", "status": "completed", "conclusion": "success"},
                    {"name": "macos-matrix-nightly leg 26 (primary)", "status": "completed", "conclusion": "skipped"},
                    {"name": "macos-matrix-nightly retry route", "status": "completed", "conclusion": "success"}):
            self.assertTrue(gate.due([{"id": 7}], lambda r: [job], "macos-matrix-nightly", "8")[0], job)

    def test_due_skips_other_branches_probes_oldest_first_and_stops_on_first_batch_hit(self):
        gate = self._gate()
        # Newest-first list from GitHub: 10 other-branch runs + 6 nightly-next runs (oldest run 1 ran the matrix).
        runs = [
            *[{"id": 200 + i, "head_branch": "main", "event": "schedule"} for i in range(5)],
            *[{"id": 300 + i, "head_branch": "rc/v2.0.0", "event": "push"} for i in range(5)],
            {"id": 6, "head_branch": "nightly-next"},
            {"id": 5, "head_branch": "nightly-next"},
            {"id": 4, "head_branch": "nightly-next"},
            {"id": 3, "head_branch": "nightly-next"},
            {"id": 2, "head_branch": "nightly-next"},
            {"id": 1, "head_branch": "nightly-next"},
        ]
        seen = []

        def jobs_of(rid):
            seen.append(rid)
            if rid >= 200:
                raise AssertionError(f"non-nightly-next run {rid} must be skipped")
            if rid in (5, 6):
                raise AssertionError(f"second batch run {rid} must not be queried after batch 1 hits")
            if rid == 1:
                return [{"name": "macos-matrix-nightly", "status": "completed", "conclusion": "success"}]
            if rid == 2:
                raise RuntimeError("later run error in same batch must not shadow earlier hit")
            return []

        is_due, why = gate.due(runs, jobs_of, "macos-matrix-nightly", "99")
        self.assertFalse(is_due)
        self.assertIn("run 1", why)
        self.assertTrue(set(seen).issubset({1, 2, 3, 4}))

    def test_todays_runs_passes_branch_filter_when_requested(self):
        gate = self._gate()
        paths = []

        def fake_api(path, token):
            paths.append(path)
            return {"workflow_runs": []}

        from unittest import mock
        with mock.patch.object(gate, "api", side_effect=fake_api):
            gate.todays_runs("o/r", "tok", now=1700000000.0)
            gate.todays_runs("o/r", "tok", now=1700000000.0, branch="nightly-next")
        self.assertNotIn("branch=", paths[0])
        self.assertIn("branch=nightly-next&", paths[1])

    def test_run_jobs_and_artifacts_fetch_remaining_pages_concurrently(self):
        import threading
        import urllib.parse
        from unittest import mock

        gate = self._gate()
        jobs_barrier = threading.Barrier(2, timeout=5.0)
        arts_barrier = threading.Barrier(2, timeout=5.0)

        def fake_api(path, token):
            page = int(urllib.parse.parse_qs(urllib.parse.urlparse(path).query)["page"][0])
            if "/jobs" in path:
                if page in (2, 3):
                    jobs_barrier.wait()
                count = 100 if page < 3 else 15
                return {"total_count": 215, "jobs": [{"id": page * 1000 + i} for i in range(count)]}
            if page in (2, 3):
                arts_barrier.wait()
            count = 100 if page < 3 else 10
            return {"total_count": 210, "artifacts": [{"id": page * 1000 + i} for i in range(count)]}

        with mock.patch.object(gate, "api", side_effect=fake_api):
            jobs = gate.run_jobs("o/r", "tok", "123", "1")()
            arts = gate.run_artifacts("o/r", "tok", "123")()
        self.assertEqual(len(jobs), 215)
        self.assertEqual((jobs[0]["id"], jobs[100]["id"], jobs[200]["id"]), (1000, 2000, 3000))
        self.assertEqual(len(arts), 210)
        self.assertEqual((arts[0]["id"], arts[100]["id"], arts[200]["id"]), (1000, 2000, 3000))

    def test_wiring(self):
        text = (ROOT / ".github/workflows/nightly.yml").read_text()
        self.assertIn("macos_matrix_gate.py due --job macos-matrix-nightly", text)
        self.assertIn("needs.macos-matrix-due.outputs.due != 'false'", text)
        self.assertIn('--hold-minutes 180 --daily', text)


if __name__ == "__main__":
    unittest.main()
