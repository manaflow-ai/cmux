#!/usr/bin/env python3
"""scripts/ci/fast_gate_static_checks.py: routing by changed inputs, and only a red or a finding the base lacks fails."""
from __future__ import annotations

import sys
import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(str(ROOT / "scripts/ci/fast_gate_static_checks.py")))
import fast_gate_static_checks as mod  # by name: one module object per file (tests/test_script_module_loads.py)


class BaseBesideMerge(unittest.TestCase):
    """The base pass runs beside the merge pass, not after it, and the verdict is the same as running them in turn."""

    def _repo(self, root):
        def git(*args):
            subprocess.run(["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@invalid", *args],
                           check=True, capture_output=True, text=True)
        git("init", "-q")
        for n, rows in enumerate(("a\n", "a\nb\n")):  # the base has finding a; the merge adds finding b
            Path(root, "f.txt").write_text(rows)
            git("add", "f.txt")
            git("commit", "-q", "-m", f"c{n}")

    def test_slow_guards_overlap_and_the_verdict_holds(self):
        sleep = "import sys, time; time.sleep(1.5); "
        guards = [
            ("slow red, a finding added", ["python3", "-c", sleep + "rows = open('{root}/f.txt').read(); print(rows); sys.exit(1)"], ("x/",)),
            ("slow red, base debt only", ["python3", "-c", sleep + "print('a'); sys.exit(1)"], ("x/",)),
            ("slow green", ["python3", "-c", sleep], ("x/",)),
        ]
        with tempfile.TemporaryDirectory() as root, tempfile.TemporaryDirectory() as tmp:
            self._repo(root)
            changed = Path(tmp, "changed.txt")
            changed.write_text("x/y\n")
            saved = mod.GUARDS
            mod.GUARDS = guards
            try:
                import contextlib, io, time
                out = io.StringIO()
                start = time.monotonic()
                with contextlib.redirect_stdout(out):
                    rc = mod.main(["--repo", root, "--base", "HEAD^1", "--head", "HEAD", "--changed", str(changed)])
                took = time.monotonic() - start
            finally:
                mod.GUARDS = saved
        text = out.getvalue()
        self.assertEqual(rc, 1, text)
        self.assertIn("slow red, a finding added: this pull request adds 1 finding(s)", text)
        self.assertIn("slow red, base debt only: the base is red too", text)
        self.assertIn("| slow green | pass |  |", text)  # no base column for a guard green on the merge
        # merge and base in turn take two sleeps (3 s and more); beside each other, one and the export
        self.assertLess(took, 2.9, text)


class ConcurrencyReuse(unittest.TestCase):
    def test_actions_bootstrap_is_reusable_only_with_tracked_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp, "repo")
            source = repo / "scripts/ci/api_call_log"
            source.mkdir(parents=True)
            for name in ("env.sh", "sitecustomize.py", "isolated.py"):
                (source / name).write_text(name)

            for slot in ("first-runner", "second-runner"):
                runner_temp = Path(tmp, slot)
                bootstrap = runner_temp / "api-call-log"
                (bootstrap / "py").mkdir(parents=True)
                for name in ("env.sh", "py/sitecustomize.py", "py/isolated.py"):
                    (bootstrap / name).write_text(Path(name).name)
                with patch.dict(os.environ, {
                    "RUNNER_TEMP": str(runner_temp),
                    "BASH_ENV": str(bootstrap / "env.sh"),
                    "PYTHONPATH": str(bootstrap / "py"),
                    "API_CALL_LOG_DIR": str(bootstrap),
                }):
                    self.assertEqual(mod.concurrency_bootstrap(repo), "api-call-log")
                    (bootstrap / "py/sitecustomize.py").write_text("other startup code")
                    self.assertIsNone(mod.concurrency_bootstrap(repo))

    def test_key_binds_both_trees_and_runner_image(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)

            def git(*args):
                return mod.git(repo, "-c", "user.name=Fixture", "-c", "user.email=fixture@invalid", *args).strip()

            git("init", "-q")
            git("config", "core.attributesfile", str(repo / "absent-attributes"))
            swift = repo / mod.PKG / "Test.swift"
            swift.parent.mkdir(parents=True)

            def commit(path, contents):
                path.write_text(contents)
                git("add", str(path))
                git("commit", "-qm", "fixture")
                return git("rev-parse", "HEAD")

            base_a = commit(swift, "// first base\n")
            base_b = commit(swift, "// second base\n")
            commit(swift, "// proposal\n")
            guards = mod.selected([mod.PKG + "Test.swift"])

            def key(base=base_a):
                return mod.concurrency_key(repo, base, "HEAD", guards)

            with patch.dict(os.environ, {
                "ImageOS": "fixture", "ImageVersion": "one", "BASH_ENV": "", "PYTHONPATH": "",
            }):
                initial = key()
                self.assertRegex(initial, re.compile(r"^[0-9a-f]{64}$"))
                commit(repo / "unrelated.txt", "same comparison")
                self.assertEqual(key(), initial)
                self.assertNotEqual(key(base_b), initial)
                with patch.dict(os.environ, {"ImageVersion": "two"}):
                    self.assertNotEqual(key(), initial)
                with patch.dict(os.environ, {"ImageVersion": ""}):
                    self.assertEqual(key(), "")
                with patch.dict(os.environ, {"CHECK_CONCURRENCY_ONLY": "synchronization"}):
                    self.assertEqual(key(), "")
                commit(swift, "// different proposal\n")
                self.assertNotEqual(key(), initial)
                swift.write_text("// uncommitted input\n")
                self.assertEqual(key(), "")
                git("restore", str(swift))
                commit(repo / ".gitattributes", "*.swift export-subst\n")
                self.assertEqual(key(), "")

    def test_hit_leaves_other_selected_guards_running(self):
        with tempfile.TemporaryDirectory() as tmp:
            changed = Path(tmp, "changed.txt")
            changed.write_text(mod.PKG + "Test.swift\n")
            reusable = [g for g in mod.GUARDS if g[0] in mod.CONCURRENCY_GUARDS]
            other = ("other guard", ["other"], (mod.PKG,))
            with patch.object(mod, "GUARDS", reusable + [other]), patch.object(mod, "export"), \
                    patch.object(mod, "run", return_value=(0, "", 0)) as run:
                self.assertEqual(mod.main(["--changed", str(changed), "--concurrency-hit"]), 0)
            self.assertTrue(run.call_args_list)
            self.assertTrue(all(call.args[0] == other[1] for call in run.call_args_list))

    def test_only_completed_green_comparison_earns_a_receipt(self):
        with tempfile.TemporaryDirectory() as tmp:
            changed = Path(tmp, "changed.txt")
            changed.write_text(mod.PKG + "Test.swift\n")
            receipt = Path(tmp, "receipt")
            guard = next(g for g in mod.GUARDS if g[0] == "Main-thread concurrency")
            args = ["--changed", str(changed), "--concurrency-receipt", str(receipt)]
            with patch.object(mod, "GUARDS", [guard]), patch.object(mod, "export"), \
                    patch.object(mod, "run", return_value=(1, "Traceback: unexpected", 0)):
                self.assertEqual(mod.main(args), 0)  # the existing comparison treats identical findings as inherited
                self.assertFalse(receipt.exists())
            with patch.object(mod, "GUARDS", [guard]), patch.object(mod, "export"), \
                    patch.object(mod, "run", return_value=(0, "check-concurrency: ok\n", 0)):
                self.assertEqual(mod.main(args), 0)
                self.assertEqual(receipt.read_text(), "concurrency_pass=true\n")


class ControllerBeforeCheckout(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Exercise the actual workflow step, including its shell and step conditions.
        import yaml
        path = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
        cls.steps = yaml.safe_load(path.read_text())["jobs"]["static-checks"]["steps"]
        cls.probe = cls.steps[0]

    def test_only_same_repo_controller_verdict_skips_checkout_and_guards(self):
        self.assertEqual(self.probe["id"], "controller-precheckout")
        self.assertIn("github.repository == 'manaflow-ai/cmux'", self.probe["if"])
        self.assertIn("github.event_name == 'pull_request'", self.probe["if"])
        self.assertIn("github.event.pull_request.base.ref == 'feat-cmux-next'", self.probe["if"])
        self.assertIn("github.event.pull_request.head.repo.full_name == github.repository", self.probe["if"])
        self.assertIn("format('{0}', vars.CI_FAST_STATIC_CHECKS_CONTROLLER) != '0'", self.probe["if"])
        self.assertEqual(self.probe["env"]["BASH_ENV"], "")
        self.assertEqual(self.probe["timeout-minutes"], 8)
        for step in self.steps[1:]:
            self.assertIn("steps.controller-precheckout.outputs.verdict != 'pass'", step["if"], step["name"])
        late = next(step for step in self.steps if step.get("id") == "controller")
        self.assertIn("steps.controller-precheckout.outputs.checked != 'true'", late["if"])
        self.assertIn("--wait 360 --no-record 0 --queued-max 30", late["run"])
        self.assertEqual({k: self.probe["env"][k] for k in late["env"]}, late["env"])

    def run_probe(self, word, reader_rc=0, curl_rc=0, timed_out=False):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "bin"
            bin_dir.mkdir()
            reader = root / "reader.py"
            reader.write_text(
                "import os, sys\n"
                "assert sys.argv[1:] == ['--sha', 'a'*40, '--base', 'b'*40, "
                "'--repo', 'manaflow-ai/cmux', '--pr', '42', '--phase', 'fast-static-checks', "
                "'--wait', '360', '--no-record', '0', '--queued-max', '30', '--down-after', '30'], sys.argv\n"
                "print(os.environ['VERDICT'])\n"
                "sys.exit(int(os.environ['READER_RC']))\n"
            )
            curl = bin_dir / "curl"
            curl.write_text(
                "#!/bin/bash\n"
                "test \"$*\" = \"-fsSL --proto =https --proto-redir =https --connect-timeout 3 --max-time 8 "
                "-o ${11} https://raw.githubusercontent.com/manaflow-ai/cmux/refs/heads/ci-infra/stable/scripts/ci/"
                "fleet_compile_result.py\" || exit 98\n"
                "while [[ $1 != -o ]]; do shift; done\n"
                "cp \"$READER_FIXTURE\" \"$2\"\n"
                "exit \"$CURL_RC\"\n"
            )
            # Simulate the wall timeout without waiting 420 seconds.
            timeout = bin_dir / "timeout"
            timeout.write_text(
                "#!/bin/bash\n"
                "[[ $1 == 420s ]] || exit 99\n"
                "shift\n"
                "[[ $TIMED_OUT == 1 ]] && exit 124\n"
                "exec \"$@\"\n"
            )
            for program in (curl, timeout):
                program.chmod(0o755)
            summary, output = root / "summary", root / "output"
            summary.touch()
            output.touch()
            env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
                   "BASH_ENV": "", "HEAD_SHA": "a"*40, "BASE_SHA": "b"*40, "PR": "42",
                   "GITHUB_REPOSITORY": "manaflow-ai/cmux", "RUNNER_TEMP": tmp,
                   "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(summary),
                   "READER_FIXTURE": str(reader), "VERDICT": word, "READER_RC": str(reader_rc),
                   "CURL_RC": str(curl_rc), "TIMED_OUT": str(int(timed_out))}
            proc = subprocess.run(["bash", "-e", "-c", self.probe["run"]], cwd=root, env=env,
                                  capture_output=True, text=True, timeout=10)
            self.assertEqual(list(root.glob("controller-static.*")), [])
            return proc, output.read_text(), summary.read_text()

    def test_terminal_pass_reuses_and_terminal_fail_remains_red(self):
        proc, output, summary = self.run_probe("pass")
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(output, "verdict=pass\n")
        self.assertIn("before checkout", summary)
        proc, output, _ = self.run_probe("fail")
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertEqual(output, "")
        self.assertIn("static checks failed", proc.stdout)

    def test_inconclusive_and_errors_preserve_original_fallback(self):
        for word, reader_rc, curl_rc, timed_out, expected_out in (
            ("pending", 0, 0, False, "checked=true\n"),
            ("none", 0, 0, False, "checked=true\n"),
            ("down", 0, 0, False, "checked=true\n"),
            ("superseded", 0, 0, False, "checked=true\n"),
            ("pass", 1, 0, False, ""),
            ("pass", 0, 1, False, ""),
            ("pass", 0, 0, True, ""),
        ):
            with self.subTest(word=word, reader_rc=reader_rc, curl_rc=curl_rc, timed_out=timed_out):
                proc, output, _ = self.run_probe(word, reader_rc, curl_rc, timed_out)
                self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
                self.assertEqual(output, expected_out)
                self.assertIn("using the normal checkout", proc.stdout)


if __name__ == "__main__":
    unittest.main()
