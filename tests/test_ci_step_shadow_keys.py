#!/usr/bin/env python3
"""Shadow step keys (scripts/ci/ci_steps.py, the module's "Shadow keys"): measured beside the real key, never a skip.

Leo, 2026-12-05: "Explicitly test cases where a small input change must invalidate downstream results", and
"Implement improvements through PRs, using conservative validation and shadow comparisons before enabling new skip
decisions."

Each must-invalidate case is a one-file edit that has to move a shadow key; each must-hold case is an edit that has to
leave it, or the shadow would report hits that are not real (or miss ones that are).
"""

from __future__ import annotations

import io
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402


def table(text: str, jobs: str = 'linux = "l"') -> ci_steps.Table:
    return ci_steps.parse(tomllib.loads(f"[jobs]\n{jobs}\n" + textwrap.dedent(text)))


class Repo:
    def __init__(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)

    def write(self, path: str, text: str) -> None:
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def commit(self) -> None:
        git = ["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "c"], check=True)

    def files(self):
        return ci_steps.tracked_files(self.root)

    def tree(self) -> str:
        return ci_steps.head_tree(self.root)

    def base(self, paths: list[str]):
        return ci_steps.diff_base_states(self.root, "HEAD^1", paths)


STEPS = '''
    [step.guard]
    job = "linux"
    inputs = ["**", "tools/guard.py"]
    key = "diff"
    run = "python3 tools/guard.py --base HEAD^1 --head HEAD"
    [step.lint]
    job = "linux"
    inputs = ["src/**"]
    reads_diff = false
    run = "python3 tools/lint.py"
    [step.picky]
    job = "linux"
    inputs = ["src/**"]
    run = "python3 tools/pick.py \\"$CI_PATHS_FILE\\""
    [step.declared]
    job = "linux"
    inputs = ["src/**"]
    reads_diff = false
    run = "python3 tools/pick.py \\"$CI_PATHS_FILE\\""
'''


class ShadowKeyTest(unittest.TestCase):
    def setUp(self) -> None:
        self.repo = Repo()
        self.repo.write("src/a.py", "a = 1\n")
        self.repo.write("src/b.py", "b = 1\n")
        self.repo.write("docs/x.md", "x\n")
        self.repo.write("tools/guard.py", "print('guard')\n")
        self.repo.commit()
        self.repo.write("src/a.py", "a = 2\n")
        self.repo.commit()
        self.t = table(STEPS)

    def tearDown(self) -> None:
        self.repo.tmp.cleanup()

    def keys(self, name: str, paths: list[str] | None = None) -> dict[str, str]:
        paths = ["src/a.py"] if paths is None else paths
        return ci_steps.shadow_keys(self.t.steps[name], self.t, self.repo.files(), self.repo.tree(), paths, {}, {},
                                    self.repo.base(paths))

    def edit_and_commit(self, path: str, text: str) -> None:
        self.repo.write(path, text)
        self.repo.commit()

    # --- the real key ---

    def test_the_shadow_fields_move_no_real_key(self) -> None:
        plain = table('''
            [step.s]
            job = "linux"
            inputs = ["src/**"]
            run = "true"
        ''').steps["s"]
        marked = ci_steps.Step(**{**plain.__dict__, "reads_diff": False, "key": "diff", "key_inputs": ("x",)})
        files, tree = self.repo.files(), self.repo.tree()
        self.assertEqual(ci_steps.step_key(plain, self.t, files, tree, ["src/a.py"], {}),
                         ci_steps.step_key(marked, self.t, files, tree, ["src/a.py"], {}))

    # --- nodiff ---

    def test_nodiff_is_for_a_step_that_reads_no_diff(self) -> None:
        self.assertIn("nodiff", self.keys("lint"))
        self.assertIn("nodiff", self.keys("declared"), "reads_diff = false keeps it whatever the run names")
        self.assertNotIn("nodiff", self.keys("picky"), "reads_diff defaults to true: today's key only")
        self.assertNotIn("nodiff", self.keys("guard"), "a key = diff step reads the diff")

    def test_nodiff_holds_across_another_parent_of_the_same_tree(self) -> None:
        # The case it is for: the same tree reached by another change list (a pull request's merge commit, then the
        # batch at the tip). The real key moves; the nodiff key must not.
        files, tree, step = self.repo.files(), self.repo.tree(), self.t.steps["lint"]
        self.assertNotEqual(ci_steps.step_key(step, self.t, files, tree, ["src/a.py"], {}),
                            ci_steps.step_key(step, self.t, files, tree, ["src/a.py", "src/b.py"], {}))
        self.assertEqual(self.keys("lint", ["src/a.py"])["nodiff"], self.keys("lint", ["src/a.py", "src/b.py"])["nodiff"])

    def test_nodiff_must_move_on_a_one_file_edit_of_an_input(self) -> None:
        before = self.keys("lint")["nodiff"]
        self.edit_and_commit("src/b.py", "b = 2\n")
        self.assertNotEqual(self.keys("lint")["nodiff"], before)

    def test_nodiff_must_move_on_an_added_or_deleted_input(self) -> None:
        before = self.keys("lint")["nodiff"]
        self.edit_and_commit("src/new.py", "")
        added = self.keys("lint")["nodiff"]
        self.assertNotEqual(added, before)
        (self.repo.root / "src" / "new.py").unlink()
        self.repo.commit()
        self.assertEqual(self.keys("lint")["nodiff"], before, "the same tree again")

    def test_nodiff_must_move_on_a_run_or_setup_edit(self) -> None:
        before = self.keys("lint")["nodiff"]
        self.t.steps["lint"] = ci_steps.Step(**{**self.t.steps["lint"].__dict__, "run": "python3 tools/lint.py -v"})
        self.assertNotEqual(self.keys("lint")["nodiff"], before)
        after_run = self.keys("lint")["nodiff"]
        self.t.setup["linux"] = "pip install x"
        self.assertNotEqual(self.keys("lint")["nodiff"], after_run)

    def test_nodiff_holds_on_an_edit_outside_its_inputs(self) -> None:
        before = self.keys("lint")["nodiff"]
        self.edit_and_commit("docs/x.md", "y\n")
        self.assertEqual(self.keys("lint")["nodiff"], before)

    # --- diff ---

    def test_diff_must_move_when_the_changed_file_changes(self) -> None:
        before = self.keys("guard")["diff"]
        # Same changed path, other content at the head.
        self.repo.write("src/a.py", "a = 3\n")
        subprocess.run(["git", "-C", str(self.repo.root), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "commit", "-q", "--amend", "-am", "c"], check=True)
        self.assertNotEqual(self.keys("guard")["diff"], before)

    def test_diff_must_move_when_the_base_of_the_changed_file_differs(self) -> None:
        before = self.keys("guard")["diff"]
        r = Repo()
        try:
            r.write("src/a.py", "a = 0\n")
            r.write("src/b.py", "b = 1\n")
            r.write("docs/x.md", "x\n")
            r.write("tools/guard.py", "print('guard')\n")
            r.commit()
            r.write("src/a.py", "a = 2\n")
            r.commit()
            other = ci_steps.shadow_keys(self.t.steps["guard"], self.t, r.files(), r.tree(), ["src/a.py"], {}, {},
                                         r.base(["src/a.py"]))["diff"]
        finally:
            r.tmp.cleanup()
        self.assertNotEqual(other, before, "the same head blob from another base is another change")

    def test_diff_must_move_when_the_checker_changes(self) -> None:
        before = self.keys("guard")["diff"]
        self.repo.write("tools/guard.py", "print('guard v2')\n")
        subprocess.run(["git", "-C", str(self.repo.root), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "commit", "-q", "--amend", "-am", "c"], check=True)
        # tools/guard.py now differs from the base too, but keyed with the same change list it is the checker's
        # own blob (key_inputs: its inputs with no **) that must move the key.
        self.assertNotEqual(self.keys("guard")["diff"], before)

    def test_diff_must_move_on_an_added_or_deleted_changed_path(self) -> None:
        before = self.keys("guard")["diff"]
        self.repo.write("src/c.py", "c\n")
        subprocess.run(["git", "-C", str(self.repo.root), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "add", "-A"], check=True)
        subprocess.run(["git", "-C", str(self.repo.root), "-c", "user.name=t", "-c", "user.email=t@t",
                        "-c", "commit.gpgsign=false", "commit", "-q", "--amend", "-m", "c"], check=True)
        self.assertNotEqual(self.keys("guard", ["src/a.py", "src/c.py"])["diff"], before)

    def test_diff_holds_when_an_unchanged_file_elsewhere_changes(self) -> None:
        # The whole point: a file the change did not touch, and the checker does not read, leaves the key.
        before = self.keys("guard")["diff"]
        r = Repo()
        try:
            r.write("src/a.py", "a = 1\n")
            r.write("src/b.py", "b = 99\n")
            r.write("docs/x.md", "elsewhere\n")
            r.write("tools/guard.py", "print('guard')\n")
            r.commit()
            r.write("src/a.py", "a = 2\n")
            r.commit()
            other = ci_steps.shadow_keys(self.t.steps["guard"], self.t, r.files(), r.tree(), ["src/a.py"], {}, {},
                                         r.base(["src/a.py"]))["diff"]
        finally:
            r.tmp.cleanup()
        self.assertEqual(other, before)

    def test_diff_has_no_key_when_the_base_is_not_the_diffs(self) -> None:
        # A path the list names whose blob is the same at the base and the head: the list came from another base.
        self.assertNotIn("diff", self.keys("guard", ["src/a.py", "src/b.py"]))
        self.assertNotIn("diff", ci_steps.shadow_keys(self.t.steps["guard"], self.t, self.repo.files(),
                                                      self.repo.tree(), None, {}, {}, None))

    def test_the_table_refuses_a_bad_shadow_field(self) -> None:
        for bad in ('key = "files"', 'key_inputs = ["x"]', 'key = "diff"\nreads_diff = false', 'reads_diff = "no"'):
            with self.subTest(bad=bad), self.assertRaises(ci_steps.TableError):
                table(f'[step.s]\njob = "linux"\ninputs = ["a"]\nrun = "true"\n{bad}\n')


class ShadowStore:
    """The controller's store in memory, with shadow keys on."""

    shadow = True

    def __init__(self) -> None:
        self.passes: dict[str, dict] = {}
        self.posts: list[tuple[str, str, str, bool]] = []
        self.write = True
        self.error = ""
        self.stored = 0

    def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
        return self.passes.get(key)

    def post(self, key: str, step: str, outcome: str, seconds: float, audit: bool = False) -> None:
        self.posts.append((key, step, outcome, audit))
        if outcome == "pass":
            self.passes[key] = {"key": key, "step": step, "run_url": "u"}
        else:
            self.passes.pop(key, None)


class ShadowRunJobTest(unittest.TestCase):
    """Through run_job: the shadow is reported and stored, and no step is skipped by it."""

    def setUp(self) -> None:
        self.repo = Repo()
        self.repo.write("src/a.py", "a\n")
        self.repo.commit()
        self.marker = self.repo.root.parent / f"{self.repo.root.name}-ran"
        self.verdict = self.repo.root.parent / f"{self.repo.root.name}-exit"
        self.verdict.write_text("0")
        self.t = table(f'''
            [step.lint]
            job = "linux"
            inputs = ["src/**"]
            reads_diff = false
            run = "echo lint >> {self.marker}; exit $(cat {self.verdict})"
        ''')

    def tearDown(self) -> None:
        self.marker.unlink(missing_ok=True)
        self.verdict.unlink(missing_ok=True)
        self.repo.tmp.cleanup()

    def run_job(self, store, paths) -> tuple[int, str, list[str]]:
        self.marker.unlink(missing_ok=True)
        out = io.StringIO()
        old = os.environ
        os.environ = {k: v for k, v in old.items()
                      if k not in ("GITHUB_STEP_SUMMARY", "CI_STEP_SHADOW_OUT", "CI_DIFF_BASE")}
        try:
            code = ci_steps.run_job(self.t, "linux", paths, None, out, store=store, root=self.repo.root)
        finally:
            os.environ = old
        ran = self.marker.read_text().split() if self.marker.exists() else []
        return code, out.getvalue(), ran

    @staticmethod
    def records(out: str) -> list[dict]:
        return [json.loads(line.split("=", 1)[1]) for line in out.splitlines() if line.startswith("step-key-shadow=")]

    def test_a_shadow_hit_runs_the_step_anyway_and_a_red_one_is_a_wrong_pass(self) -> None:
        store = ShadowStore()
        code, out, ran = self.run_job(store, ["src/a.py"])
        self.assertEqual((code, ran), (0, ["lint"]), out)
        first = self.records(out)
        self.assertEqual(len(first), 1, out)
        self.assertFalse(first[0]["would_reuse_nodiff"])
        self.assertIn(("lint@shadow-nodiff"), [p[1] for p in store.posts])

        # The same tree under another change list: the real key misses, the nodiff key would reuse, the step runs.
        code, out, ran = self.run_job(store, ["src/a.py", "src/b.py"])
        self.assertEqual((code, ran), (0, ["lint"]), out)
        rec = self.records(out)[0]
        self.assertEqual((rec["full_hit"], rec["would_reuse_nodiff"], rec["wrong_pass_nodiff"]), (False, True, False))
        self.assertIn("Shadow key nodiff: 1 of 1 step(s) would have reused", out)

        # The run goes red on the same tree under a third list: a shadow reuse would have hidden it.
        self.verdict.write_text("1")
        code, out, ran = self.run_job(store, ["src/a.py", "src/c.py"])
        self.assertEqual((code, ran), (1, ["lint"]), out)
        rec = self.records(out)[0]
        self.assertEqual((rec["actual"], rec["would_reuse_nodiff"], rec["wrong_pass_nodiff"]), ("fail", True, True))
        self.assertIn("wrong_pass 1", out)
        self.assertNotIn(rec["nodiff_key"], store.passes, "the wrong pass is evicted")

    def test_no_shadow_without_the_stores_switch(self) -> None:
        store = ShadowStore()
        store.shadow = False
        code, out, _ran = self.run_job(store, ["src/a.py"])
        self.assertEqual(code, 0, out)
        self.assertEqual(self.records(out), [])
        self.assertNotIn("@shadow", " ".join(p[1] for p in store.posts))

    def test_the_real_table_parses_and_its_real_keys_ignore_the_shadow_fields(self) -> None:
        real = ci_steps.load()
        self.assertTrue(real.steps)
        for name, step in real.steps.items():
            self.assertIn(step.key, ci_steps.KEY_KINDS, name)


if __name__ == "__main__":
    unittest.main()
