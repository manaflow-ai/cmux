#!/usr/bin/env python3
"""scripts/ci/tip_compile_watch.py: what counts as a red compile, which merge a bisect names, and what the
culprit's pull request is told (cmux-next-tip-compile.yml)."""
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
SCRIPT = ROOT / "scripts/ci/tip_compile_watch.py"
spec = importlib.util.spec_from_file_location("tip_compile_watch", SCRIPT)
watch = importlib.util.module_from_spec(spec)
sys.modules["tip_compile_watch"] = watch
spec.loader.exec_module(watch)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests" / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

E0433 = """    Checking cmux-redact v0.1.0
error[E0433]: cannot find module or crate `contract` in this scope
   --> crates/cmux-tui-lib/../cmux-tui/src/carrier/client.rs:758:28
    |
758 |                 return Err(contract::mux_open_failure(&error, gone));
error: could not compile `cmux-tui-lib` (lib) due to 1 previous error; 2 warnings emitted
"""
KILLED = """error: could not compile `acpmux` (lib test)
Caused by:
  process didn't exit successfully: `rustc` (signal: 9, SIGKILL: kill)
"""

class Classify(unittest.TestCase):
    def test_exit_zero_is_green_whatever_it_printed(self):
        self.assertEqual(watch.classify(0, E0433), watch.GREEN)

    def test_a_rustc_error_is_red(self):
        self.assertEqual(watch.classify(101, E0433), watch.RED)

    def test_a_killed_compiler_is_no_verdict(self):
        self.assertEqual(watch.classify(101, KILLED), watch.NO_VERDICT)

    def test_the_workflow_drops_a_target_the_seed_did_not_finish(self):
        text = (ROOT / ".github/workflows/cmux-next-tip-compile.yml").read_text()
        seed = text.index("- name: Seed the target from the base's clippy build")
        drop = text.index("- name: Drop a target the seed restore did not finish")
        compile_step = text.index("- name: Compile the tip, and on a red find the first red merge")
        self.assertLess(seed, drop)
        self.assertLess(drop, compile_step)
        self.assertIn("id: seed", text[seed:drop])
        block = text[drop:compile_step]
        self.assertIn("steps.seed.outcome != 'success'", block)
        self.assertIn("uses: ./.github/actions/drop-partial-dir", block)
        self.assertIn("path: ${{ env.CARGO_TARGET_DIR }}", block)
        self.assertIn("continue-on-error: true", block)

    def test_the_copy_kept_outside_the_tree_runs_with_its_siblings(self):
        # The compile step copies the watch script to $RUNNER_TEMP and runs it there with `python3 -I`, so a
        # sibling it imports (ci_process_tree, gh_pages) must be copied too. On 2026-12-12 the ci-infra overlay's
        # copy began importing ci_process_tree, only the script was copied, and every tip compile died with
        # ModuleNotFoundError before it compiled anything (run 48972147704).
        text = (ROOT / ".github/workflows/cmux-next-tip-compile.yml").read_text()
        start = text.index("- name: Compile the tip, and on a red find the first red merge")
        end = text.index("- name:", start + 1)
        block = text[start:end]
        run = block[block.index("run: |"):]
        copies = [line.strip() for line in run.splitlines() if line.strip().startswith(("cp ", "mkdir "))]
        launch = [line.strip() for line in run.splitlines() if line.strip().startswith("python3 -I ")]
        self.assertTrue(copies, run)
        self.assertEqual(len(launch), 1, run)
        script = launch[0].split()[2]
        with tempfile.TemporaryDirectory() as temp:
            env = {**os.environ, "RUNNER_TEMP": temp}
            subprocess.run(["bash", "-ec", "\n".join(copies)], cwd=ROOT, env=env, check=True)
            path = subprocess.run(["bash", "-ec", f"printf %s {script}"], env=env, check=True,
                                  capture_output=True, text=True).stdout
            self.assertTrue(path.startswith(temp), path)
            proc = subprocess.run([sys.executable, "-I", path, "--help"], cwd=temp, env=env,
                                  capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            source = Path(path).read_text()
            for module in ("ci_process_tree", "gh_pages"):
                if f"import {module}" in source or f"from {module} import" in source:
                    self.assertTrue((Path(path).parent / f"{module}.py").is_file(), module)

    def test_first_errors_keep_the_message_and_its_place_once(self):
        self.assertEqual(watch.first_errors(E0433 + E0433), [
            "error[E0433]: cannot find module or crate `contract` in this scope\n"
            "  --> crates/cmux-tui-lib/../cmux-tui/src/carrier/client.rs:758:28"])


class Bisect(unittest.TestCase):
    def test_names_the_first_red_of_every_position_in_log2_probes(self):
        for count in (1, 2, 3, 7, 64):
            suspects = [f"c{i}" for i in range(count)]
            for first_red in range(count):
                probes: list[str] = []

                def probe(sha, first_red=first_red, probes=probes):
                    probes.append(sha)
                    return watch.RED if int(sha[1:]) >= first_red else watch.GREEN

                self.assertEqual(watch.bisect(suspects, probe), (f"c{first_red}", ""))
                self.assertLessEqual(len(probes), count.bit_length())

    def test_a_probe_with_no_verdict_names_nobody(self):
        culprit, why = watch.bisect(["a" * 40, "b" * 40, "c" * 40], lambda sha: watch.NO_VERDICT)
        self.assertIsNone(culprit)
        self.assertIn("no verdict", why)


class Subjects(unittest.TestCase):
    def test_the_pull_request_is_the_last_number_in_the_subject(self):
        self.assertEqual(watch.pr_of("fix(x): preserve columns (#72029)"), 72029)
        self.assertEqual(watch.pr_of("Fix reds (carry of #65336) (#72094)"), 72094)
        self.assertIsNone(watch.pr_of("WIP: automatic checkpoint"))


class Comment(unittest.TestCase):
    def test_the_comment_carries_its_marker_the_errors_and_the_revert(self):
        result = {"culprit": "d" * 40, "good": "a" * 40, "tip": "f" * 40, "pr": 72029,
                  "errors": watch.first_errors(E0433)}
        body = watch.comment_body(result, "https://example.invalid/run/1")
        self.assertTrue(body.startswith(watch.MARKER.format(sha="d" * 40)))
        self.assertIn("client.rs:758:28", body)
        self.assertIn("gh pr revert 72029", body)


class WatchInARepository(unittest.TestCase):
    """The real command line over a throwaway repository whose `compile` is a grep."""

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.repo = Path(self.dir.name) / "repo"
        self.repo.mkdir()
        self.git("init", "--quiet", "-b", "main")
        self.shas = []
        changes = [("cmux-tui/a.rs", "ok"), ("docs/x.md", "words"), ("cmux-tui/a.rs", "ok 2"),
                   ("cmux-tui/b.rs", "BROKEN"), ("docs/y.md", "words"), ("cmux-tui/c.rs", "ok")]
        for index, (path, text) in enumerate(changes):
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text + "\n")
            self.git("add", "-A")
            self.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false",
                     "commit", "--quiet", "--no-verify", "-m", f"change {index} (#{100 + index})")
            self.shas.append(self.git("rev-parse", "HEAD"))
        self.command = ("if grep -rq BROKEN cmux-tui; then printf 'error[E0001]: broken\\n  --> cmux-tui/b.rs:1:1\\n'; "
                        "exit 101; fi")

    def tearDown(self):
        self.dir.cleanup()

    def git(self, *args):
        return subprocess.run(["git", "-C", str(self.repo), *args], check=True, capture_output=True, text=True).stdout.strip()

    def run_watch(self, *extra, command=None):
        out = Path(self.dir.name) / "result.json"
        done = subprocess.run([sys.executable, str(SCRIPT), "watch", "--repo", str(self.repo), "--out", str(out),
                               "--logs", str(Path(self.dir.name) / "logs"), *extra], capture_output=True, text=True,
                              env=git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": self.dir.name,
                                                               "TIP_COMPILE_COMMAND": command or self.command}))
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return json.loads(out.read_text())

    def test_a_red_tip_names_the_first_red_merge_and_ends_back_on_the_tip(self):
        result = self.run_watch("--good", self.shas[0])
        self.assertEqual((result["verdict"], result["culprit"], result["pr"]), ("red", self.shas[3], 103))
        self.assertEqual(result["suspects"], 3)  # only the merges that touch a Rust input
        self.assertEqual(self.git("rev-parse", "HEAD"), self.shas[-1])

    def test_a_known_culprit_is_not_bisected_again(self):
        result = self.run_watch("--good", self.shas[0], "--known-culprit", self.shas[3])
        self.assertEqual((result["culprit"], result["probes"]), (self.shas[3], 0))

    def test_a_culprit_from_before_the_green_tip_is_bisected_again(self):
        result = self.run_watch("--good", self.shas[2], "--known-culprit", self.shas[1])
        self.assertEqual(result["culprit"], self.shas[3])

    def test_a_red_tip_with_no_green_tip_names_nobody(self):
        result = self.run_watch()
        self.assertEqual((result["verdict"], result["culprit"]), ("red", ""))
        self.assertIn("no green tip", result["reason"])

    def test_a_green_tip_is_green(self):
        self.git("checkout", "--quiet", "--detach", self.shas[2])
        self.assertEqual(self.run_watch("--good", self.shas[0])["verdict"], "green")

    def test_a_failed_setup_is_no_verdict(self):
        result = self.run_watch("--good", self.shas[0], command="echo 'error: no network'; exit 1")
        self.assertEqual(result["verdict"], "no-verdict")


if __name__ == "__main__":
    unittest.main()
