#!/usr/bin/env python3
"""scripts/ci/head_compile.py: the feat-cmux-next head compiles, and a red head names the merge that broke it.

2026-11-22 the head broke four times from merges that each passed alone (a stale Cargo.lock, a second
Supervisor::signal_due, a committed generated settings file, and #51052 calling qos helpers the #51319 revert
removed). Each test builds a scratch repository and replays that shape: two pull requests squash-merged one after
another, a check that passes on each alone, and fails on the head. No network, no compiler: the "compile" is a
small script that fails where the real one did.
"""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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


class Repo:
    def __init__(self, root: Path):
        self.root = root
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
        self.repo = Repo(Path(self.tmp.name) / "repo")
        self.check = Path(self.tmp.name) / "check.py"
        self.check.write_text(DUPLICATE_FN)
        self.base = self.repo.commit("base", {SUPERVISOR: "impl Supervisor {\n    fn tick() {}\n}\n",
                                              "README.md": "hi\n"})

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
cmux-ci: controller HTTP 400: invalid ci-step: script scripts/ci/feat-parity-check.sh takes one of [sdk-rust sdk-msrv cef-shim-cpp web notices], [rust-workspace swift-portable] and one path, or [clippy-changed react-doctor] and one commit
Repair: https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md#builds-from-a-host-outside-the-company-tailnet
"""
# A step that ran and found a compile error. The step's own output may quote a refusal (a nested client); the
# client's own last word is that the job failed.
RAN_RED = """cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)
   Compiling cmux-cloud-api v0.1.0
cmux-ci: controller HTTP 404: no such job (a nested client in the step's own output)
error[E0308]: mismatched types
  --> crates/cmux-cloud-api/src/lib.rs:240:31
cmux-ci: step 9f2c41 failed on worker-1
"""
# A fake cmux-ci: `run` (the linux leg) and `compile-check` (the app leg) each print their FAKE_* file and exit with
# its FAKE_*_CODE.
FAKE_CLIENT = """#!/bin/bash
case "$1" in
  run) cat "$FAKE_RUN"; exit "$FAKE_RUN_CODE" ;;
  compile-check) cat "$FAKE_APP"; exit "$FAKE_APP_CODE" ;;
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

    def env(self, run: tuple[int, str], app: tuple[int, str] = (0, "app compiles\n")) -> dict[str, str]:
        (self.dir / "run.txt").write_text(run[1])
        (self.dir / "app.txt").write_text(app[1])
        env = {**os.environ, "CMUX_CI_CLIENT": str(self.client), "FAKE_RUN": str(self.dir / "run.txt"),
               "FAKE_RUN_CODE": str(run[0]), "FAKE_APP": str(self.dir / "app.txt"), "FAKE_APP_CODE": str(app[0]),
               "RUNNER_TEMP": str(self.dir), "GITHUB_OUTPUT": str(self.dir / "github-output")}
        env.pop("HEAD_COMPILE", None)
        return env

    def head_compile(self, checks: str, env: dict[str, str]) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(ROOT / "scripts/ci/head-compile.sh"), "f" * 40, "a" * 40, checks],
                              capture_output=True, text=True, env=env, timeout=60)

    def compile_beside(self, env: dict[str, str]) -> tuple[subprocess.CompletedProcess, str]:
        """cmux-tui-compile-beside.sh with the real head-compile.sh beside it: red=true is what cancels the tree run's
        Linux build legs (stop-linux-legs-on-compile-red in cmux-tui-artifacts.yml)."""
        done = subprocess.run(["bash", str(ROOT / "scripts/ci/cmux-tui-compile-beside.sh"), "f" * 40, "a" * 40],
                              capture_output=True, text=True, env=env, timeout=60)
        return done, (self.dir / "github-output").read_text().strip()

    def test_a_refused_step_is_no_verdict_never_red(self):
        done = self.head_compile("linux", self.env((1, REFUSED)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertIn("refused", done.stdout)

    def test_a_refused_app_compile_is_no_verdict_never_red(self):
        # Today's `cmux-ci compile-check` turns a refused submit into 69 itself; this holds the script to the same
        # reading if a client ever exits 1 on one.
        refused = REFUSED.replace("script scripts/ci/feat-parity-check.sh takes", "compile-check takes")
        done = self.head_compile("app", self.env((0, ""), (1, refused)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("app red", done.stdout)

    def test_a_step_that_ran_red_is_red(self):
        # The control: a compile error is still red, though the step's own output quotes a refusal.
        done = self.head_compile("linux", self.env((1, RAN_RED)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_refusal_while_following_a_step_is_no_verdict(self):
        # Submitted, then a 4xx before cmux-ci read the step's end: the step's result is unknown, not red.
        lost = ("cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)\n   Compiling cmux-cloud-api v0.1.0\n"
                "cmux-ci: controller HTTP 404: no such job\nRepair: https://example.invalid/repair\n")
        done = self.head_compile("linux", self.env((1, lost)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)

    def test_a_read_step_end_is_the_verdict_even_glued_to_a_quoted_refusal(self):
        # The step's own output ends on a quoted refusal with no final newline, so cmux-ci's "step ID failed on W"
        # lands on the same line: the step's end was read, and its exit 1 is red.
        glued = ("cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)\nerror[E0308]: mismatched types\n"
                 "cmux-ci: controller HTTP 400: quoted by the step cmux-ci: step 9f2c41 failed on worker-1\n")
        done = self.head_compile("linux", self.env((1, glued)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_red_leg_beside_a_refused_one_is_red(self):
        done = self.head_compile("app,linux", self.env((1, REFUSED), (1, RAN_RED)))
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

    def test_a_client_that_gave_up_before_the_step_ended_is_no_verdict(self):
        # cmux-ci's own error (a ValueError, an unreadable answer) exits 1 too; its words start "cmux-ci: ", so an
        # "error: " inside them is never read as rustc's.
        gave_up = ("cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)\n   Compiling cmux-cloud-api v0.1.0\n"
                   "cmux-ci: git error: unreadable answer from the controller\n"
                   "Repair: https://github.com/manaflow-ai/cmuxterm-hq/blob/main/REPAIR.md\n")
        done = self.head_compile("linux", self.env((1, gave_up)))
        self.assertEqual(done.returncode, 75, done.stdout)
        self.assertNotIn("linux red", done.stdout)
        self.assertIn("never read the step's end", done.stdout)

    def test_a_compile_error_is_red_though_the_step_end_was_lost(self):
        # rustc named the error before cmux-ci lost the step: the head is red whatever the client said after.
        lost = ("cmux-ci: step 9f2c41 (light, key head-compile-ffffffffffff)\nerror[E0308]: mismatched types\n"
                "cmux-ci: controller HTTP 404: no such job\n")
        done = self.head_compile("linux", self.env((1, lost)))
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertIn("linux red", done.stdout)

    def test_a_refused_warm_check_cancels_no_build_leg(self):
        done, output = self.compile_beside(self.env((1, REFUSED)))
        self.assertEqual((done.returncode, output), (0, "red=false"), done.stdout)
        self.assertNotIn("::error", done.stdout)
        self.assertIn("no fast compile verdict", done.stdout)

    def test_a_compile_error_still_cancels_the_build_legs(self):
        done, output = self.compile_beside(self.env((1, RAN_RED)))
        self.assertEqual((done.returncode, output), (0, "red=true"), done.stdout)
        self.assertIn("error[E0308]: mismatched types", done.stdout)


if __name__ == "__main__":
    unittest.main()
