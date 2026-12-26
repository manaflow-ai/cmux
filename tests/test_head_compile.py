#!/usr/bin/env python3
"""scripts/ci/head_compile.py: the feat-cmux-next head compiles, and a red head names the merge that broke it.

2026-11-22 the head broke four times from merges that each passed alone (a stale Cargo.lock, a second
Supervisor::signal_due, a committed generated settings file, and #51052 calling qos helpers the #51319 revert
removed). Each test builds a scratch repository and replays that shape: two pull requests squash-merged one after
another, a check that passes on each alone, and fails on the head. No network, no compiler: the "compile" is a
small script that fails where the real one did.
"""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import multiprocessing
import multiprocessing.util
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "head_compile.py"


def load():
    spec = importlib.util.spec_from_file_location("head_compile", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    # Registered before it runs: its @dataclass reads the module's namespace through sys.modules (it has
    # `from __future__ import annotations`), and every HeadCompileTests test errored on load without this.
    sys.modules["head_compile"] = module
    spec.loader.exec_module(module)
    return module


SUPERVISOR = "cmux-tui/crates/cmux-tui-core/src/apps/supervisor.rs"
# The replayed compiler: two definitions of one fn in the file is the E0201 the crate failed with.
DUPLICATE_FN = r"""
import re, sys
text = open(sys.argv[1]).read()
names = re.findall(r"fn (\w+)", text)
dupes = sorted({n for n in names if names.count(n) > 1})
if dupes:
    print(f"error[E0201]: duplicate definitions with name `{dupes[0]}`")
    sys.exit(1)
"""


_HEAD_COMPILE_TEMPLATE = None


def _get_head_compile_template():
    global _HEAD_COMPILE_TEMPLATE
    if _HEAD_COMPILE_TEMPLATE is not None:
        return _HEAD_COMPILE_TEMPLATE
    base_dir = Path(tempfile.mkdtemp(prefix="cmux-head-compile-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=base_dir, pid=owner_pid: shutil.rmtree(p, ignore_errors=True) if os.getpid() == pid else None,
        exitpriority=0,
    )
    repo = Repo(base_dir / "repo")
    base_sha = repo.commit(
        "base",
        {SUPERVISOR: "impl Supervisor {\n    fn tick() {}\n}\n", "README.md": "hi\n"},
    )
    _HEAD_COMPILE_TEMPLATE = (repo.root, base_sha)
    return _HEAD_COMPILE_TEMPLATE


class Repo:
    def __init__(self, root: Path, init: bool = True):
        self.root = root
        if init:
            root.mkdir(parents=True)
            self.git("init", "-q", "--initial-branch=feat-cmux-next")

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
             "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", *args],
            cwd=self.root, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, message: str, files: dict[str, str]) -> str:
        for path, text in files.items():
            full = self.root / path
            full.parent.mkdir(parents=True, exist_ok=True)
            full.write_text(text)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", message)
        return self.git("rev-parse", "HEAD")


class HeadCompileTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.hc = load()
        tpl_repo, self.base = _get_head_compile_template()
        repo_path = Path(self.tmp.name) / "repo"
        shutil.copytree(tpl_repo, repo_path, symlinks=True)
        self.repo = Repo(repo_path, init=False)
        self.check = Path(self.tmp.name) / "check.py"
        self.check.write_text(DUPLICATE_FN)

    def signal_due_merges(self) -> tuple[str, str, str]:
        """#50100 and #50234 each add Supervisor::signal_due on the same base; squash-merged in that order."""
        one = "impl Supervisor {\n    fn tick() {}\n    fn signal_due() {}\n}\n"
        both = "impl Supervisor {\n    fn tick() {}\n    fn signal_due() {}\n    fn signal_due() {}\n}\n"
        first = self.repo.commit("Supervisor: the signal tell (#50100)", {SUPERVISOR: one})
        docs = self.repo.commit("docs: a typo (#50150)", {"README.md": "hello\n"})
        second = self.repo.commit("Extensions can be signal sources (#50234)", {SUPERVISOR: both})
        return first, docs, second

    def run_check(self, base: str, head: str, *extra: str) -> tuple[int, dict]:
        out = Path(self.tmp.name) / "verdict.json"
        cmd = f"{sys.executable} -I {self.check} {{tree}}/{SUPERVISOR}"
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "run", "--repo", str(self.repo.root), "--base", base, "--head", head,
             "--check", cmd, "--json", str(out), *extra],
            capture_output=True, text=True)
        self.assertIn(result.returncode, (0, 1), result.stdout + result.stderr)
        return result.returncode, json.loads(out.read_text())

    def test_a_red_head_names_the_merge_that_broke_it(self):
        _first, _docs, second = self.signal_due_merges()
        code, verdict = self.run_check(self.base, second)
        self.assertEqual(code, 1)
        self.assertEqual(verdict["verdict"], "fail")
        self.assertEqual(verdict["culprit"]["sha"], second)
        self.assertEqual(verdict["culprit"]["pr"], 50234)
        self.assertIn("duplicate definitions with name `signal_due`", verdict["errors"])

    def test_a_one_merge_range_names_it_without_a_probe(self):
        first, _docs, second = self.signal_due_merges()
        code, verdict = self.run_check(second + "~1", second)
        self.assertEqual(code, 1)
        self.assertEqual(verdict["culprit"]["pr"], 50234)
        self.assertEqual(verdict["probes"], [])

    def test_each_merge_alone_is_green(self):
        first, docs, _second = self.signal_due_merges()
        code, verdict = self.run_check(self.base, docs)
        self.assertEqual((code, verdict["verdict"]), (0, "pass"))

    def test_bisect_probes_only_commits_that_touch_compile_inputs(self):
        # A docs-only merge cannot break a compile: it is never probed, never named.
        _first, docs, second = self.signal_due_merges()
        code, verdict = self.run_check(self.base, second)
        self.assertNotIn(docs, verdict["probes"])
        self.assertNotIn(docs, [c["sha"] for c in verdict["candidates"]])

    def test_a_long_range_bisects_instead_of_probing_every_merge(self):
        files = {}
        for n in range(12):
            files = {f"cmux-tui/crates/x/src/f{n}.rs": f"fn f{n}() {{}}\n"}
            self.repo.commit(f"x: f{n} (#600{n:02d})", files)
        bad = self.repo.commit("x: the break (#60099)", {SUPERVISOR: "fn a() {}\nfn a() {}\n"})
        for n in range(3):
            self.repo.commit(f"x: after {n} (#601{n:02d})", {f"cmux-tui/crates/x/src/g{n}.rs": "fn g() {}\n"})
        head = self.repo.git("rev-parse", "HEAD")
        code, verdict = self.run_check(self.base, head, "--parallel", "4")
        self.assertEqual(verdict["culprit"]["sha"], bad)
        self.assertLessEqual(len(verdict["probes"]), 8, "16 candidates bisect in a few rounds, not one probe each")

    def test_a_head_already_red_is_not_bisected_again(self):
        # While the head stays red, each push would bisect the same range again: --no-bisect names the merges only.
        _first, _docs, second = self.signal_due_merges()
        code, verdict = self.run_check(self.base, second, "--no-bisect")
        self.assertEqual((code, verdict["probes"], verdict["culprit"]), (1, [], None))
        self.assertEqual(len(verdict["suspects"]), 2)

    def test_a_check_with_no_verdict_is_never_red(self):
        # A busy fleet or a lost runner answers 75: no verdict, so no merge is blamed and the run is not red.
        head = self.repo.commit("x (#70000)", {SUPERVISOR: "fn b() {}\n"})
        out = Path(self.tmp.name) / "v.json"
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "run", "--repo", str(self.repo.root), "--base", self.base,
             "--head", head, "--check", "exit 75", "--json", str(out)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(out.read_text())["verdict"], "none")

    def test_a_no_verdict_shows_the_checks_own_words(self):
        # Run 47461419992 (944edb5383c) reported only "No verdict ... (the check did not finish)" after 30 min, while
        # its fleet app check had finished red: the check's own words now reach the job log and the report.
        head = self.repo.commit("x (#70000)", {SUPERVISOR: "fn b() {}\n"})
        out = Path(self.tmp.name) / "v.json"
        result = subprocess.run(
            [sys.executable, "-I", str(SCRIPT), "run", "--repo", str(self.repo.root), "--base", self.base,
             "--head", head, "--check", "echo 'linux: queue timeout'; exit 75", "--json", str(out)],
            capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("linux: queue timeout", result.stderr)
        self.assertIn("linux: queue timeout", self.hc.report(json.loads(out.read_text())))

    def test_plan_reads_which_checks_a_change_needs(self):
        plan = self.hc.plan
        self.assertEqual(plan(["README.md", "docs/x.md"]), set())
        self.assertEqual(plan(["cmux-tui/Cargo.lock"]), {"app", "linux"})
        self.assertEqual(plan(["cmux-tui/crates/acpmux/src/qos.rs"]), {"app", "linux"})
        self.assertEqual(plan(["Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Schema/X.generated.swift"]), {"app"})
        self.assertEqual(plan(["ghostty-next"]), {"app", "linux"})
        self.assertEqual(plan(["scripts/ci/head_compile.py"]), {"app", "linux"})

    def test_the_pr_number_comes_from_the_squash_subject(self):
        self.assertEqual(self.hc.pr_of("acpmux: the daemon outranks the work (RFD 0049 R3) (#51052)"), 51052)
        self.assertEqual(self.hc.pr_of('Revert "Agent chat: no wait" (#51319)'), 51319)
        self.assertIsNone(self.hc.pr_of("cmux-app-ffi: Cargo.lock in sync"))


# What cmux-ci printed for the warm compile check of 4eb0d969 (cmux-tui artifacts run 46937633476, 2026-12-02 18:19Z):
# the build controller refused the `feat-parity-check.sh head-check BASE` step before anything ran, and cmux-ci
# exited 1, the code a red step gives.
REFUSED = """cmux-ci: warning: --queue-timeout 300 s is shorter than the p90 queue wait of class light steps (1562 s over the last 24 h); this client may stop waiting before the step starts (it stays queued).
cmux-ci: controller HTTP 400: invalid ci-step: script @FPC@ takes one of [sdk-rust sdk-msrv cef-shim-cpp web notices], [rust-workspace swift-portable] and one path, or [clippy-changed react-doctor] and one commit
Repair: https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md#builds-from-a-host-outside-the-company-tailnet
"""
REFUSED = REFUSED.replace("@FPC@", "scripts/ci/feat-parity-check.sh")  # deleted-ref-ok: the controller's recorded refusal
# A step that ran and found a compile error, as `cmux-ci run ... feat-parity-check.sh head-check BASE` prints it:
# step()'s "=== step NAME: CMD" lines, cargo's --message-format=short diagnostics (path:line:col: error[E...]),
# finish's summary (pass / FAIL (exit N)) and its own verdict, the worker's "ci-step KEY exited N", then cmux-ci's step
# end. The step's own output may quote a refusal (a nested client).
RAN_RED = """cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)
=== step every Cargo.lock matches its manifests: python3 scripts/cmux-next/cargo-locks.py check --strict --base aaaa
=== step cargo check --workspace --all-targets --locked (cmux-tui): bash -c cd cmux-tui && cargo check --workspace
   Compiling cmux-cloud-api v0.1.0
cmux-ci: controller HTTP 404: no such job (a nested client in the step's own output)
crates/cmux-cloud-api/src/lib.rs:240:31: error[E0308]: mismatched types
error: could not compile `cmux-cloud-api` (lib) due to 1 previous error

=== feat-parity-check summary (mode head-check)
step                                 result           seconds
every Cargo.lock matches its manifests pass             1
cargo check --workspace --all-targets --locked (cmux-tui) FAIL (exit 101)  212
feat-parity-check: RED (first red step exit 1)
ci-step head-compile-ffffffffffff exited 1
cmux-ci: step 9f2c41 failed on worker-1
"""
# The same step when the worker's rustc was killed (out of memory): cargo fails, head-check says RED, but no source
# error is named.
KILLED_RED = """cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)
=== step every Cargo.lock matches its manifests: python3 scripts/cmux-next/cargo-locks.py check --strict --base aaaa
=== step cargo check --workspace --all-targets --locked (cmux-tui): bash -c cd cmux-tui && cargo check --workspace
   Compiling cmux-tui-lib v0.1.0
error: could not compile `cmux-tui-lib` (lib)

Caused by:
  process didn't exit successfully: `rustc --crate-name cmux_tui_lib` (signal: 9, SIGKILL: kill)

=== feat-parity-check summary (mode head-check)
step                                 result           seconds
every Cargo.lock matches its manifests pass             1
cargo check --workspace --all-targets --locked (cmux-tui) FAIL (exit 101)  480
feat-parity-check: RED (first red step exit 1)
ci-step head-compile-ffffffffffff exited 1
cmux-ci: step 9f2c41 failed on worker-1
"""
# What `cmux-ci compile-check --app --release --tests` prints for a red commit (ci-client.py compile_check_verdict:
# one row per asked package, the app and, with --tests, cmux-tui).
APP_RED = """compile check job 7d1e0c
compile check app: failed (412 s)
compile check cmux-tui: passed (300 s)
compile check errors (1):
  Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift:12:5: error: cannot find 'x' in scope
"""
# A step the controller lost or ended without the step's own verdict: submitted, building, then no RED line.
STARTED = """cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)
=== step every Cargo.lock matches its manifests: python3 scripts/cmux-next/cargo-locks.py check --strict --base aaaa
   Compiling cmux-cloud-api v0.1.0
"""
# A step spilled to the overflow pool: cmux-ci streams only the controller's lines (linux_pool_overflow.go), and the
# step's output is its GitHub job log, each line behind its timestamp: `cmux-ci wait ID --full-log PATH` writes the
# controller's stored copy once it arrives, and `cmux-ci log ID` prints it or reads it through gh.
SPILLED = """cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)
controller: pool-overflow ci-step ended failure
cmux-ci: step 9f2c41 failed on pool-step-overflow: pool-overflow ci-step ended failure
"""
SPILL_LOG_RED = "".join(f"2026-12-02T21:12:58.{i:07d}Z {line}\n" for i, line in enumerate(RAN_RED.splitlines()[1:-2]))


def lock_only_red(lock: str) -> str:
    """head-check's log when cargo-locks found LOCK stale and cargo check of cmux-tui passed."""
    return RAN_RED.replace(
        "every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 1)").replace(
        "cargo check --workspace --all-targets --locked (cmux-tui) FAIL (exit 101)",
        "cargo check --workspace --all-targets --locked (cmux-tui) pass").replace(
        "crates/cmux-cloud-api/src/lib.rs:240:31: error[E0308]: mismatched types\n", "").replace(
        "error: could not compile `cmux-cloud-api` (lib) due to 1 previous error\n", "").replace(
        "=== step cargo check",
        f"stale: {lock}: does not match its manifests (cargo update --workspace --locked: drift)\n=== step cargo check")
# A fake cmux-ci, logging each call's first two words to FAKE_CALLS: `run` (the linux leg) and `compile-check` (the
# app leg) each print their FAKE_* file and exit with its FAKE_*_CODE; `wait ID --full-log PATH` writes FAKE_LOG to
# PATH when FAKE_FULL is 1 (else exits 74, no whole log), after hanging FAKE_WAIT_HANG seconds when set; `log ID`
# prints FAKE_LOG only when no whole log came (FAKE_FULL 0), so a test with a whole log passes only through `wait`.
FAKE_CLIENT = """#!/bin/bash
echo "$1 $2" >> "$FAKE_CALLS"
case "$1" in
  run) cat "$FAKE_RUN"; exit "$FAKE_RUN_CODE" ;;
  compile-check) cat "$FAKE_APP"; exit "$FAKE_APP_CODE" ;;
  wait) [[ "$2" == 9f2c41 && "$3" == --full-log ]] || exit 2
        [[ -z "${FAKE_WAIT_HANG:-}" ]] || exec sleep "$FAKE_WAIT_HANG"
        [[ "$FAKE_FULL" == 1 ]] || exit 74
        cp "$FAKE_LOG" "$4"; exit 1 ;;
  log) [[ "$2" == 9f2c41 ]] || exit 2
       if [[ "$FAKE_FULL" == 1 ]]; then echo "fake cmux-ci: log read although wait --full-log wrote the whole log"; exit 1; fi
       cat "$FAKE_LOG"; exit 0 ;;
esac
exit 2
"""


class HeadCompileReadsTheClient(unittest.TestCase):
    """scripts/ci/head-compile.sh reads cmux-ci's exit and words: a refused step is no verdict, never red.

    2026-12-02 from 17:04Z (cmux#72981 let the cmux-tui artifacts warm compile check run): the
    controller refused every `feat-parity-check.sh head-check BASE` step with HTTP 400, cmux-ci exited 1, and
    head-compile.sh read that as "linux red". cmux-tui-compile-beside.sh then cancelled every feat-cmux-next tree
    run's Linux build legs, no cmux-tui tree was published, and the NIGHTLY could promote nothing for hours."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.client = self.dir / "cmux-ci"
        self.client.write_text(FAKE_CLIENT)
        self.client.chmod(0o755)

    def tearDown(self):
        self.tmp.cleanup()

    def env(self, run: tuple[int, str], app: tuple[int, str] = (0, "app compiles\n"), log: str = "",
            full: bool = True) -> dict[str, str]:
        (self.dir / "log.txt").write_text(log)
        (self.dir / "run.txt").write_text(run[1])
        (self.dir / "app.txt").write_text(app[1])
        env = {**os.environ, "CMUX_CI_CLIENT": str(self.client), "FAKE_RUN": str(self.dir / "run.txt"),
               "FAKE_RUN_CODE": str(run[0]), "FAKE_APP": str(self.dir / "app.txt"), "FAKE_APP_CODE": str(app[0]),
               "FAKE_LOG": str(self.dir / "log.txt"), "FAKE_FULL": "1" if full else "0", "RUNNER_TEMP": str(self.dir),
               "GITHUB_OUTPUT": str(self.dir / "github-output"), "FAKE_CALLS": str(self.dir / "calls.txt")}
        env.pop("HEAD_COMPILE", None)
        return env

    def calls(self) -> list[str]:
        path = self.dir / "calls.txt"
        return path.read_text().splitlines() if path.exists() else []

    def head_compile(self, checks: str, env: dict[str, str]) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(ROOT / "scripts/ci/head-compile.sh"), "f" * 40, "a" * 40, checks],
                              capture_output=True, text=True, env=env, timeout=60)

    def compile_beside(self, env: dict[str, str]) -> tuple[subprocess.CompletedProcess, str]:
        """cmux-tui-compile-beside.sh with the real head-compile.sh beside it: red=true is what cancels the tree run's
        Linux build legs (stop-linux-legs-on-compile-red in cmux-tui-artifacts.yml)."""
        (self.dir / "github-output").unlink(missing_ok=True)
        done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-tui-compile-beside.sh"), "f" * 40, "a" * 40],
                              capture_output=True, text=True, env=env, timeout=60)
        lines = (self.dir / "github-output").read_text().split()
        self.verdict = next((line for line in lines if line.startswith("verdict=")), None)
        return done, next((line for line in lines if line.startswith("red=")), "")

    # stop-linux-legs-on-compile-red runs on `verdict` and passes on `compiles`: while it ran only on a red, every
    # later base run skipped it and base-red readers kept run 46958724245's compile red (2026-12-02) for a day.
    def test_the_verdict_output_tells_compiles_red_and_none_apart(self):
        stub = self.dir / "head-compile-stub.sh"
        stub.write_text('exit "$STUB_CODE"\n')
        for code, want in ((0, ("red=false", "verdict=compiles")), (1, ("red=true", "verdict=red")),
                           (75, ("red=false", "verdict=none"))):
            with self.subTest(code=code):
                env = {**self.env((0, "")), "HEAD_COMPILE": str(stub), "STUB_CODE": str(code)}
                done, red = self.compile_beside(env)
                self.assertEqual((done.returncode, red, self.verdict), (0, *want), done.stdout)

    def test_the_stop_job_runs_and_passes_when_the_commit_compiles(self):
        flow = (ROOT / ".github/workflows/cmux-tui-artifacts.yml").read_text()
        job = flow[flow.index("  stop-linux-legs-on-compile-red:"):]
        job = job[:job.index("\n  # ", 1)]
        self.assertIn("needs.compile-check-fleet.outputs.verdict == 'compiles'", job)
        self.assertIn('if [[ "$RED" != "true" ]]; then', job)
        self.assertIn("verdict: ${{ steps.check.outputs.verdict }}", flow)

    def test_a_refused_step_is_no_verdict_never_red(self):
        done = self.head_compile("linux", self.env((1, REFUSED)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertIn("refused", done.stdout)

    def test_a_refused_app_compile_is_no_verdict_never_red(self):
        # Today's `cmux-ci compile-check` turns a refused submit into 69 itself; this holds the script to the same
        # reading if a client ever exits 1 on one.
        refused = REFUSED.replace("script scripts/ci/feat-parity-check.sh takes", "compile-check takes")  # deleted-ref-ok: the controller's recorded refusal
        done = self.head_compile("app", self.env((0, ""), (1, refused)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("app red", done.stdout)

    def test_a_step_that_ran_red_is_red(self):
        # The control: a compile error is still red, though the step's own output quotes a refusal.
        done = self.head_compile("linux", self.env((1, RAN_RED)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_refusal_while_following_a_step_is_no_verdict(self):
        # Submitted, then a 4xx before the step gave its verdict: the step's result is unknown, not red.
        lost = STARTED + "cmux-ci: controller HTTP 404: no such job\nRepair: https://example.invalid/repair\n"
        done = self.head_compile("linux", self.env((1, lost)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_the_steps_own_red_is_the_verdict_whatever_cmux_ci_said_after(self):
        # The step printed its RED, then cmux-ci lost it (a 4xx while reading the end): the head is red.
        lost = RAN_RED.replace("cmux-ci: step 9f2c41 failed on worker-1\n",
                               "cmux-ci: controller HTTP 404: no such job\nRepair: https://example.invalid/repair\n")
        done = self.head_compile("linux", self.env((1, lost)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_red_leg_beside_a_refused_one_is_red(self):
        done = self.head_compile("app,linux", self.env((1, REFUSED), (1, APP_RED)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("app red", done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_controller_error_at_the_submit_is_no_verdict(self):
        # A 500 (not one of the busy codes 429, 502, 503, 504 that exit 69) at the submit: nothing ran, so no leg
        # gives a verdict.
        failed = ("cmux-ci: controller HTTP 500: internal error\n"
                  "Repair: https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md\n")
        done = self.head_compile("app,linux", self.env((1, failed), (1, failed)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertNotIn("app red", done.stdout)

    def test_a_client_that_gave_up_is_no_verdict(self):
        # cmux-ci's own error (a RuntimeError, ValueError or OSError) exits 1 too, ending on its "Repair: " line.
        gave_up = ("cmux-ci: unreadable answer from the controller\n"
                   "Repair: https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md\n")
        done = self.head_compile("app,linux", self.env((1, STARTED + gave_up), (1, "compile check job 7d1e0c\n" + gave_up)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertNotIn("app red", done.stdout)
        self.assertIn("gave up", done.stdout)

    def test_an_uncaught_client_error_on_the_app_leg_is_no_verdict(self):
        crashed = ("compile check job 7d1e0c\nTraceback (most recent call last):\n  File \"ci-client.py\", line 1\n"
                   "KeyError: 'state'\n")
        done = self.head_compile("app", self.env((0, ""), (1, crashed)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("app red", done.stdout)

    def test_a_setup_error_in_a_lost_step_is_no_verdict(self):
        # feat-parity-check's own setup failures ("error: rustup which cargo failed", exit 3) and git's "error: "
        # lines are no compile error; the step was then lost before its end.
        lost = (STARTED + "error: rustup which cargo failed in /w/cmux-tui\nerror: some refs could not be fetched\n"
                "cmux-ci: controller HTTP 404: no such job\nRepair: https://example.invalid/repair\n")
        done = self.head_compile("linux", self.env((1, lost)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_cancelled_step_is_no_verdict(self):
        # `cmux-ci cancel` (an operator, an agent): cmux-ci prints "step ID cancelled on W" and exits 1.
        done = self.head_compile("linux", self.env((1, STARTED + "cmux-ci: step 9f2c41 cancelled on worker-1\n")))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertIn("no feat-parity-check verdict", done.stdout)

    def test_a_step_failed_by_its_worker_is_no_verdict(self):
        # Failed with no exit code (the worker's fault): cmux-ci exits 1, and the script never gave its verdict.
        ended = STARTED + "cmux-ci: step 9f2c41 failed on worker-1: signal: terminated\n"
        done = self.head_compile("linux", self.env((1, ended)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_an_earlier_runs_red_is_not_this_runs_verdict(self):
        # The step restarted (a lost lease): only the new run's log is its verdict, and that run was then cancelled.
        restarted = (RAN_RED.replace("cmux-ci: step 9f2c41 failed on worker-1\n", "")
                     + "\ncmux-ci: the step restarted; its log starts again\n" + STARTED
                     + "cmux-ci: step 9f2c41 cancelled on worker-2\n")
        done = self.head_compile("linux", self.env((1, restarted)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_killed_rustc_under_a_red_is_no_verdict(self):
        # A runner fault (rustc killed for memory) makes head-check say RED with no source error: never a compile red.
        done = self.head_compile("linux", self.env((1, KILLED_RED)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertIn("runner fault", done.stdout)

    def test_a_source_error_beside_a_killed_rustc_is_red(self):
        both = KILLED_RED.replace("   Compiling cmux-tui-lib v0.1.0\n", "crates/a/src/lib.rs:1:1: error[E0425]: cannot find value `x`\n")
        done = self.head_compile("linux", self.env((1, both)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_failed_lock_row_without_the_stale_line_is_no_lock_evidence(self):
        # A stale lock is cargo-locks' own "stale: ..." line. The lock row's exit 1 alone is no evidence: an uncaught
        # Python exception exits 1 too. Beside a killed rustc that is no verdict; the stale line makes it red (below).
        crashed = KILLED_RED.replace("every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 1)")
        done = self.head_compile("linux", self.env((1, crashed)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_red_read_before_cmux_ci_timed_out_is_red(self):
        # The RED was streamed, then cmux-ci's own wait ran out (124): the step's verdict stands.
        timed_out = RAN_RED.replace("cmux-ci: step 9f2c41 failed on worker-1\n", "cmux-ci: timed out following step 9f2c41\n")
        done = self.head_compile("linux", self.env((124, timed_out)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_spilled_steps_red_is_read_from_its_whole_log(self):
        done = self.head_compile("linux", self.env((1, SPILLED), log=SPILL_LOG_RED))
        self.assertEqual([c for c in self.calls() if not c.startswith("run ")], ["wait 9f2c41"], done.stdout)
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("ran on the overflow pool", done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_spilled_steps_red_is_read_through_cmux_ci_log_when_no_whole_log_came(self):
        log = "cmux-ci: step 9f2c41 ran on Blacksmith; its output is GitHub Actions run 1's job log:\n" + SPILL_LOG_RED
        done = self.head_compile("linux", self.env((1, SPILLED), log=log, full=False))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_step_spilled_under_the_old_worker_name_is_read_too(self):
        old = SPILLED.replace("pool-step-overflow", "blacksmith-step-overflow")
        done = self.head_compile("linux", self.env((1, old), log=SPILL_LOG_RED))
        self.assertEqual(done.returncode, 1, done.stdout)

    def test_a_spilled_step_with_no_verdict_in_its_job_log_is_no_verdict(self):
        unread = "cmux-ci: could not read it here (gh exited 1); read it with: gh api ...\n"
        done = self.head_compile("linux", self.env((1, SPILLED), log=unread, full=False))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_broken_cache_error_code_under_a_red_is_no_verdict(self):
        # rustc's metadata errors (E0460-E0464, E0514, E0519, E0523, E0786) are a broken warm target, the build legs'
        # RUNNER_CODES, even with a span in short format.
        broken = KILLED_RED.replace(
            "  process didn't exit successfully: `rustc --crate-name cmux_tui_lib` (signal: 9, SIGKILL: kill)\n",
            "").replace("   Compiling cmux-tui-lib v0.1.0\n",
                        "crates/cmux-tui-lib/src/lib.rs:3:5: error[E0786]: found invalid metadata files for crate `serde`\n")
        done = self.head_compile("linux", self.env((1, broken)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertIn("runner fault", done.stdout)

    def test_rustc_out_of_memory_abort_under_a_red_is_no_verdict(self):
        oom = KILLED_RED.replace("(signal: 9, SIGKILL: kill)", "(signal: 6, SIGABRT: process abort signal)").replace(
            "   Compiling cmux-tui-lib v0.1.0\n", "memory allocation of 4294967296 bytes failed\n")
        done = self.head_compile("linux", self.env((1, oom)))
        self.assertEqual(done.returncode, 75, done.stdout)

    def test_a_lock_check_that_could_not_judge_is_no_verdict(self):
        # cargo-locks exits 2 when it could not judge (a network error, a timeout); cargo check itself passed.
        unjudged = RAN_RED.replace("every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 2)").replace(
            "cargo check --workspace --all-targets --locked (cmux-tui) FAIL (exit 101)",
            "cargo check --workspace --all-targets --locked (cmux-tui) pass").replace(
            "crates/cmux-cloud-api/src/lib.rs:240:31: error[E0308]: mismatched types\n", "").replace(
            "error: could not compile `cmux-cloud-api` (lib) due to 1 previous error\n", "")
        done = self.head_compile("linux", self.env((1, unjudged)))
        self.assertEqual(done.returncode, 75, done.stdout)

    def test_a_stale_lock_is_red_even_beside_a_runner_fault(self):
        stale = KILLED_RED.replace("every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 1)").replace(
            "=== step cargo check", "stale: cmux-tui/Cargo.lock: does not match its manifests (cargo update --workspace --locked: drift)\n=== step cargo check")
        done = self.head_compile("linux", self.env((1, stale)))
        self.assertEqual(done.returncode, 1, done.stdout)

    # Red only on positive evidence: a source error or cargo-locks' stale line. Whatever else failed under a RED (the
    # network, the compiler wrapper, a crashed check, a fault no list names) is no verdict. Review of #73049 at
    # db5cb3b8 (FIX): each of these read red, and head_compile.py would have blamed a merge for them.
    def test_a_network_failure_under_a_red_is_no_verdict(self):
        offline = KILLED_RED.replace("every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 2)").replace(
            "   Compiling cmux-tui-lib v0.1.0\nerror: could not compile `cmux-tui-lib` (lib)\n\nCaused by:\n"
            "  process didn't exit successfully: `rustc --crate-name cmux_tui_lib` (signal: 9, SIGKILL: kill)\n",
            "error: failed to download from `https://index.crates.io/se/rd/serde`\n\nCaused by:\n"
            "  [28] Timeout was reached (Connection timed out after 30001 milliseconds)\n")
        self.assertNotIn("SIGKILL", offline)
        done = self.head_compile("linux", self.env((1, offline)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_compiler_wrapper_failure_under_a_red_is_no_verdict(self):
        wrapper = KILLED_RED.replace(
            "  process didn't exit successfully: `rustc --crate-name cmux_tui_lib` (signal: 9, SIGKILL: kill)\n",
            "  process didn't exit successfully: `sccache rustc --crate-name cmux_tui_lib` (exit status: 2)\n"
            "  --- stderr\n  sccache: error: Server startup failed: cache storage failed to read: Unexpected (temporary)\n")
        self.assertNotIn("SIGKILL", wrapper)
        done = self.head_compile("linux", self.env((1, wrapper)))
        self.assertEqual(done.returncode, 75, done.stdout)

    def test_a_crashed_lock_check_beside_a_passing_cargo_check_is_no_verdict(self):
        crashed = RAN_RED.replace("every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 1)").replace(
            "cargo check --workspace --all-targets --locked (cmux-tui) FAIL (exit 101)",
            "cargo check --workspace --all-targets --locked (cmux-tui) pass").replace(
            "crates/cmux-cloud-api/src/lib.rs:240:31: error[E0308]: mismatched types\n",
            "Traceback (most recent call last):\nsubprocess.CalledProcessError: Command '['git', 'ls-files']' returned non-zero exit status 128.\n").replace(
            "error: could not compile `cmux-cloud-api` (lib) due to 1 previous error\n", "")
        done = self.head_compile("linux", self.env((1, crashed)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_coded_rustc_error_without_a_span_is_red(self):
        # rustc prints some errors with no path (a crate-level error); its code is the evidence, as in the build legs'
        # compile_error (RUSTC_ERROR outside RUNNER_CODES).
        spanless = RAN_RED.replace("crates/cmux-cloud-api/src/lib.rs:240:31: error[E0308]: mismatched types",
                                   "error[E0601]: `main` function not found in crate `cmux_cloud_api`")
        done = self.head_compile("linux", self.env((1, spanless)))
        self.assertEqual(done.returncode, 1, done.stdout)

    def test_a_cancelled_spilled_step_is_not_waited_for(self):
        # The controller stores no job log for a cancelled step (step_spill_full_log.go): `wait --full-log` would sit
        # its whole 600 s for nothing. Only a spilled step that failed is read.
        cancelled = SPILLED.replace("failed on pool-step-overflow", "cancelled on pool-step-overflow")
        done = self.head_compile("linux", self.env((1, cancelled), log=SPILL_LOG_RED))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertEqual([c for c in self.calls() if not c.startswith("run ")], [], done.stdout)

    def test_a_spill_log_that_never_comes_is_given_up_on_in_bounded_time(self):
        # cmux-tui-compile-beside.sh runs this inside a 25-minute job: the spill reads are bounded
        # (HEAD_COMPILE_SPILL_WAIT each), so a hung read is no verdict, not a job killed with no verdict at all.
        env = {**self.env((1, SPILLED), log=SPILL_LOG_RED, full=False), "FAKE_WAIT_HANG": "50", "HEAD_COMPILE_SPILL_WAIT": "2"}
        started = time.monotonic()
        done = self.head_compile("linux", env)
        self.assertLess(time.monotonic() - started, 30, done.stdout)
        self.assertEqual(done.returncode, 1, done.stdout)  # the bounded wait gave up, then `cmux-ci log` read the RED

    def test_the_lines_read_here_are_the_ones_head_check_prints(self):
        # The contract: head-check ends in finish, whose RED line is the one head-compile.sh reads; it runs cargo-locks
        # (whose stale line is read here) and cargo check (whose short-format errors are); the runner fault codes are
        # the build legs' own.
        script = (ROOT / "scripts" / "ci" / "feat-parity-check.sh").read_text()
        reader = (ROOT / "scripts/ci/head-compile.sh").read_text()
        self.assertIn('echo "feat-parity-check: RED (first red step exit $first_rc)"', script)
        self.assertIn("printf '%-36s %-16s %s\\n' \"$a\" \"$b\" \"$c\"", script)
        self.assertIn('"FAIL (exit $rc)"', script)
        head_check = script[script.index('if [[ "$mode" == head-check ]]; then'):]
        head_check = head_check[:head_check.index("\nfi\n") + 1]
        self.assertIn("first_rc=1", head_check)
        self.assertIn("  finish\n", head_check)
        self.assertIn('step "every Cargo.lock matches its manifests"', head_check)
        self.assertIn('step "cargo check --workspace --all-targets --locked (cmux-tui)"', head_check)
        self.assertIn("/^feat-parity-check: RED /", reader)
        self.assertIn("/^stale: ([^ ]*\\/)?Cargo\\.lock: does not match its manifests/", reader)
        # A lock-only red outside HEAD_COMPILE_LOCKS passes only when every other row of finish's summary passed.
        self.assertIn('echo "=== feat-parity-check summary (mode $mode', script)
        self.assertIn("/^=== feat-parity-check summary /", reader)
        self.assertIn("!/^every Cargo\\.lock matches its manifests /", reader)
        self.assertIn("summary && /^cargo check .* pass +[0-9]+$/", reader)
        self.assertIn("""print(f"stale: {root + '/' if root else ''}Cargo.lock: does not match its manifests ({why})")""",
                      (ROOT / "scripts/cmux-next/cargo-locks.py").read_text())
        retry = (ROOT / "scripts/ci/cmux_tui_linux_retry_plan.py").read_text()
        codes = re.search(r'RUNNER_CODES = frozenset\(\{([^}]*)\}\)', retry).group(1)
        self.assertEqual(sorted(re.findall(r'"(\d{4})"', codes)), ["0460", "0461", "0462", "0463", "0464", "0514", "0519",
                                                                 "0523", "0786"])
        self.assertIn("E0(46[0-4]|514|519|523|786)", reader)

    def test_a_refused_warm_check_cancels_no_build_leg(self):
        done, output = self.compile_beside(self.env((1, REFUSED)))
        self.assertEqual((done.returncode, output), (0, "red=false"), done.stdout)
        self.assertNotIn("::error", done.stdout)
        self.assertIn("no fast compile verdict", done.stdout)

    def test_a_compile_error_still_cancels_the_build_legs(self):
        done, output = self.compile_beside(self.env((1, RAN_RED)))
        self.assertEqual((done.returncode, output), (0, "red=true"), done.stdout)
        self.assertIn("error[E0308]: mismatched types", done.stdout)

    # A stale lock reds head-check in whatever workspace it is (head_compile.py still blames the merge for it), but the
    # Linux build legs build only some workspaces with --locked: a stale lock none of them reads would fail none of
    # them, so it must not cancel them. Before, any stale lock in the tree (30 workspaces) cancelled every Linux leg of
    # the tree run, and no cmux-tui tree was published for a lock the legs never read.
    def test_a_stale_lock_no_build_leg_reads_cancels_no_build_leg(self):
        # The cloud server builds only on the macOS legs (cmux-tui-build-package.yml "Build cmux-cloud app server",
        # macos-cross.sh), which this never cancels. Review of #73223 at bf4aeacc (FIX): it was in LEG_LOCKS.
        for lock in ("Native/DiffSidecar/Cargo.lock", "first-party-apps/cloud/server/Cargo.lock"):
            with self.subTest(lock=lock):
                env = self.env((1, lock_only_red(lock)))
                self.assertEqual(self.head_compile("linux", env).returncode, 1)  # head_compile.py's red, as before
                done, output = self.compile_beside(env)
                self.assertEqual((done.returncode, output), (0, "red=false"), done.stdout)
                self.assertNotIn("::error", done.stdout)
                self.assertIn(f"the only red is a stale lock outside HEAD_COMPILE_LOCKS ({lock})", done.stdout)

    def test_a_stale_lock_a_build_leg_reads_cancels_the_legs(self):
        for lock in ("cmux-tui/Cargo.lock", "cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.lock"):
            with self.subTest(lock=lock):
                done, output = self.compile_beside(self.env((1, lock_only_red(lock))))
                self.assertEqual((done.returncode, output), (0, "red=true"), done.stdout)
                self.assertIn(f"::error title=cmux-tui does not compile::{'f' * 12}: stale: {lock}", done.stdout)

    def test_the_annotation_names_the_lock_a_leg_reads_not_the_first_stale_one(self):
        # cargo-locks prints its stale locks sorted: one no leg reads can come first.
        both = lock_only_red("cmux-tui/Cargo.lock").replace(
            "stale: cmux-tui/Cargo.lock", "stale: Native/DiffSidecar/Cargo.lock: does not match its manifests (drift)\n"
            "stale: cmux-tui/Cargo.lock")
        done, output = self.compile_beside(self.env((1, both)))
        self.assertEqual(output, "red=true", done.stdout)
        self.assertIn(f"::error title=cmux-tui does not compile::{'f' * 12}: stale: cmux-tui/Cargo.lock", done.stdout)

    def test_the_lock_list_may_be_split_by_any_whitespace(self):
        env = {**self.env((1, lock_only_red("cmux-tui/Cargo.lock"))),
               "HEAD_COMPILE_LOCKS": "first-party-apps/x/Cargo.lock\n\tcmux-tui/Cargo.lock\n"}
        self.assertEqual(self.head_compile("linux", env).returncode, 1)

    def test_a_stale_lock_no_leg_reads_passes_only_beside_a_passing_cargo_check_row(self):
        # Exit 13 ("compiles") on positive evidence: finish's summary says cargo check passed, not just that no row failed.
        rowless = lock_only_red("Native/DiffSidecar/Cargo.lock").replace(
            "cargo check --workspace --all-targets --locked (cmux-tui) pass  212\n", "")
        self.assertNotIn("(cmux-tui) pass", rowless)
        env = {**self.env((1, rowless)), "HEAD_COMPILE_LOCKS": "cmux-tui/Cargo.lock"}
        self.assertEqual(self.head_compile("linux", env).returncode, 75)

    def test_a_stale_lock_no_leg_reads_beside_a_runner_fault_is_no_verdict_for_the_legs(self):
        # cargo check failed with no source error (a killed rustc): what the legs build has no verdict, and a lock they
        # do not read is no evidence about it.
        stale = KILLED_RED.replace(
            "every Cargo.lock matches its manifests pass", "every Cargo.lock matches its manifests FAIL (exit 1)").replace(
            "=== step cargo check", "stale: Native/DiffSidecar/Cargo.lock: does not match its manifests (drift)\n=== step cargo check")
        done, output = self.compile_beside(self.env((1, stale)))
        self.assertEqual((done.returncode, output), (0, "red=false"), done.stdout)
        self.assertIn("no fast compile verdict", done.stdout)

    def test_the_locks_that_cancel_the_legs_are_the_ones_the_legs_build(self):
        # cmux-tui-compile-beside.sh's LEG_LOCKS is every Cargo.lock of a workspace that a step of
        # cmux-tui-build-package.yml's build job a Linux leg runs builds (its working directory and the manifests it
        # names, relative to cmux-tui), so a workspace a Linux leg starts to build joins the list. A step whose `if:`
        # needs macOS or a darwin_on_linux leg never runs on the Linux legs stop-linux-legs-on-compile-red cancels.
        # cmux-rd's own build (build-channel.sh) is optional: a red there is a warning.
        wf = (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text()
        build = wf[wf.index("\n  build:\n"):wf.index("\n  cross-build-windows:\n")]
        dirs: set[str] = set()
        for step in build.split("\n      - name: ")[1:]:
            cond = re.search(r"^        if: (.*(?:\n {10,}.*)*)", step, re.M)
            cond = cond.group(1) if cond else ""
            # Only a condition every leg of which must hold (no ||) can rule a Linux leg out.
            conjuncts = [c.strip().strip("()") for c in cond.replace("${{", "").replace("}}", "").split("&&")]
            if "||" not in cond and {"runner.os == 'macOS'", "matrix.darwin_on_linux"} & set(conjuncts):
                continue
            dirs |= set(re.findall(r"working-directory: (\S+)", step))
            for manifest in re.findall(r"([\w./-]*)Cargo\.toml", step):
                d = manifest.rstrip("/")
                dirs.add(d if d and (ROOT / d).is_dir() else f"cmux-tui/{d}".rstrip("/"))
        built = sorted(f"{d}/Cargo.lock" for d in dirs if (ROOT / d / "Cargo.lock").is_file())
        self.assertIn("cmux-tui/bindings/examples/rust-agent-screen-detection/Cargo.lock", built)
        self.assertNotIn("first-party-apps/cloud/server/Cargo.lock", built)
        beside = (ROOT / "scripts/ci/cmux-tui-compile-beside.sh").read_text()
        listed = re.search(r'^LEG_LOCKS="([^"]*)"$', beside, re.M)
        self.assertIsNotNone(listed, "cmux-tui-compile-beside.sh names the locks the legs build (LEG_LOCKS)")
        self.assertEqual(sorted(listed.group(1).split()), built)

    def test_a_spill_wait_of_zero_reads_no_spill_log(self):
        # HEAD_COMPILE_SPILL_WAIT=0 means do not wait. It was perl's alarm 0: no limit at all.
        for zero in ("0", "00"):
            with self.subTest(wait=zero):
                (self.dir / "calls.txt").unlink(missing_ok=True)
                env = {**self.env((1, SPILLED), log=SPILL_LOG_RED), "HEAD_COMPILE_SPILL_WAIT": zero}
                done = self.head_compile("linux", env)
                self.assertEqual([c for c in self.calls() if not c.startswith("run ")], [], done.stdout)
                self.assertEqual(done.returncode, 75, done.stdout)



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    unexpected = [str(t) for t in result.unexpectedSuccesses]
    return (result.testsRun, len(result.skipped), len(result.expectedFailures), failures, errors, unexpected)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_HEAD_COMPILE_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    _get_head_compile_template()
    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    total_expected_failures = 0
    all_failures = []
    all_errors = []
    all_unexpected = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, exp_fail, failures, errors, unexpected in pool.imap_unordered(
            _run_case_worker, work, chunksize=1
        ):
            total_run += tests_run
            total_skipped += skipped
            total_expected_failures += exp_fail
            all_failures.extend(failures)
            all_errors.extend(errors)
            all_unexpected.extend(unexpected)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    for test_id in all_unexpected:
        sys.stderr.write("=" * 70 + "\n")
        sys.stderr.write(f"UNEXPECTED SUCCESS: {test_id}\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors or all_unexpected:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        if total_expected_failures:
            parts.append(f"expected failures={total_expected_failures}")
        if all_unexpected:
            parts.append(f"unexpected successes={len(all_unexpected)}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    infos = []
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_expected_failures:
        infos.append(f"expected failures={total_expected_failures}")
    if infos:
        sys.stderr.write(f"OK ({', '.join(infos)})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
