#!/usr/bin/env python3
"""scripts/ci/nightly_golden.py: the golden compile record and the fail-fast alert (Leo, 2026-12-04)."""
from __future__ import annotations

import base64
import importlib.util
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import nightly_golden as golden  # noqa: E402
import runpy  # noqa: E402
import multiprocessing
import os
import threading
import time
own_sleep = runpy.run_path(str(Path(__file__).resolve().parent / "own_clock.py"))["own_sleep"]  # patches one module's time.sleep, never the process-wide one

SWIFT_ERROR = (
    "2026-12-04T03:33:30.1039050Z /Users/cmux/Library/Caches/cmux-nightly-next/one-job/host/src/Packages/macOS/"
    "CmuxNext/Sources/CmuxNextTerminal/TerminalComputerUsePreview.swift:352:13: error: expression is 'async' but "
    "is not marked with 'await'\n"
)
NOISE = (
    "2026-12-04T03:31:43.5Z echo \\\"error: WindowRulesWireTypesPlugin needs Python 3.10+\\\" >&2\n"
    "2026-12-04T03:31:47.4Z         ➜ Explicit dependency on target 'CmuxNextErrorJournal' in project 'CmuxNext'\n"
    "error: Build input file cannot be found\n"
)


class ErrorLineTest(unittest.TestCase):
    def test_swift_error_loses_the_runner_prefix_and_timestamp(self):
        self.assertEqual(
            golden.error_line(NOISE + SWIFT_ERROR),
            "Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalComputerUsePreview.swift:352:13: error: "
            "expression is 'async' but is not marked with 'await'",
        )

    def test_noise_alone_is_not_a_compile_error(self):
        self.assertEqual(golden.error_line(NOISE), "")
        self.assertFalse(golden.has_compile_error("Build failed: the cache was corrupt\n"))

    def test_rustc_error_with_a_code(self):
        self.assertEqual(golden.error_line("error[E0425]: cannot find value `x`\n"), "error[E0425]: cannot find value `x`")


# 2026-12-12 21:57Z, nightly-next run 49031424916: the CEF header's static assertion comes first, from a cache
# outside the checkout; the repo file that broke is the second error.
CEF_ERRORS = (
    "2026-12-12T22:20:01.1Z /Users/cmux/actions-runner-glaeda-nightly-only-6/_work/_temp/cef-cache/cef-159.0.0-cmux.2/"
    "include/base/internal/cef_bind_internal.h:1470:11: error: static assertion failed: Capturing lambdas\n"
    "2026-12-12T22:20:01.2Z /Users/cmux/Library/Caches/cmux-nightly-next/one-job/host/src/Packages/macOS/CmuxNext/"
    "CEFShim/src/browser_host_main.mm:132:3: error: no matching function for call to 'CefPostDelayedTask'\n"
)
# 2026-12-13 01:44Z, nightly-next run 49052704281: cargo names the Chief's file from its crate.
RUSTC_ERROR = (
    "2026-12-13T02:06:05.9041250Z error[E0609]: no field `load1` on type `Sample`\n"
    "2026-12-13T02:06:05.9041250Z    --> src/machine_limits.rs:124:18\n"
    "2026-12-13T02:06:05.9043350Z error: could not compile `optchat-chief` (lib) due to 1 previous error\n"
)


class TipCompileRedLineTest(unittest.TestCase):
    """nightly tip-compile-red: the line names the repo file that failed, so the tick can tell a fix from a bystander."""

    def test_a_repo_file_error_goes_before_a_header_outside_the_checkout(self):
        self.assertEqual(
            golden.error_line(CEF_ERRORS),
            "Packages/macOS/CmuxNext/CEFShim/src/browser_host_main.mm:132:3: error: no matching function for call to "
            "'CefPostDelayedTask'",
        )

    def test_only_an_outside_error_is_still_named(self):
        self.assertTrue(golden.error_line(CEF_ERRORS.splitlines(True)[0]).startswith("/Users/cmux/"))

    def test_rustc_error_names_the_file_cargo_points_at(self):
        self.assertEqual(golden.error_line(RUSTC_ERROR),
                         "src/machine_limits.rs:124:18: error[E0609]: no field `load1` on type `Sample`")

    def test_a_crate_relative_path_resolves_to_the_one_tracked_file(self):
        with mock.patch.object(golden.os.path, "exists", return_value=False), \
                mock.patch.object(golden, "_git", return_value=subprocess.CompletedProcess(
                    [], 0, "Native/OptChat/optchat-chief/src/machine_limits.rs\n", "")):
            self.assertEqual(golden.resolve_paths("src/machine_limits.rs:124:18: error[E0609]: x"),
                             "Native/OptChat/optchat-chief/src/machine_limits.rs:124:18: error[E0609]: x")

    def test_an_ambiguous_path_is_left_alone(self):
        with mock.patch.object(golden.os.path, "exists", return_value=False), \
                mock.patch.object(golden, "_git", return_value=subprocess.CompletedProcess(
                    [], 0, "a/src/lib.rs\nb/src/lib.rs\n", "")):
            self.assertEqual(golden.resolve_paths("src/lib.rs:1:1: error: x"), "src/lib.rs:1:1: error: x")

    def test_red_records_the_tip_compile_red_status_and_alerts(self):
        calls = []
        with mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: calls.append(a) or True), \
                mock.patch.object(golden, "alert", return_value=0) as alert:
            self.assertEqual(golden.red("o/r", "a" * 40, "Packages/x.mm:1:1: error: y", "nightly", "https://run",
                                        also_alert=True), 0)
        self.assertEqual(calls[0][0], "repos/o/r/statuses/" + "a" * 40)
        self.assertIn("context=nightly-next/tip-compile-red", calls[0])
        self.assertIn("state=failure", calls[0])
        alert.assert_called_once()

    def test_every_nightly_next_build_job_records_its_final_compile_red(self):
        text = (ROOT / "scripts/ci/nightly-steps/app-build-release.sh").read_text()
        fn = text[text.index("nightly_next_build_job() {"):]
        fn = fn[:fn.index("\n}\n")]
        for job in ("nightly-next-one", "nightly-next-build", "nightly-next-prebuild"):
            self.assertIn(job, fn)
        # Final only: with no retry left, or after the retry failed, never before a cache retry.
        self.assertIn('[[ "$release_status" -eq 0 || -n "$release_retry" ]] || nightly_compile_red', text)
        self.assertIn('nightly_compile_red "$RUNNER_TEMP/nightly-release-build-retry.log"', text)
        chief = (ROOT / "scripts/ci/nightly-steps/app-bundle-chief-and-mobile-host.sh").read_text()
        self.assertIn("nightly_golden.py red", chief)

    def test_red_without_a_compiler_error_records_nothing(self):
        with mock.patch.object(golden, "gh_call") as call:
            self.assertEqual(golden.main(["red", "--sha", "a" * 40, "--log", "/nonexistent"]), 0)
        call.assert_not_called()


class RecordTest(unittest.TestCase):
    def run_record(self, result, log):
        calls = []
        with mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: calls.append(a) or True), \
                mock.patch.object(golden, "move_golden") as move, \
                mock.patch.object(golden, "alert", return_value=0) as alert:
            golden.record("o/r", "a" * 40, result, golden.error_line(log), "https://run")
        return calls, move, alert

    def test_success_sets_the_status_and_moves_the_ref(self):
        calls, move, alert = self.run_record("success", "")
        self.assertIn("state=success", calls[0])
        move.assert_called_once()
        alert.assert_not_called()

    def test_compile_error_is_red_and_alerts(self):
        calls, move, alert = self.run_record("failure", SWIFT_ERROR)
        self.assertIn("state=failure", calls[0])
        move.assert_not_called()
        alert.assert_called_once()

    def test_failure_without_a_compiler_error_is_not_red(self):
        calls, move, alert = self.run_record("failure", NOISE)
        self.assertIn("state=pending", calls[0])
        alert.assert_not_called()

    def test_a_lost_status_write_fails_the_step(self):
        # 12-06: aeeaaea978's green verdict hit the rate limit and the step exited 0; the promote never saw it.
        with mock.patch.object(golden, "gh_call", return_value=False), \
                mock.patch.object(golden, "move_golden"), mock.patch.object(golden, "alert", return_value=0):
            self.assertEqual(golden.record("o/r", "a" * 40, "success", "", "https://run"), 1)
            self.assertEqual(golden.record("o/r", "a" * 40, "failure", "", "https://run"), 1)

    def test_verdict_can_replay_a_green_compile_after_a_lost_status(self):
        sha = "c" * 40
        args = ["record", "--repo", "o/r", "--sha", sha, "--result", "success",
                "--diagnostic", "", "--run-url", "https://run"]
        with mock.patch.object(golden, "gh_call", side_effect=[False, True]) as gh, \
                mock.patch.object(golden, "move_golden", return_value=True) as move:
            self.assertEqual(golden.main(args), 1)
            self.assertEqual(golden.main(args), 0)
        self.assertEqual(gh.call_args_list[0], gh.call_args_list[1])
        self.assertEqual(gh.call_args.args[0], f"repos/o/r/statuses/{sha}")
        self.assertEqual(move.call_args_list, [mock.call("o/r", sha)] * 2)

    def test_verdict_can_record_status_and_advance_the_ref_separately(self):
        sha = "c" * 40
        source = ["--repo", "o/r", "--sha", sha]
        with mock.patch.object(golden, "gh_call", return_value=True) as gh, \
                mock.patch.object(golden, "move_golden", return_value=True) as move:
            self.assertEqual(golden.main(["record", *source, "--result", "success", "--defer-ref"]), 0)
            self.assertEqual(gh.call_args.args[0], f"repos/o/r/statuses/{sha}")
            self.assertIn("state=success", gh.call_args.args)
            move.assert_not_called()
            self.assertEqual(golden.main(["advance-ref", *source]), 0)
        move.assert_called_once_with("o/r", sha)
        gh.assert_called_once()

    def test_advancing_the_ref_requires_a_full_commit_sha(self):
        with mock.patch.object(golden, "move_golden") as move, mock.patch("sys.stderr"):
            with self.assertRaises(SystemExit) as exit:
                golden.main(["advance-ref", "--sha", "feat-cmux-next"])
            self.assertEqual(exit.exception.code, 2)
        move.assert_not_called()

    def test_the_compact_diagnostic_is_used_without_a_log(self):
        line = "-" + golden.error_line(SWIFT_ERROR)
        sha = "a" * 40
        with mock.patch.object(golden, "gh_call", return_value=True) as gh, \
                mock.patch.object(golden, "alert", return_value=0) as alert:
            self.assertEqual(golden.main(["record", "--repo", "o/r", "--sha", sha, "--result", "failure",
                                          f"--diagnostic={line}", "--run-url", "https://run"]), 0)
        self.assertIn("state=failure", gh.call_args.args)
        alert.assert_called_once_with("o/r", sha, line, "golden compile", "https://run")


class MoveGoldenTest(unittest.TestCase):
    """12-06: the write to refs/golden/compile returned HTTP 504, the caller dropped it, the ref stayed behind."""
    A, B = "a" * 40, "b" * 40

    def run_move(self, reads, write_ok, compare="ahead", push_ok=False):
        reads = list(reads)
        writes = []
        self.pushes = []

        def gh_call(*a, **k):
            writes.append(a)
            return write_ok

        def push_ref(repo, sha, expect):
            self.pushes.append((repo, sha, expect))
            return push_ok
        with mock.patch.object(golden, "read_golden", side_effect=lambda r: reads.pop(0)), \
                mock.patch.object(golden, "gh_call", side_effect=gh_call), \
                mock.patch.object(golden, "push_ref", side_effect=push_ref), \
                mock.patch.object(golden, "gh_json", side_effect=lambda path: {
                    "status": compare if f"/compare/{self.A}...{self.B}" in path else "behind"}), \
                own_sleep(golden) as nap:
            ok = golden.move_golden("o/r", self.B)
            self.naps = [c.args[0] for c in nap.call_args_list]
            return ok, writes

    def test_a_write_that_moved_the_ref_is_ok(self):
        ok, writes = self.run_move([("ok", self.A), ("ok", self.B)], True)
        self.assertTrue(ok)
        self.assertEqual(len(writes), 1)

    def test_a_failed_write_is_retried_over_two_minutes_then_fails(self):
        ok, writes = self.run_move([("ok", self.A)] * 10, False)
        self.assertFalse(ok)
        self.assertEqual(len(writes), 5)
        self.assertEqual(self.naps, list(golden.MOVE_WAITS))

    def test_a_5xx_burst_then_a_write_that_lands_moves_the_ref(self):
        # 12-07 05:10Z: a 502, then a 504; the ref stayed behind and the tick promoted nothing.
        ok, writes = self.run_move([("ok", self.A), ("ok", self.A), ("ok", self.A), ("ok", self.A),
                                    ("ok", self.A), ("ok", self.B)], False)
        self.assertTrue(ok)
        self.assertEqual(len(writes), 3)

    def test_the_write_skips_githubs_ancestry_walk(self):
        # 12-07 05:00Z-13:00Z: force=false PATCHes 504'd for eight hours; the compare already proved "ahead".
        ok, writes = self.run_move([("ok", self.A), ("ok", self.B)], True)
        self.assertTrue(ok)
        self.assertIn("force=true", writes[0])
        self.assertNotIn("force=false", writes[0])

    def test_a_504_whose_write_landed_is_not_rewritten(self):
        ok, writes = self.run_move([("ok", self.A), ("ok", self.B)], False)
        self.assertTrue(ok)
        self.assertEqual(len(writes), 1)

    def test_an_older_commit_leaves_the_ref(self):
        ok, writes = self.run_move([("ok", self.A)], True, compare="behind")
        self.assertTrue(ok)
        self.assertEqual(writes, [])

    def test_an_unreadable_ref_is_never_guessed_at(self):
        ok, writes = self.run_move([("error", "")] * 10, True)
        self.assertFalse(ok)
        self.assertEqual(writes, [])

    def test_the_ref_moves_by_git_push_leased_on_the_read_value(self):
        # 12-07 20:13Z-20:23Z: every forced PATCH of run 47902137273 came back 504; the push needs no REST write.
        ok, writes = self.run_move([("ok", self.A), ("ok", self.B)], False, push_ok=True)
        self.assertTrue(ok)
        self.assertEqual(writes, [])
        self.assertEqual(self.pushes, [("o/r", self.B, self.A)])

    def test_a_missing_ref_is_created_by_the_rest_write(self):
        ok, writes = self.run_move([("missing", ""), ("ok", self.B)], True, push_ok=True)
        self.assertTrue(ok)
        self.assertEqual(self.pushes, [])
        self.assertEqual(len(writes), 1)

    def test_a_failed_push_falls_back_to_the_rest_write(self):
        ok, writes = self.run_move([("ok", self.A), ("ok", self.B)], True, push_ok=False)
        self.assertTrue(ok)
        self.assertEqual(len(self.pushes), 1)
        self.assertEqual(len(writes), 1)

    def test_an_older_commit_is_never_pushed(self):
        ok, _ = self.run_move([("ok", self.A)], True, compare="behind", push_ok=True)
        self.assertTrue(ok)
        self.assertEqual(self.pushes, [])

    def test_push_ref_fetches_without_a_depth_into_a_full_clone(self):
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(golden, "_local_has", return_value=False), \
                mock.patch.object(golden, "_is_shallow", return_value=False), \
                mock.patch.object(golden, "run_bounded",
                                  return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            self.assertTrue(golden.push_ref("o/r", self.B, self.A))
        fetch = run.call_args_list[0].args[0]
        self.assertEqual(fetch, ["git", "fetch", "--no-recurse-submodules", "--no-tags", "https://github.com/o/r.git", self.A])

    def test_push_ref_leases_the_ref_and_keeps_the_token_off_the_command_line(self):
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "tok-secret"}), \
                mock.patch.object(golden, "_local_has", return_value=False), \
                mock.patch.object(golden, "_is_shallow", return_value=True), \
                mock.patch.object(golden, "run_bounded",
                                  return_value=subprocess.CompletedProcess([], 0, "", "")) as run:
            self.assertTrue(golden.push_ref("o/r", self.B, self.A))
        fetch, push = [c.args[0] for c in run.call_args_list]
        # the shallow checkout learns the ref's commit first, so the push sends the difference, not the tree
        self.assertEqual(fetch, ["git", "fetch", "--no-recurse-submodules", "--no-tags", "--depth=1", "https://github.com/o/r.git", self.A])
        cmd, kw = push, run.call_args.kwargs
        self.assertEqual(cmd[:2], ["git", "push"])
        self.assertIn(f"--force-with-lease=refs/golden/compile:{self.A}", cmd)
        self.assertEqual(cmd[-2:], ["https://github.com/o/r.git", f"{self.B}:refs/golden/compile"])
        self.assertFalse(any("tok-secret" in part or part.startswith("+") for part in cmd))
        self.assertEqual(kw["env"]["GIT_CONFIG_KEY_0"], "http.https://github.com/.extraheader")
        self.assertTrue(kw["env"]["GIT_CONFIG_VALUE_0"].startswith("AUTHORIZATION: basic "))

    def test_push_ref_fails_soft(self):
        local = mock.patch.object(golden, "_local_has", return_value=False)
        local.start()
        self.addCleanup(local.stop)
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(golden, "run_bounded",
                                  return_value=subprocess.CompletedProcess([], 1, "", "! [rejected] (stale info)")):
            self.assertFalse(golden.push_ref("o/r", self.B, self.A))
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(golden, "run_bounded", side_effect=subprocess.TimeoutExpired("git", 90)):
            self.assertFalse(golden.push_ref("o/r", self.B, self.A))
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "", "GITHUB_TOKEN": ""}), \
                mock.patch.object(golden, "run_bounded") as run:
            self.assertFalse(golden.push_ref("o/r", self.B, self.A))
            run.assert_not_called()
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(golden, "run_bounded",
                                  return_value=subprocess.CompletedProcess([], 128, "", "fatal: 503")) as run:
            self.assertFalse(golden.push_ref("o/r", self.B, self.A))
            self.assertEqual(run.call_count, 1)  # a failed fetch never pushes the whole tree
        with mock.patch.object(golden, "run_bounded") as run:
            self.assertFalse(golden.push_ref("o/r", self.B, ""))
            run.assert_not_called()

    def test_push_ref_sends_the_app_token_first_then_the_job_token(self):
        """Run 49390988611: the push as github.token (no Workflows write) was refused; the minted App token holds it."""
        tried = []

        def run(cmd, **kw):
            tried.append(base64.b64decode(kw["env"]["GIT_CONFIG_VALUE_0"].split()[-1]).decode())
            return subprocess.CompletedProcess(cmd, 0 if len(tried) == 2 else 1, "", "refusing to allow ... workflows")
        with mock.patch.dict(golden.os.environ, {"GH_TOKEN": "job", "GH_APP_TOKEN": "app"}), \
                mock.patch.object(golden, "_local_has", return_value=True), \
                mock.patch.object(golden, "run_bounded", side_effect=run), mock.patch("sys.stderr"):
            self.assertTrue(golden.push_ref("o/r", self.B, self.A))
        self.assertEqual(tried, ["x-access-token:app", "x-access-token:job"])

    def test_a_lost_ref_move_fails_the_step(self):
        with mock.patch.object(golden, "gh_call", return_value=True), \
                mock.patch.object(golden, "move_golden", return_value=False), \
                mock.patch.object(golden, "alert", return_value=0):
            self.assertEqual(golden.record("o/r", self.B, "success", "", "https://run"), 1)


HELD = ("gh: API rate limit exceeded: this token's hour has 0 core calls left, held for NIGHTLY attest and publish "
        "until 1797285929 (scripts/ci/api_call_log/gh, API_CALL_LOG_RESERVE_FLOOR=200)")


class GoldenRefWithoutCoreCallsTest(unittest.TestCase):
    """12-14 21:44Z, cmux run 49397634875 (job 152047547332): cf49c547 compiled green, but every REST call of the
    verdict job came back "0 core calls left, held for NIGHTLY attest and publish" (the gh shim's reserve), so
    refs/golden/compile never moved and feat-cmux-next read red. Here gh answers only that refusal; the ref still
    moves, read and written by git alone, in a real repository against a real remote."""

    def git(self, *args: str, cwd: Path) -> str:
        return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()

    def setUp(self):
        import shutil
        import tempfile
        self.tmp = Path(tempfile.mkdtemp(prefix="golden-ref-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        work = self.tmp / "work"
        (work / "scripts" / "ci").mkdir(parents=True)
        for name in ("nightly_golden.py", "ci_process_tree.py", "job_deadline.py", "github_refusal.py"):
            if (ROOT / "scripts" / "ci" / name).exists():
                shutil.copy(ROOT / "scripts" / "ci" / name, work / "scripts" / "ci" / name)
        ident = ["-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        self.git("init", "-q", "-b", "main", cwd=work)
        shas = []
        for n in range(3):
            self.git(*ident, "commit", "-q", "--allow-empty", "-m", f"c{n}", cwd=work)
            shas.append(self.git("rev-parse", "HEAD", cwd=work))
        self.old, self.new = shas[0], shas[2]
        remote = self.tmp / "remote.git"
        self.git("init", "-q", "--bare", str(remote), cwd=self.tmp)
        self.git("push", "-q", str(remote), f"{self.old}:refs/golden/compile", "main", cwd=work)
        self.remote = remote
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text("#!/bin/sh\necho \"$*\" >>\"$GH_STUB_LOG\"\necho \"%s\" >&2\nexit 1\n" % HELD)
        gh.chmod(0o755)
        self.gh_log = self.tmp / "gh.log"
        spec = importlib.util.spec_from_file_location("nightly_golden_copy", work / "scripts" / "ci" / "nightly_golden.py")
        sys.path.insert(0, str(work / "scripts" / "ci"))
        self.addCleanup(sys.path.remove, str(work / "scripts" / "ci"))
        self.mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.mod)
        # The local bare remote stands in for https://github.com/o/r.git.
        self.mod._remote_url = lambda repo: str(remote)
        self.env = {"PATH": f"{bin_dir}:{golden.os.environ.get('PATH', '')}", "GH_TOKEN": "tok",
                    # short knob: 0 skips rate-limit sleep against stubbed gh (own_sleep also mocks time.sleep)
                    "GH_STUB_LOG": str(self.gh_log), "NIGHTLY_GOLDEN_RATE_WAIT_SECONDS": "0"}

    def test_the_ref_moves_while_every_rest_call_is_held_for_nightly(self):
        with mock.patch.dict(golden.os.environ, self.env), own_sleep(self.mod), mock.patch("sys.stderr"):
            ok = self.mod.move_golden("o/r", self.new)
        self.assertTrue(ok)
        self.assertEqual(self.git("rev-parse", "refs/golden/compile", cwd=self.remote), self.new)
        calls = self.gh_log.read_text() if self.gh_log.exists() else ""
        self.assertEqual(calls, "", f"the ref move spent REST calls: {calls}")

    def test_an_older_commit_leaves_the_ref_with_no_rest_call(self):
        work = self.tmp / "work"
        self.git("push", "-q", "--force", str(self.remote), f"{self.new}:refs/golden/compile", cwd=work)
        with mock.patch.dict(golden.os.environ, self.env), own_sleep(self.mod), mock.patch("sys.stderr"):
            self.assertTrue(self.mod.move_golden("o/r", self.old))
        self.assertEqual(self.git("rev-parse", "refs/golden/compile", cwd=self.remote), self.new)
        self.assertFalse(self.gh_log.exists())


class InfraFaultTitleTest(unittest.TestCase):
    """12-14 21:44Z, cmux run 49397634875 (job 152047547332): cf49c547 compiled green, every REST call of the verdict
    job was refused by the job token's spent hour, and the step's annotations "nightly golden verdict lost" and
    "nightly golden ref not moved" carried no `infra fault` title, so NOW's cause key (cmuxterm-hq
    now_base_red_causes.INFRA_FAULT, which reads only that title) blamed cf49c547 for 13 h. A verdict or ref move
    lost to GitHub refusing or not answering carries the shared title; a bad request and a real compile error do not.
    """
    SHA = "c" * 40

    def proc(self, rc, err=""):
        return subprocess.CompletedProcess(["x"], rc, "", err)

    def annotations(self, fn, runs):
        import io
        out = io.StringIO()
        with mock.patch.object(golden, "run_bounded", side_effect=runs), mock.patch.dict(
                # short knob: 0 skips rate-limit sleep with run_bounded and time.sleep mocked
                golden.os.environ, {"NIGHTLY_GOLDEN_RATE_WAIT_SECONDS": "0"}), own_sleep(golden), \
                mock.patch("sys.stdout", out), mock.patch("sys.stderr"):
            code = fn()
        return code, [line for line in out.getvalue().splitlines() if line.startswith("::error")]

    def test_a_verdict_lost_to_the_spent_hour_is_an_infra_fault(self):
        code, notes = self.annotations(lambda: golden.record("o/r", self.SHA, "success", "", "https://run",
                                                             defer_ref=True),
                                       lambda *a, **k: self.proc(1, HELD))
        self.assertEqual(code, 1)
        self.assertEqual(len(notes), 1, notes)
        self.assertTrue(notes[0].startswith("::error title=infra fault::nightly golden verdict lost: "), notes)
        self.assertIn("0 core calls left", notes[0])
        self.assertEqual(notes[0].count("::"), 2, notes)

    def test_a_ref_move_lost_to_the_api_is_an_infra_fault(self):
        # git cannot reach GitHub and every REST read is held: the ref is never read, never moved.
        def run(cmd, **k):
            if cmd[0] == "git":
                return self.proc(128, "fatal: unable to access 'https://github.com/o/r.git/': Could not resolve host")
            return self.proc(1, HELD)
        code, notes = self.annotations(lambda: golden.move_golden("o/r", self.SHA), run)
        self.assertFalse(code)
        self.assertEqual(len(notes), 1, notes)
        self.assertTrue(notes[0].startswith("::error title=infra fault::nightly golden ref not moved: "), notes)

    def test_a_verdict_lost_to_a_bad_request_keeps_its_own_title(self):
        code, notes = self.annotations(lambda: golden.record("o/r", self.SHA, "success", "", "https://run",
                                                             defer_ref=True),
                                       lambda *a, **k: self.proc(1, "gh: Validation Failed (HTTP 422)"))
        self.assertEqual(code, 1)
        self.assertEqual(notes, [f"::error title=nightly golden verdict lost::{golden.STATUS_CONTEXT}=success on "
                                 f"{self.SHA} could not be written; the promote cannot see this compile. "
                                 "Re-run the verdict job."])

    def test_a_ref_move_refused_by_a_racing_writer_keeps_its_own_title(self):
        def run(cmd, **k):
            if cmd[:2] == ["git", "ls-remote"]:
                return self.proc(0, "")
            if cmd[0] == "git":
                return self.proc(1, "! [rejected] refs/golden/compile (stale info)")
            return self.proc(1, "gh: Reference update failed (HTTP 422)")
        with mock.patch.object(golden, "read_golden", return_value=("ok", "a" * 40)), \
                mock.patch.object(golden, "compare", side_effect=lambda r, base, head: (
                    "ahead" if head == self.SHA else "behind")), \
                mock.patch.object(golden, "_local_has", return_value=True), \
                mock.patch.dict(golden.os.environ, {"GH_TOKEN": "tok"}):
            code, notes = self.annotations(lambda: golden.move_golden("o/r", self.SHA), run)
        self.assertFalse(code)
        self.assertEqual(len(notes), 1, notes)
        self.assertTrue(notes[0].startswith("::error title=nightly golden ref not moved::"), notes)

    def test_a_real_compile_error_still_blames_the_commit(self):
        # The status write works: the red is the compile error's own annotation, never an infra fault.
        with mock.patch.object(golden, "gh_json", return_value=None):
            code, notes = self.annotations(
                lambda: golden.record("o/r", self.SHA, "failure", golden.error_line(SWIFT_ERROR), "https://run"),
                lambda *a, **k: self.proc(0, ""))
        self.assertEqual(code, 0)
        self.assertEqual(len(notes), 1, notes)
        self.assertTrue(notes[0].startswith(f"::error title={golden.ANNOTATION_TITLE}::{self.SHA[:12]} "), notes)
        self.assertNotIn("infra fault", notes[0])


class GhCallTest(unittest.TestCase):
    def proc(self, rc, err=""):
        return mock.Mock(returncode=rc, stdout="", stderr=err)

    def test_a_rate_limited_write_waits_and_tries_again(self):
        runs = [self.proc(1, "gh: API rate limit exceeded for installation ID 1. (HTTP 403)"), self.proc(0)]
        with mock.patch.object(golden, "run_bounded", side_effect=runs), \
                mock.patch.object(golden, "rate_reset_in", return_value=7), \
                own_sleep(golden) as nap:
            self.assertTrue(golden.gh_call("repos/o/r/statuses/x", wait_s=60))
        nap.assert_called_once_with(7)

    def test_another_failure_is_not_retried(self):
        for error in ("HTTP 422 Validation Failed", "HTTP 403 Resource not accessible by integration"):
            with self.subTest(error=error), \
                    mock.patch.object(golden, "run_bounded", return_value=self.proc(1, error)) as run, \
                    own_sleep(golden) as nap:
                self.assertFalse(golden.gh_call("repos/o/r/statuses/x", wait_s=60))
                run.assert_called_once()
                nap.assert_not_called()

    def test_the_wait_is_bounded(self):
        with mock.patch.object(golden, "run_bounded", return_value=self.proc(1, "API rate limit exceeded")) as run, \
                mock.patch.object(golden, "rate_reset_in", return_value=3600), \
                own_sleep(golden) as nap:
            self.assertFalse(golden.gh_call("repos/o/r/statuses/x", wait_s=10))
        run.assert_called_once()
        nap.assert_not_called()


    def test_a_wait_past_the_jobs_deadline_gives_up_naming_the_reset(self):
        # JOB_END_EPOCH (scripts/ci/job_deadline.py): a wait the runner would kill mid-sleep fails now instead.
        with mock.patch.object(golden, "run_bounded", return_value=self.proc(1, "API rate limit exceeded")) as run, \
                mock.patch.object(golden, "rate_reset_in", return_value=600), \
                mock.patch.dict(golden.os.environ, {"JOB_END_EPOCH": str(int(golden.time.time()) + 120)}), \
                own_sleep(golden) as nap:
            self.assertFalse(golden.gh_call("repos/o/r/statuses/x", wait_s=1200))
        run.assert_called_once()
        nap.assert_not_called()

    def test_the_default_wait_is_the_jobs_room_so_a_full_reset_fits(self):
        # 2026-12-13, run 49120685533: a reset 1297 s away met a flat 1200 s budget inside a 70 min job.
        env = {"JOB_END_EPOCH": str(int(golden.time.time()) + 4200)}
        with mock.patch.dict(golden.os.environ, env):
            golden.os.environ.pop("NIGHTLY_GOLDEN_RATE_WAIT_SECONDS", None)
            self.assertGreater(golden.wait_budget(), 3700)
            runs = [self.proc(1, "API rate limit exceeded"), self.proc(0)]
            # gh_run calls run_bounded (Popen), so subprocess.run is not the seam: patching it let a real gh run.
            with mock.patch.object(golden, "run_bounded", side_effect=runs), \
                    mock.patch.object(golden, "rate_reset_in", return_value=1297), \
                    own_sleep(golden) as nap:
                self.assertTrue(golden.gh_call("repos/o/r/statuses/x"))
            nap.assert_called_once_with(1297)

    def test_an_explicit_wait_setting_still_wins(self):
        with mock.patch.dict(golden.os.environ, {"NIGHTLY_GOLDEN_RATE_WAIT_SECONDS": "30",
                                                 "JOB_END_EPOCH": str(int(golden.time.time()) + 4200)}):
            self.assertEqual(golden.wait_budget(), 30)

class GhRunTransientTest(unittest.TestCase):
    """Every gh api call (reads, writes, the rate-limit probe) retries GitHub's transient 5xx and timeouts, bounded."""

    def proc(self, rc, out="", err=""):
        return mock.Mock(returncode=rc, stdout=out, stderr=err)

    def test_a_504_read_of_the_ref_is_retried(self):
        runs = [self.proc(1, err="gh: HTTP 504: We couldn't respond to your request in time."),
                self.proc(1, err="Get \"https://api.github.com/...\": net/http: TLS handshake timeout"),
                self.proc(0, out='{"object": {"sha": "%s"}}' % ("a" * 40))]
        with mock.patch.object(golden, "run_bounded", side_effect=runs), \
                mock.patch.object(golden, "_ls_remote_golden", return_value=None), own_sleep(golden) as nap:
            self.assertEqual(golden.read_golden("o/r"), ("ok", "a" * 40))
        self.assertEqual([c.args[0] for c in nap.call_args_list], list(golden.TRANSIENT_WAITS[:2]))

    def test_a_hung_gh_is_a_retry_not_a_crash(self):
        runs = [subprocess.TimeoutExpired(["gh"], 60), self.proc(0, out='{"status": "ahead"}')]
        with mock.patch.object(golden, "run_bounded", side_effect=runs), mock.patch.object(golden.time, "sleep"):
            self.assertEqual(golden.gh_json("repos/o/r/compare/a...b"), {"status": "ahead"})

    def test_a_502_write_is_retried(self):
        runs = [self.proc(1, err="HTTP 502: Bad Gateway"), self.proc(0)]
        with mock.patch.object(golden, "run_bounded", side_effect=runs) as run, \
                mock.patch.object(golden.time, "sleep"):
            self.assertTrue(golden.gh_call("repos/o/r/git/refs/golden/compile", "-X", "PATCH", wait_s=0))
        self.assertEqual(run.call_count, 2)

    def test_the_retries_are_bounded(self):
        with mock.patch.object(golden, "run_bounded", return_value=self.proc(1, err="HTTP 503")) as run, \
                mock.patch.object(golden.time, "sleep"):
            with self.assertRaises(RuntimeError):
                golden.gh_json("repos/o/r/compare/a...b")
        self.assertEqual(run.call_count, len(golden.TRANSIENT_WAITS) + 1)
        self.assertLessEqual(run.call_count, 4)

    def test_a_404_is_not_retried(self):
        with mock.patch.object(golden, "run_bounded", return_value=self.proc(1, err="HTTP 404: Not Found")) as run, \
                mock.patch.object(golden, "_ls_remote_golden", return_value=None), own_sleep(golden) as nap:
            self.assertEqual(golden.read_golden("o/r"), ("missing", ""))
        self.assertEqual(run.call_count, 1)
        nap.assert_not_called()

    def test_no_gh_api_call_bypasses_the_retry(self):
        src = (Path(golden.__file__)).read_text()
        # the one inside gh_run, plus _git's, which runs only git (the push_ref ref move), never gh
        self.assertEqual(src.count("run_bounded("), 2)
        self.assertEqual(src.count('run_bounded(["git", *args]'), 1)

class AlertTest(unittest.TestCase):
    def test_alert_names_the_error_and_the_likeliest_pr(self):
        commits = [
            {"sha": "1" * 40, "commit": {"message": "older change (#100)"}},
            {"sha": "2" * 40, "commit": {"message": "Computer Use preview in a terminal (#74123)"}},
        ]
        posted = []
        with mock.patch.object(golden, "last_golden", return_value="9" * 40), \
                mock.patch.object(golden, "gh_json", side_effect=[{"commits": commits}, {"total_count": 0}]), \
                mock.patch.object(golden, "gh_call", side_effect=lambda *a, **k: posted.append(a) or True):
            golden.alert("o/r", "2" * 40, golden.error_line(SWIFT_ERROR), "golden compile", "https://run")
        body = next(a for a in posted if "issues" in a[0])
        text = " ".join(body)
        self.assertIn("#74123", text)
        self.assertLess(text.index("#74123"), text.index("#100"))
        self.assertIn("TerminalComputerUsePreview.swift:352:13", text)
        self.assertIn("labels[]=nightly-fail-fast", text)


class WatchPrimaryTest(unittest.TestCase):
    def jobs(self, conclusion):
        return {"jobs": [{"id": 7, "name": "nightly-next-one", "status": "in_progress",
                          "steps": [{"name": "Build nightly app (Release)", "conclusion": conclusion}]}]}

    def test_primary_compile_failure_ends_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs("failure"), [{"title": golden.ANNOTATION_TITLE}]]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 0)

    def test_primary_failure_without_the_annotation_leaves_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs("failure"), []]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 1)

    def test_primary_still_building_leaves_the_hedge(self):
        with mock.patch.object(golden, "gh_json", side_effect=[self.jobs(None)]):
            self.assertEqual(golden.watch_primary("o/r", "1", "1"), 1)


class WorkflowWiringTest(unittest.TestCase):
    def workflow(self):
        sys.path.insert(0, str(Path(__file__).resolve().parent))
        import workflow_jobs  # noqa: PLC0415  (imports yaml, which this file loads only where it reads a workflow)

        return workflow_jobs.document(ROOT / ".github/workflows/nightly-golden-compile.yml")

    def test_promote_reads_the_golden_status_the_workflow_records(self):
        request = (ROOT / "scripts/cmux-next/request-nightly-next.sh").read_text()
        self.assertIn(f'"{golden.STATUS_CONTEXT}"', request)
        self.assertIn("golden_compiled", request)
        workflow = (ROOT / ".github/workflows/nightly-golden-compile.yml").read_text()
        self.assertIn("branches: [feat-cmux-next]", workflow)
        self.assertIn("statuses: write", workflow)

    def test_the_green_golden_commit_asks_for_its_own_tree(self):
        # 2026-12-06: the tree build and this compile each kept one run and one pending, so they settled on
        # different commits and the tick, which needs both on one commit, promoted nothing for 8 h.
        import yaml  # noqa: PLC0415

        job = self.workflow()["jobs"]["verdict"]
        self.assertEqual(job["permissions"].get("actions"), "write")
        names = [step.get("name", "") for step in job["steps"]]
        asks = [i for i, step in enumerate(job["steps"]) if "cmux-tui-tree-request.yml" in step.get("run", "")]
        self.assertEqual(len(asks), 1, names)
        record = names.index("Record the verdict and alert on a failure")
        advance = names.index("Advance the golden compile ref")
        self.assertLess(record, asks[0])
        self.assertLess(asks[0], advance)
        self.assertIn("--defer-ref", job["steps"][record]["run"])
        step = job["steps"][asks[0]]
        self.assertIn('-f commit="$BUILD_SHA"', step["run"])
        self.assertIn("--ref feat-cmux-next", step["run"])
        self.assertIn("needs.compile.outputs.result == 'success'", step["if"])
        self.assertIn("steps.identity.outcome == 'success'", step["if"])
        self.assertEqual(job["steps"][advance]["if"], step["if"])
        self.assertIn('advance-ref --sha "$BUILD_SHA"', job["steps"][advance]["run"])
        self.assertIn("refs/heads/feat-cmux-next", job["if"])  # never from a PR branch's proof dispatch
        self.assertTrue(step.get("continue-on-error"))  # a refused request never reds the compile
        request = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-tree-request.yml").read_text())
        # One group per commit that never cancels the running request: a later ask waits behind it.
        self.assertIn("inputs.commit", request["concurrency"]["group"])
        self.assertIs(request["concurrency"]["cancel-in-progress"], False)

    def test_verdict_only_reuses_outputs_and_leaves_the_compile_job_complete(self):
        workflow = self.workflow()
        import workflow_jobs  # noqa: PLC0415  (self.workflow() put tests/ on sys.path)

        compile_job = workflow["jobs"]["compile"]
        verdict = workflow["jobs"]["verdict"]
        self.assertEqual(verdict["needs"], "compile")
        # The compile job waits on nothing, never on another verdict.
        self.assertIsNone(compile_job.get("needs"))
        self.assertEqual(workflow_jobs.single_runs_on(verdict), "cmux-need-secret-nightly")
        self.assertIs(workflow["concurrency"]["cancel-in-progress"], False)
        # actions: write only for the golden wake: one dispatch of main's nightly-next tick with this commit.
        self.assertEqual(compile_job["permissions"], {"actions": "write", "contents": "read", "statuses": "write"})
        actions_uses = [step.get("name") for step in compile_job["steps"] if "gh workflow run" in step.get("run", "")]
        self.assertEqual(actions_uses, ["Wake main's nightly-next tick for the golden commit"])
        wake = next(step for step in compile_job["steps"] if step.get("name") == actions_uses[0])
        self.assertIn("--ref main -f ready_sha=\"$BUILD_SHA\"", wake["run"])
        self.assertTrue(wake.get("continue-on-error"))
        for step in compile_job["steps"]:
            self.assertNotIn("nightly_golden.py record", step.get("run", ""))
            self.assertNotIn("create-github-app-token", step.get("uses", ""))
        self.assertIn("!cancelled()", verdict["if"])
        self.assertIn("needs.compile.outputs.result == 'failure'", verdict["if"])
        self.assertEqual(compile_job["outputs"]["result"], "${{ steps.compile.outcome }}")
        self.assertEqual(compile_job["outputs"]["sha"], "${{ steps.compile.outputs.sha }}")
        self.assertEqual(compile_job["outputs"]["diagnostic"], "${{ steps.diagnostic.outputs.line }}")
        verdict_env = workflow_jobs.effective_env(None, verdict)
        self.assertEqual(verdict_env["BUILD_SHA"], "${{ needs.compile.outputs.sha }}")
        self.assertEqual(verdict_env["RESULT"], "${{ needs.compile.outputs.result }}")
        checkout = next(step for step in verdict["steps"] if "actions/checkout" in step.get("uses", ""))
        self.assertEqual(checkout["with"]["ref"], "${{ github.sha }}")
        record = next(step for step in verdict["steps"] if "nightly_golden.py record" in step.get("run", ""))
        self.assertEqual(record["env"]["DIAGNOSTIC"], "${{ needs.compile.outputs.diagnostic }}")
        self.assertIn('--diagnostic="$DIAGNOSTIC"', record["run"])

    def test_the_compile_job_writes_the_green_status_itself(self):
        # 2026-12-08: b1db0e50c compiled green at 03:32Z and its verdict waited 31 min for a runner, so the tick
        # refused it until 04:03Z. The compile job is the status's second writer; the verdict still records it.
        steps = self.workflow()["jobs"]["compile"]["steps"]
        names = [step.get("name", "") for step in steps]
        early = [i for i, step in enumerate(steps) if "context=nightly-golden/compile" in step.get("run", "")
                 and "state=success" in step.get("run", "")]
        self.assertEqual(len(early), 1, names)
        step = steps[early[0]]
        self.assertGreater(early[0], names.index("Release compile (the nightly's Xcode, defines and settings)"))
        self.assertIn("steps.compile.outcome == 'success'", step["if"])
        self.assertIn("refs/heads/feat-cmux-next", step["if"])
        self.assertTrue(step.get("continue-on-error"))  # a lost early write never reds the compile
        self.assertEqual(step["env"]["COMPILED_SHA"], "${{ steps.compile.outputs.sha }}")
        self.assertIn(golden.STATUS_CONTEXT, step["run"])
        for sha, writes in [("a" * 40, True), ("b" * 40, False), ("", False)]:
            with self.subTest(sha=sha):
                import os  # noqa: PLC0415
                import tempfile  # noqa: PLC0415

                with tempfile.TemporaryDirectory() as tmp:
                    log = Path(tmp) / "gh.log"
                    (Path(tmp) / "gh").write_text(f"#!/bin/sh\necho \"$*\" >> {log}\n")
                    (Path(tmp) / "gh").chmod(0o755)
                    env = {"PATH": f"{tmp}:{os.environ['PATH']}", "BUILD_SHA": "a" * 40, "COMPILED_SHA": sha,
                           "GITHUB_REPOSITORY": "manaflow-ai/cmux", "RUN_URL": "https://example.invalid/run"}
                    run = subprocess.run(["bash", "-ec", step["run"]], check=False, capture_output=True, env=env, stdin=subprocess.DEVNULL, timeout=300)
                    self.assertEqual(run.returncode, 0, run.stderr)
                    self.assertEqual(log.exists(), writes)
                    if writes:
                        self.assertIn("state=success", log.read_text())

    def test_verdict_rejects_a_different_or_missing_compiled_sha_before_checkout(self):
        verify = self.workflow()["jobs"]["verdict"]["steps"][0]
        expected = "A" * 40
        for sha, status in [("a" * 40, 0), ("b" * 40, 1), ("", 1), ("a" * 12, 1)]:
            with self.subTest(sha=sha):
                run = subprocess.run(["bash", "-ec", verify["run"]], check=False, capture_output=True,
                                     env={"BUILD_SHA": sha, "EXPECTED_SHA": expected}, stdin=subprocess.DEVNULL, timeout=300)
                self.assertEqual(run.returncode, status)


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NIGHTLY_GOLDEN_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
