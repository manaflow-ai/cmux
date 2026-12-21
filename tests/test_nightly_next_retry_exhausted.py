#!/usr/bin/env python3
"""retry-nightly-next on its third failure in a row (scripts/ci/nightly-steps/retry-ask-push-group.sh) pages the
`nightly-next-feed-stale` issue through scripts/ci/nightly_next_retry_exhausted.py, naming the head, the first
failing step and its error line. Before, it only printed a warning and exited 0, and the feed went 24 h stale behind
four failed runs on 2026-11-18/19 with nobody told.
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/nightly_next_retry_exhausted.py"
RETRY = ROOT / "scripts/ci/nightly-steps/retry-ask-push-group.sh"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4
spec = importlib.util.spec_from_file_location("retry_exhausted", SCRIPT)
mod = importlib.util.module_from_spec(spec)
sys.modules["retry_exhausted"] = mod
spec.loader.exec_module(mod)

SHA = "34acb4912e60f0d2679f7a768a079c9dc02881a6"
ERROR = "error: tree 1111111111111111111111111111111111111111 is not published and no candidate manifest is uploaded after 45 min"
JOBS = [
    {"id": 1, "name": "decide", "conclusion": "success", "completed_at": "2026-11-19T01:00:00Z", "steps": []},
    {"id": 2, "name": "nightly-next-one", "conclusion": "failure", "completed_at": "2026-11-19T02:10:00Z", "steps": [
        {"number": 30, "name": "Build nightly app (Release)", "conclusion": "success"},
        {"number": 41, "name": "Bundle the cmux-tui client", "conclusion": "failure"},
        {"number": 42, "name": "Thin bundle to the variant architecture", "conclusion": "skipped"}]},
    {"id": 3, "name": "report-nightly-failure", "conclusion": "failure", "completed_at": "2026-11-19T02:00:00Z", "steps": []},
]
LOG = [
    "2026-11-19T02:09:58.0000000Z the cmux-tui artifacts run of 34acb4912e60 is building tree 1111\n",
    f"2026-11-19T02:09:59.0000000Z {ERROR}\n",
    "2026-11-19T02:10:00.0000000Z ##[error]Process completed with exit code 1.\n",
    "2026-11-19T02:10:01.0000000Z ##[error]a later step's error\n",
]


class FakeGitHub:
    def __init__(self, open_issues):
        self.open_issues = open_issues
        self.writes = []

    def call(self, method, path, body=None):
        if method == "GET" and "/jobs" in path:
            return {"jobs": JOBS}
        if method == "GET" and path.startswith("/issues?labels=nightly-next-feed-stale"):
            return self.open_issues
        self.writes.append((method, path, body))
        return {"number": 900}

    def job_log(self, job_id):
        assert job_id == 2, job_id
        return iter(LOG)


class RetryExhausted(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="retry-exhausted-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        # Pre-write all executable stubs on the main thread before entering ThreadPoolExecutor.
        prepared = []
        for name, dispatch_failures in (("backoff_retry", 1), ("exhaust_fail", 9)):
            d = base_dir / name
            d.mkdir()
            fake = d / "gh"
            fake.write_text(
                "#!/bin/sh\n"
                f"echo \"$*\" >> {d}/calls\n"
                "case \"$2\" in */actions/workflows/nightly.yml/runs*) echo '{\"workflow_runs\": []}'; exit 0;; esac\n"
                f"case \"$1\" in api) echo {SHA}; exit 0;; esac\n"
                f"n=$(grep -c '^workflow run' {d}/calls)\n"
                f"if [ \"$n\" -le {dispatch_failures} ]; then echo 'could not create workflow dispatch event: HTTP 500' >&2; exit 1; fi\n")
            fake.chmod(0o755)
            env = dict(os.environ, PATH=f"{d}:{os.environ['PATH']}", RETRY="0", SHA=SHA, RUN_ID="7",
                       RUN_ATTEMPT="1", GITHUB_REPOSITORY="o/r", RETRY_BACKOFF_SECONDS="0 0",
                       GITHUB_EVENT_NAME="workflow_dispatch", PYTHONDONTWRITEBYTECODE="1")
            prepared.append((name, d, env))

        def exec_case(item):
            name, d, env = item
            done = subprocess.run(["bash", str(RETRY)], env=env, capture_output=True, text=True,
                                  stdin=subprocess.DEVNULL, timeout=60)
            calls = (d / "calls").read_text().splitlines()
            return name, (done, calls)

        workers = min(2, max(1, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._retry_cases = dict(pool.map(exec_case, prepared))

    def test_the_job_log_read_allows_the_logs_escape_sequences(self):
        # gh exits 1 on a log with color escapes unless it is told to print them (2026-12-09).
        calls = []

        def run(cmd, **kwargs):
            calls.append(cmd)
            return subprocess.CompletedProcess(cmd, 0, "\x1b[36;1mline\x1b[0m\n", "")

        real, mod.run_bounded = mod.run_bounded, run
        try:
            lines = mod.GitHub("o/r").job_log(7)
        finally:
            mod.run_bounded = real
        self.assertEqual(lines, ["\x1b[36;1mline\x1b[0m\n"])
        [cmd] = calls
        self.assertIn("--allow-escape-sequences", cmd)
        self.assertEqual(cmd[-1], "repos/o/r/actions/jobs/7/logs")

    def test_comments_on_the_open_feed_stale_issue_with_head_step_and_error(self):
        # A labelled pull request (lower number) is not the incident: the issues list returns both.
        gh = FakeGitHub([{"number": 812}, {"number": 500, "pull_request": {}}, {"number": 640}])
        body = mod.message(gh, "44478285964", "1", SHA, "https://github.com", "o/r")
        self.assertEqual(mod.post(gh, body), "commented on #640")
        [(method, path, sent)] = gh.writes
        self.assertEqual((method, path), ("POST", "/issues/640/comments"))
        self.assertIn(SHA, sent["body"])
        self.assertIn("nightly-next-one / Bundle the cmux-tui client", sent["body"])
        self.assertIn(ERROR, sent["body"])
        self.assertIn("actions/runs/44478285964", sent["body"])
        self.assertNotIn("report-nightly-failure", sent["body"])

    def test_opens_the_issue_when_none_is_open(self):
        gh = FakeGitHub([])
        mod.post(gh, mod.message(gh, "1", "1", SHA, "https://github.com", "o/r"))
        [(method, path, sent)] = gh.writes
        self.assertEqual((method, path), ("POST", "/issues"))
        self.assertEqual(sent["labels"], ["nightly-next-feed-stale"])
        self.assertIn(ERROR, sent["body"])

    def test_error_line_prefers_a_named_error_over_the_exit_code(self):
        self.assertEqual(mod.error_line(["x\n", "##[error]tree X has no runner\n"]), "tree X has no runner")
        self.assertEqual(mod.error_line(["x\n", "why\n", "##[error]Process completed with exit code 1.\n"]), "why")

    def test_the_retry_script_runs_the_pager_on_exhaustion(self):
        # The detector for the bare-warning exit: a third failure must reach the pager, and the job must be allowed
        # to write issues.
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "python3"
            fake.write_text(f"#!/bin/sh\necho \"$@\" > {tmp}/called\n")
            fake.chmod(0o755)
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", RETRY="2", SHA=SHA, RUN_ID="7",
                       RUN_ATTEMPT="1", GITHUB_REPOSITORY="o/r")
            subprocess.run(["bash", str(RETRY)], env=env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
            called = (Path(tmp) / "called").read_text()
        self.assertIn("nightly_next_retry_exhausted.py", called)
        self.assertIn(f"--sha {SHA}", called)
        job = WORKFLOW.read_text().split("\n  retry-nightly-next:\n", 1)[1].split("\n  report-nightly-failure:\n", 1)[0]
        self.assertIn("issues: write", job)

    def _retry_with_fake_gh(self, tmp: str, dispatch_failures: int, backoff: str) -> subprocess.CompletedProcess:
        # A fake gh: the head read answers SHA; the first N dispatches fail as GitHub's HTTP 500 did in run
        # 45744507889, then one succeeds. Each call is logged.
        fake = Path(tmp) / "gh"
        fake.write_text(
            "#!/bin/sh\n"
            f"echo \"$*\" >> {tmp}/calls\n"
            "case \"$2\" in */actions/workflows/nightly.yml/runs*) echo '{\"workflow_runs\": []}'; exit 0;; esac\n"
            f"case \"$1\" in api) echo {SHA}; exit 0;; esac\n"
            f"n=$(grep -c '^workflow run' {tmp}/calls)\n"
            f"if [ \"$n\" -le {dispatch_failures} ]; then echo 'could not create workflow dispatch event: HTTP 500' >&2; exit 1; fi\n")
        fake.chmod(0o755)
        # GITHUB_EVENT_NAME is pinned, not inherited: on a push run of cmux-guards the runner's own "push" turned on
        # the sealed-checkpoint suppress read (#9216, tested in test_nightly_sealed_checkpoint_suppress.py) and
        # changed the gh calls this asserts (main run 49716322880).
        env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", RETRY="0", SHA=SHA, RUN_ID="7",
                   RUN_ATTEMPT="1", GITHUB_REPOSITORY="o/r", RETRY_BACKOFF_SECONDS=backoff,
                   GITHUB_EVENT_NAME="workflow_dispatch")
        return subprocess.run(["bash", str(RETRY)], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_failed_dispatch_backs_off_and_tries_again(self):
        # Run 45744507889: one HTTP 500 on the dispatch ended the retry loop. Now it backs off and dispatches again,
        # reading the head again first.
        done, calls = self._retry_cases["backoff_retry"]
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        # Read the head, then ask the same-commit check (nightly_next_same_sha_run.py) and the retry guard, one runs
        # read each, before each dispatch. Ask about the tip only once.
        self.assertEqual([c.split()[0] for c in calls],
                         ["api", "api", "api", "api", "workflow", "api", "api", "api", "workflow"])
        self.assertTrue(all("/actions/workflows/nightly.yml/runs?" in calls[i] for i in (2, 3, 6, 7)), calls)
        self.assertIn("trying again in 0 s", done.stdout)

    def test_dispatch_failures_past_the_backoff_fail_the_job(self):
        done, calls = self._retry_cases["exhaust_fail"]
        self.assertEqual(done.returncode, 1)
        self.assertEqual(sum(c.startswith("workflow run") for c in calls), 3)

    def test_the_retry_job_reads_scripts_from_the_mirror_before_github(self):
        job = WORKFLOW.read_text().split("\n  retry-nightly-next:\n", 1)[1].split("\n  fixit-handoff:\n", 1)[0]
        mirror = job.index("Read scripts/ci from the host's git mirror")
        checkout = job.index("uses: actions/checkout@")
        self.assertLess(mirror, checkout)
        self.assertIn("if: steps.mirror-scripts.outputs.ok != 'true'", job[mirror:checkout + 200])


def retry_calls(next_head: str, tip: str | None, tick_ok: bool = True) -> tuple[list[str], str]:
    """retry-ask-push-group.sh after a failed first run of SHA (RETRY empty), with nightly-next at `next_head` and
    feat-cmux-next at `tip` (None: the read fails); the gh calls it made, and its output."""
    with tempfile.TemporaryDirectory() as tmp:
        tip_answer = "exit 1" if tip is None else f"echo {tip}"
        tick = "exit 0" if tick_ok else "exit 1"
        (Path(tmp) / "gh").write_text(
            f'#!/bin/sh\necho "$*" >> {tmp}/calls\n'
            f'case "$*" in *heads/nightly-next*) echo {next_head};; *heads/feat-cmux-next*) {tip_answer};;\n'
            f'  *nightly-next-tick.yml*) {tick};; esac\n')
        (Path(tmp) / "gh").chmod(0o755)
        env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", RETRY="", SHA=SHA, RUN_ID="7", RUN_ATTEMPT="1",
                   GITHUB_REPOSITORY="o/r")
        proc = subprocess.run(["bash", str(RETRY)], env=env, check=True, capture_output=True, text=True, timeout=60)
        calls = Path(tmp) / "calls"
        return (calls.read_text().splitlines() if calls.exists() else []), proc.stdout


class RetryDispatchReserve(unittest.TestCase):
    # Run 49398687440 had 560 s left on the API hour at the first refusal. Advance a fake clock
    # only on sleep, so even the default four backoffs cost no wall time.
    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="retry-reserve-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        specs = (
            ("nearby", "1797285929", 300, False),
            ("move", "1797285929", 300, True),
            ("unusable_0", "1797285929", 0, False),
            ("unusable_111", "1797285929", 111, False),
            ("unusable_3600", "1797288999", 3600, False),
            ("unusable_unknown", "unknown", 300, False),
            ("unusable_past", "1797285368", 300, False),
        )
        scripts = {
            "date": 'cat now',
            "sleep": 'echo "$(( $(cat now) + $1 ))" > now',
            # The separate same-commit suite covers the probes. Record when the dispatch guard ran.
            "python3": 'case "$1" in */nightly_next_retry_guard.py) cat now >> probes;; esac\nexit 1',
            "git": 'if [ "$MOVE" = True ] && [ "$(cat now)" -ge 1797285929 ]; then '
                   'echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; else echo "$SHA"; fi',
            "gh": """[ "$1 $2 $3" = "workflow run nightly.yml" ] || exit 1
cat now >> dispatches
if [ "$(cat now)" -ge 1797285929 ]; then exit 0; fi
echo "gh: API rate limit exceeded: this token's hour has 0 core calls left, held for NIGHTLY attest and publish until $RESET (scripts/ci/api_call_log/gh, API_CALL_LOG_RESERVE_FLOOR=200)" >&2
exit 1""",
        }
        # Pre-write every executable stub on the main thread before spawning worker threads.
        prepared = []
        for label, reset, cap, move in specs:
            root = base_dir / label
            root.mkdir()
            (root / "now").write_text("1797285369\n")
            for name, script in scripts.items():
                (root / name).write_text(f"#!/bin/sh\n{script}\n")
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RETRY="0", SHA=SHA, RUN_ID="7",
                       RUN_ATTEMPT="1", GITHUB_REPOSITORY="o/r", RETRY_BACKOFF_SECONDS="",
                       RETRY_GH_WAIT_SECONDS=str(cap), RESET=reset, MOVE=str(move), PYTHONDONTWRITEBYTECODE="1")  # short knob: fake clock advances on sleep; tests retry reserve window arithmetic, never bounds a real call
            prepared.append((label, root, env))

        def exec_reserve(item):
            label, root, env = item
            result = subprocess.run(["bash", str(RETRY)], env=env, cwd=root, capture_output=True,
                                    text=True, stdin=subprocess.DEVNULL, timeout=20)
            probes = (root / "probes").read_text()
            dispatches_text = (root / "dispatches").read_text()
            times = [int(t) - 1797285369 for t in dispatches_text.splitlines()]
            return label, (result, probes, dispatches_text, times)

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._reserve_cases = dict(pool.map(exec_reserve, prepared))

    def replay(self, reset="1797285929", cap=300, move=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "now").write_text("1797285369\n")
            scripts = {
                "date": 'cat now',
                "sleep": 'echo "$(( $(cat now) + $1 ))" > now',
                # The separate same-commit suite covers the probes. Record when the dispatch guard ran.
                "python3": 'case "$1" in */nightly_next_retry_guard.py) cat now >> probes;; esac\nexit 1',
                "git": 'if [ "$MOVE" = True ] && [ "$(cat now)" -ge 1797285929 ]; then '
                       'echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb; else echo "$SHA"; fi',
                "gh": """[ "$1 $2 $3" = "workflow run nightly.yml" ] || exit 1
cat now >> dispatches
if [ "$(cat now)" -ge 1797285929 ]; then exit 0; fi
echo "gh: API rate limit exceeded: this token's hour has 0 core calls left, held for NIGHTLY attest and publish until $RESET (scripts/ci/api_call_log/gh, API_CALL_LOG_RESERVE_FLOOR=200)" >&2
exit 1""",
            }
            for name, script in scripts.items():
                (root / name).write_text(f"#!/bin/sh\n{script}\n")
                (root / name).chmod(0o755)
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", RETRY="0", SHA=SHA, RUN_ID="7",
                       RUN_ATTEMPT="1", GITHUB_REPOSITORY="o/r", RETRY_BACKOFF_SECONDS="",
                       RETRY_GH_WAIT_SECONDS=str(cap), RESET=reset, MOVE=str(move))  # short knob: fake clock advances on sleep; tests retry reserve window arithmetic, never bounds a real call
            result = subprocess.run(["bash", str(RETRY)], env=env, cwd=root, capture_output=True,
                                    text=True, stdin=subprocess.DEVNULL, timeout=20)
            self.assertEqual((root / "probes").read_text(), (root / "dispatches").read_text())
            times = [int(t) - 1797285369 for t in (root / "dispatches").read_text().splitlines()]
            return result, times

    def test_last_attempt_can_reach_a_nearby_reserve_reset(self):
        result, probes, dispatches_text, times = self._reserve_cases["nearby"]
        self.assertEqual(probes, dispatches_text)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(times, [0, 30, 90, 210, 562])

    def test_new_head_during_reserve_wait_takes_the_slot(self):
        result, probes, dispatches_text, times = self._reserve_cases["move"]
        self.assertEqual(probes, dispatches_text)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("nightly-next moved", result.stdout)
        self.assertEqual(times, [0, 30, 90, 210])

    def test_unusable_resets_keep_the_normal_backoff(self):
        for label, reset, cap in [
            ("unusable_0", "1797285929", 0), ("unusable_111", "1797285929", 111),
            ("unusable_3600", "1797288999", 3600), ("unusable_unknown", "unknown", 300),
            ("unusable_past", "1797285368", 300),
        ]:
            with self.subTest(reset=reset, cap=cap):
                result, probes, dispatches_text, times = self._reserve_cases[label]
                self.assertEqual(probes, dispatches_text)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(times, [0, 30, 90, 210, 450])


class RetryBuildsTheTip(unittest.TestCase):
    """Leo, 2026-11-25: "why so long that they didnt publish either tho cuz it's been 5h". Run 45589863477 retried
    92c8d92d9 (its Cargo.toml broken, the tip already fixed) while 6c8931ce2 waited: a failed commit that
    feat-cmux-next moved past asks main's tick to promote the newest buildable commit. The retry is still dispatched
    after the ask: its resolve step leaves to a promotion, or builds the commit when the tick promotes nothing (run
    47119512554 of a036303e9, 2026-12-03: the ask alone stopped the loop for over 2 h)."""

    NEWER = "6c8931ce22be5d14b26f4b103b652d764f7ab4cc"

    @classmethod
    def setUpClass(cls) -> None:
        base_dir = Path(tempfile.mkdtemp(prefix="retry-tip-"))
        cls.addClassCleanup(shutil.rmtree, base_dir, True)
        specs = (
            ("moved_tip", SHA, cls.NEWER, True),
            ("same_tip", SHA, SHA, True),
            ("unread_tip", SHA, None, True),
            ("refused_tick", SHA, cls.NEWER, False),
            ("moved_next", cls.NEWER, cls.NEWER, True),
        )
        prepared = []
        for label, next_head, tip, tick_ok in specs:
            d = base_dir / label
            d.mkdir()
            tip_answer = "exit 1" if tip is None else f"echo {tip}"
            tick = "exit 0" if tick_ok else "exit 1"
            gh = d / "gh"
            gh.write_text(
                f'#!/bin/sh\necho "$*" >> {d}/calls\n'
                f'case "$*" in *heads/nightly-next*) echo {next_head};; *heads/feat-cmux-next*) {tip_answer};;\n'
                f'  *nightly-next-tick.yml*) {tick};; esac\n')
            gh.chmod(0o755)
            env = dict(os.environ, PATH=f"{d}:{os.environ['PATH']}", RETRY="", SHA=SHA, RUN_ID="7", RUN_ATTEMPT="1",
                       GITHUB_REPOSITORY="o/r", PYTHONDONTWRITEBYTECODE="1")
            prepared.append((label, d, env))

        def exec_tip(item):
            label, d, env = item
            proc = subprocess.run(["bash", str(RETRY)], env=env, check=True, capture_output=True, text=True,
                                  timeout=60, stdin=subprocess.DEVNULL)
            calls_path = d / "calls"
            calls = calls_path.read_text().splitlines() if calls_path.exists() else []
            return label, (calls, proc.stdout)

        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._tip_cases = dict(pool.map(exec_tip, prepared))

    def dispatched_retry(self, calls):
        return [c for c in calls if "nightly_next_loop_retry=" in c]

    def test_moved_tip_asks_the_tick_and_still_dispatches_the_retry(self):
        calls, out = self._tip_cases["moved_tip"]
        tick = [i for i, c in enumerate(calls) if "nightly-next-tick.yml" in c and "--ref main" in c]
        retry = [i for i, c in enumerate(calls) if "nightly_next_loop_retry=1" in c]
        self.assertEqual(len(tick), 1, calls)
        self.assertEqual(len(self.dispatched_retry(calls)), 1, calls)
        self.assertEqual(len(retry), 1, calls)
        self.assertLess(tick[0], retry[0], calls)  # the tick is asked first, so its promotion can win the slot
        self.assertIn(self.NEWER, out)

    def test_failed_commit_still_the_tip_is_retried_as_itself(self):
        calls, _ = self._tip_cases["same_tip"]
        self.assertEqual(len(self.dispatched_retry(calls)), 1, calls)
        self.assertIn("nightly_next_loop_retry=1", self.dispatched_retry(calls)[0])
        self.assertFalse(any("nightly-next-tick.yml" in c for c in calls), calls)

    def test_unread_tip_or_refused_tick_retries_as_before(self):
        for label, tip, tick_ok in (("unread_tip", None, True), ("refused_tick", self.NEWER, False)):
            calls, _ = self._tip_cases[label]
            self.assertEqual(len(self.dispatched_retry(calls)), 1, (tip, tick_ok, calls))

    def test_moved_nightly_next_still_leaves_to_its_push_run(self):
        calls, _ = self._tip_cases["moved_next"]
        self.assertEqual(self.dispatched_retry(calls), [])
        self.assertFalse(any("nightly-next-tick.yml" in c for c in calls), calls)


if __name__ == "__main__":
    unittest.main()
