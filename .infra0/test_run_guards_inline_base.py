#!/usr/bin/env python3
"""run_guards.py reruns a red guard file on the base right after it fails, not in a second pass after the manifest.

cmux-infra run 48138196484 (2026-12-08): 100 of 636 files were red on head and base alike, and the second pass took
about 400 s of a 1090 s step; the pin bump (retired, RFD 0284) once waited on that step for every bump.
"""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import run_guards  # noqa: E402


class InlineBaseRerun(unittest.TestCase):
    def test_only_a_failing_file_is_rerun_and_while_the_rest_still_runs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "green.py").write_text("raise SystemExit(0)\n")
            (root / "red.py").write_text("raise SystemExit(1)\n")
            (root / "late.py").write_text("import time; time.sleep(1.5)\n")
            reran, at = [], {}
            started_late = threading.Event()

            def on_fail(path: str) -> None:
                reran.append(path)
                at[path] = started_late.is_set()

            real = run_guards.run_one

            def watch(path, root_, timeout):
                if path == "late.py":
                    started_late.set()
                return real(path, root_, timeout)

            run_guards.run_one = watch
            try:
                res = run_guards.run_all(["late.py", "green.py", "red.py"], root, 2, 30, on_fail=on_fail)
            finally:
                run_guards.run_one = real
            self.assertEqual(reran, ["red.py"])
            self.assertEqual([p for p, (ok, _, _) in res.items() if not ok], ["red.py"])
            self.assertTrue(at["red.py"], "the rerun ran before the slow file finished, not after the manifest")

    def test_without_on_fail_nothing_is_rerun(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "red.py").write_text("raise SystemExit(1)\n")
            res = run_guards.run_all(["red.py"], Path(tmp), 1, 30)
            self.assertFalse(res["red.py"][0])


class GuardShardCoordinates(unittest.TestCase):
    def test_invalid_shard_coordinates_are_rejected(self):
        for index, count in ((-1, 3), (3, 3), (0, 0), (0, -1)):
            with self.subTest(index=index, count=count), self.assertRaises(ValueError):
                run_guards.shard(["tests/a.py"], index, count, {})

    def test_valid_empty_shard_and_exact_coverage(self):
        paths = ["tests/a.py", "tests/b.py"]
        shards = [run_guards.shard(paths, i, 3, {}) for i in range(3)]
        self.assertEqual(sorted(path for shard in shards for path in shard), paths)
        self.assertEqual(shards[2], [])

    def test_invalid_cli_shard_stops_before_overlay(self):
        import io
        from contextlib import redirect_stderr

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github" / "workflows").mkdir(parents=True)
            with mock.patch.object(run_guards, "ensure_requirements"), \
                    mock.patch.object(run_guards, "overlay") as overlay:
                for spec in ("0/3", "4/3", "1/0", "1/-1", "1", "1/2/3", "", "a/3"):
                    with self.subTest(spec=spec), redirect_stderr(io.StringIO()) as err:
                        with self.assertRaises(SystemExit) as stop:
                            run_guards.main(["--cmux", str(root), "--only", "tests/a.py", "--shard", spec])
                        self.assertEqual(stop.exception.code, 2)
                        self.assertIn("1 <= I <= N", err.getvalue())
                overlay.assert_not_called()


class BaseCheckoutLifetime(unittest.TestCase):
    def init_repo(self, root: Path) -> None:
        self.git(root, "init", "-q")
        (root / "tracked").write_text("base")
        self.git(root, "add", "tracked")
        self.git(root, "-c", "user.name=Guard test", "-c", "user.email=test@example.invalid",
                 "commit", "-qm", "base")

    def git(self, root: Path, *args: str) -> str:
        return subprocess.run(["git", "-C", str(root), *args], check=True,
                              capture_output=True, text=True).stdout

    def assert_released(self, root: Path, tree: Path, before: str) -> None:
        self.assertFalse(tree.parent.exists(), "temporary checkout root was left behind")
        self.assertEqual(self.git(root, "worktree", "list", "--porcelain"), before)
        self.assertEqual((root / "tracked").read_text(), "base")

    def test_checkout_is_released_after_success_or_guard_exception(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.init_repo(root)
            before = self.git(root, "worktree", "list", "--porcelain")
            for raises in (False, True):
                with self.subTest(raises=raises):
                    def run():
                        with run_guards.base_tree(root, None) as tree:
                            self.assertTrue((tree / "tracked").is_file())
                            (tree / "generated").write_text("guard output")
                            seen.append(tree)
                            if raises:
                                raise RuntimeError("guard raised")
                    seen = []
                    if raises:
                        with self.assertRaisesRegex(RuntimeError, "guard raised"):
                            run()
                    else:
                        run()
                    self.assert_released(root, seen[0], before)

    def test_checkout_is_released_when_overlay_raises(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, infra = Path(tmp) / "repo", Path(tmp) / "infra"
            root.mkdir()
            infra.mkdir()
            (infra / "guards.txt").write_text("")
            self.init_repo(root)
            before = self.git(root, "worktree", "list", "--porcelain")
            seen = []

            def broken_overlay(source, tree):
                seen.append(tree)
                raise RuntimeError("overlay raised")

            with mock.patch.object(run_guards, "overlay", side_effect=broken_overlay):
                with self.assertRaisesRegex(RuntimeError, "overlay raised"):
                    with run_guards.base_tree(root, infra):
                        self.fail("broken overlay must not yield")
            self.assert_released(root, seen[0], before)


class OverlayRemovesDeletedOwnedFiles(unittest.TestCase):
    def test_overlay_inventory_is_source_specific_and_excludes_product_only_paths(self) -> None:
        import json
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            src, base, cmux = root / "owner", root / "base", root / "cmux"
            for tree in (src, base, cmux):
                (tree / "scripts/ci").mkdir(parents=True)
            (src / "tests").mkdir()
            (src / "scripts/ci/head.py").write_text("# head")
            (src / "scripts/ci/__pycache__").mkdir()
            (src / "scripts/ci/__pycache__/head.pyc").write_bytes(b"cache")
            (src / "tests/test_owned.py").write_text("# owner")
            (base / "scripts/ci/base.py").write_text("# base")
            (cmux / "scripts/ci/product.py").write_text("# product")
            for tree in (src, base):
                (tree / "guards.txt").write_text("")
            run_guards.overlay(src, cmux)
            inventory = cmux / run_guards.OWNER_PATHS
            self.assertEqual(json.loads(inventory.read_text()),
                             ["scripts/ci/head.py", "tests/test_owned.py"])
            run_guards.overlay(base, cmux)
            self.assertEqual(json.loads(inventory.read_text()), ["scripts/ci/base.py"])
            self.assertTrue((cmux / "scripts/ci/product.py").is_file())

    def test_overlay_copies_the_guard_manifest_for_wiring_detection(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src, cmux = Path(tmp) / "infra", Path(tmp) / "cmux"
            src.mkdir()
            cmux.mkdir()
            (src / "guards.txt").write_text("tests/test_new_guard.py\n")
            run_guards.overlay(src, cmux)
            self.assertEqual((cmux / "guards.txt").read_bytes(), (src / "guards.txt").read_bytes())
            (cmux / "guards.txt").write_text("tests/test_stale_guard.py\n")
            run_guards.overlay(src, cmux)
            self.assertEqual((cmux / "guards.txt").read_bytes(), (src / "guards.txt").read_bytes())

    def test_a_test_matching_only_a_variant_staged_copy_keeps_cmuxs_bytes(self) -> None:
        # Only tests/X.pr-N.staged is staged (no primary): the kept file must come from that variant, not crash.
        with tempfile.TemporaryDirectory() as tmp:
            src, cmux = Path(tmp) / "infra", Path(tmp) / "cmux"
            (src / "tests").mkdir(parents=True)
            (src / "staged/tests").mkdir(parents=True)
            (cmux / "tests").mkdir(parents=True)
            (src / "tests/test_x.py").write_text("# ci-stable\n")
            (src / "staged/tests/test_x.py.pr-1.staged").write_text("# pr one\n")
            (cmux / "tests/test_x.py").write_text("# pr one\n")
            run_guards.overlay(src, cmux)
            self.assertEqual((cmux / "tests/test_x.py").read_text(), "# pr one\n")

    def test_overlay_without_guard_manifest_preserves_checkout_copy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src, cmux = Path(tmp) / "infra", Path(tmp) / "cmux"
            src.mkdir()
            cmux.mkdir()
            (cmux / "guards.txt").write_text("tests/test_existing_guard.py\n")
            run_guards.overlay(src, cmux)
            self.assertEqual((cmux / "guards.txt").read_text(), "tests/test_existing_guard.py\n")

    def test_an_owned_file_this_repository_deleted_leaves_the_cmux_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            src, cmux = Path(tmp) / "infra", Path(tmp) / "cmux"
            (src / "scripts/ci").mkdir(parents=True)
            (src / "scripts/ci/kept.py").write_text("# new\n")
            (cmux / "scripts/ci").mkdir(parents=True)
            (cmux / ".github").mkdir()
            for name in ("kept.py", "gone.py", "cmux_own.py"):
                (cmux / "scripts/ci" / name).write_text("# old\n")
            (cmux / ".github/ci-infra.manifest").write_text(
                "0" * 64 + "  scripts/ci/kept.py\n" + "1" * 64 + "  scripts/ci/gone.py\n")
            run_guards.overlay(src, cmux)
            self.assertEqual((cmux / "scripts/ci/kept.py").read_text(), "# new\n")
            self.assertFalse((cmux / "scripts/ci/gone.py").exists(), "the retired sync removed it, so the run does")
            self.assertTrue((cmux / "scripts/ci/cmux_own.py").exists(), "a file cmux owns stays")


class EveryRequirementIsChecked(unittest.TestCase):
    """2026-12-09: only yaml was checked, so a runner with PyYAML and no bashlex skipped the venv and
    tests/test_check_ghostty_zig_workflows.py was base red on ModuleNotFoundError."""

    def test_each_line_names_its_import(self) -> None:
        self.assertEqual(run_guards.requirement_modules("# c\nPyYAML>=6\nbashlex>=0.18  # x\nfoo-bar==1\n"),
                         ["yaml", "bashlex", "foo_bar"])

    def test_the_declared_list_has_what_the_guards_import(self) -> None:
        self.assertEqual(set(run_guards.requirement_modules(run_guards.REQUIREMENTS.read_text())) >= {"yaml", "bashlex"},
                         True)


class GuardVenvCache(unittest.TestCase):
    def test_partial_install_retries_and_warm_install_is_reused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            requirements = Path(tmp) / "requirements.txt"
            requirements.write_text("bashlex>=0.18\n")
            calls = []
            fail_install = True

            def run(cmd, **kwargs):
                calls.append(cmd)
                if cmd[1:3] == ["-m", "venv"]:
                    py = Path(cmd[-1]) / "bin" / "python3"
                    py.parent.mkdir(parents=True, exist_ok=True)
                    py.touch()
                elif fail_install:
                    raise subprocess.CalledProcessError(1, cmd)
                return subprocess.CompletedProcess(cmd, 0)

            with mock.patch.object(run_guards.subprocess, "run", side_effect=run):
                with self.assertRaises(subprocess.CalledProcessError):
                    run_guards.prepare_guard_venv(cache, requirements)
                self.assertEqual(len(list(cache.glob("*/bin/python3"))), 1)
                self.assertEqual(list(cache.glob("*/.install-complete")), [])
                fail_install = False
                py = run_guards.prepare_guard_venv(cache, requirements)
                self.assertEqual(len(calls), 4)
                self.assertTrue((py.parent.parent / ".install-complete").is_file())
                self.assertEqual(run_guards.prepare_guard_venv(cache, requirements), py)
                self.assertEqual(len(calls), 4)

    def test_concurrent_callers_share_one_install(self) -> None:
        from concurrent.futures import ThreadPoolExecutor

        with tempfile.TemporaryDirectory() as tmp:
            cache = Path(tmp) / "cache"
            requirements = Path(tmp) / "requirements.txt"
            requirements.write_text("bashlex>=0.18\n")
            installing = threading.Event()
            second_started = threading.Event()
            calls = []

            def run(cmd, **kwargs):
                calls.append(cmd)
                if cmd[1:3] == ["-m", "venv"]:
                    py = Path(cmd[-1]) / "bin" / "python3"
                    py.parent.mkdir(parents=True, exist_ok=True)
                    py.touch()
                else:
                    installing.set()
                    self.assertTrue(second_started.wait(5))
                return subprocess.CompletedProcess(cmd, 0)

            def second():
                self.assertTrue(installing.wait(5))
                second_started.set()
                return run_guards.prepare_guard_venv(cache, requirements)

            with mock.patch.object(run_guards.subprocess, "run", side_effect=run):
                with ThreadPoolExecutor(2) as pool:
                    first = pool.submit(run_guards.prepare_guard_venv, cache, requirements)
                    other = pool.submit(second)
                    self.assertEqual(first.result(timeout=10), other.result(timeout=10))
            self.assertEqual(len(calls), 2, "one venv creation and one pip install")

    def test_reentered_incomplete_environment_fails_explicitly(self) -> None:
        with mock.patch.dict(os.environ, {"CMUX_GUARDS_VENV": "1", "CMUX_GUARDS_IN_VENV": "1"}):
            with mock.patch.object(run_guards, "missing_requirements", return_value=["bashlex"]):
                with self.assertRaisesRegex(SystemExit, "missing required modules: bashlex"):
                    run_guards.ensure_requirements()


class CaseTimings(unittest.TestCase):
    def test_successful_fresh_home_timings_are_visible_without_another_run(self):
        import io
        from contextlib import redirect_stdout
        path = "tests/test_fresh_home_launch_smoke.py"
        output = ("noise\nRan 100 tests\nOK\nSlowest fresh-home smoke cases:\n"
                  "    4.123s  __main__.FreshHomeLaunchSmokeTest.test_seeded\n"
                  "    1.000s  __main__.FreshHomeLaunchSmokeTest.test_ready\n"
                  "unrelated output\n")
        with mock.patch.object(run_guards, "run_one", return_value=(path, True, 5.123, output)) as run:
            stream = io.StringIO()
            with redirect_stdout(stream):
                results = run_guards.run_all([path], Path("."), 1, 30)
            self.assertTrue(results[path][0])
            run.assert_called_once()
            self.assertIn("::group::case timings: " + path, stream.getvalue())
            self.assertIn("4.123s  __main__.FreshHomeLaunchSmokeTest.test_seeded", stream.getvalue())
            self.assertNotIn("unrelated output", stream.getvalue())

    def test_timing_records_are_bounded_and_specific_to_the_emitting_suite(self):
        path = "tests/test_fresh_home_launch_smoke.py"
        output = "Slowest fresh-home smoke cases:\n" + "".join(
            f"  {i}.000s  test_fixture.test_{i}\n" for i in range(20))
        self.assertEqual(len(run_guards.case_timings(path, output)), 10)
        self.assertEqual(run_guards.case_timings("tests/other.py", output), [])
        self.assertEqual(run_guards.case_timings(path, "no timing header\n"), [])
        self.assertEqual(run_guards.case_timings(path, "Slowest fresh-home smoke cases:\nmalformed\n"), [])


class BaseRedsSayWhy(unittest.TestCase):
    def test_the_reason_is_the_failure_lines(self) -> None:
        out = "noise\nFAIL: test_x (m.T.test_x)\nTraceback\nAssertionError: 1 != 2\nRan 3 tests\nFAILED (failures=1)\n"
        self.assertEqual(run_guards.base_red_reason(out), "FAIL: test_x (m.T.test_x)\nAssertionError: 1 != 2")
        self.assertEqual(run_guards.base_red_reason("a\nb\n"), "a\nb")
        self.assertIn("ModuleNotFoundError", run_guards.base_red_reason("x\nModuleNotFoundError: No module named 'q'\n"))


class GuardExecutionReceipt(unittest.TestCase):
    def receipt(self, paths, head, base_reds=(), flaky=(), new_reds=()):
        return run_guards.guard_execution_receipt(
            paths, head, base_reds, flaky, new_reds, product_sha="a" * 40, shard_spec="1/6")

    def test_reports_direct_passes_and_each_distinct_failure_verdict(self):
        head = {"green": (True, 0.1, "sample output"), "old": (False, 0.2, ""),
                "retry": (False, 0.3, ""), "new": (False, 0.4, "")}
        result = self.receipt(list(head), head, ["old"], ["retry"], ["new"])
        self.assertEqual(result["verdicts"], {"green": "passed", "old": "base_red",
                                             "retry": "flaky", "new": "new_red"})
        self.assertTrue(result["complete"])
        self.assertEqual(result["selected_count"], 4)
        self.assertEqual(result["reported_count"], 4)
        self.assertEqual(result["product_sha"], "a" * 40)
        self.assertEqual(result["shard"], "1/6")
        self.assertNotIn("sample output", str(result))

    def test_missing_and_unexpected_results_are_incomplete(self):
        result = self.receipt(["wanted"], {"other": (True, 0.1, "")})
        self.assertEqual(result["verdicts"], {"wanted": "missing"})
        self.assertEqual(result["unexpected"], ["other"])
        self.assertFalse(result["complete"])

    def test_duplicate_paths_are_incomplete_and_an_empty_shard_is_complete(self):
        result = self.receipt(["x", "x"], {"x": (True, 0.1, "")})
        self.assertEqual(result["duplicate_count"], 1)
        self.assertFalse(result["complete"])
        self.assertTrue(self.receipt([], {})["complete"])

    def test_unclassified_and_contradictory_verdicts_are_incomplete(self):
        for ok, base_reds, flaky in ((False, [], []), (False, ["x"], ["x"]), (True, ["x"], [])):
            with self.subTest(ok=ok, base_reds=base_reds, flaky=flaky):
                result = self.receipt(["x"], {"x": (ok, 0.1, "")}, base_reds, flaky)
                self.assertEqual(result["verdicts"], {"x": "unclassified"})
                self.assertFalse(result["complete"])

    def test_duplicate_plan_is_rejected_before_overlay(self):
        from contextlib import redirect_stderr
        import io

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github" / "workflows").mkdir(parents=True)
            with mock.patch.object(run_guards, "ensure_requirements"), \
                    mock.patch.object(run_guards, "overlay") as overlay, redirect_stderr(io.StringIO()) as err:
                with self.assertRaises(SystemExit) as stop:
                    run_guards.main(["--cmux", tmp, "--only", "x.py", "x.py", "--shard", "1/2"])
                self.assertEqual(stop.exception.code, 2)
                self.assertIn("duplicate guard paths", err.getvalue())
            overlay.assert_not_called()


class BaseRedsComeFromTheBase(unittest.TestCase):
    """A red the base shares fails no run; a red the base does not share fails every run, main or pull request. The base
    decides it on every run, no hand-kept list: on 2026-12-14 cmux/base_reds.txt (cmux-infra#8197) failed every main
    run on reds cmux's feat-cmux-next had made, and ci-stable froze for hours twice until #8405 and #8673 added lines."""

    def run_main(self, base_red: bool, event: str = "push") -> tuple[int, str]:
        import contextlib
        import io
        with tempfile.TemporaryDirectory() as tmp:
            cmux, base = Path(tmp) / "cmux", Path(tmp) / "base"
            for tree in (cmux, base):
                (tree / ".github" / "workflows").mkdir(parents=True)
                (tree / "tests").mkdir()
                (tree / "tests" / "test_green.py").write_text("raise SystemExit(0)\n")
            (cmux / "tests" / "test_red.py").write_text("raise SystemExit(1)\n")
            (base / "tests" / "test_red.py").write_text(f"raise SystemExit({int(base_red)})\n")

            @contextlib.contextmanager
            def base_tree(*_args):
                yield base

            out = io.StringIO()
            with mock.patch.object(run_guards, "ensure_requirements"), \
                    mock.patch.object(run_guards, "overlay"), \
                    mock.patch.object(run_guards, "base_tree", base_tree), \
                    mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": event}), \
                    contextlib.redirect_stdout(out):
                code = run_guards.main(["--cmux", str(cmux), "--jobs", "2", "--timeout", "30",
                                        "--only", "tests/test_red.py", "tests/test_green.py"])
            return code, out.getvalue()

    def receipt(self, out: str) -> dict:
        import json
        return json.loads(next(line.split(": ", 1)[1] for line in out.splitlines()
                               if line.startswith("guard-execution-receipt: ")))

    def test_a_red_the_base_shares_passes_a_main_run(self) -> None:
        # The shape of both freezes: a test red on feat-cmux-next, red here and on the base, recorded nowhere.
        code, out = self.run_main(base_red=True)
        self.assertEqual(code, 0, out)
        self.assertIn("base red (1): ['tests/test_red.py']", out)
        receipt = self.receipt(out)
        self.assertTrue(receipt["complete"])
        self.assertEqual(receipt["verdicts"], {"tests/test_green.py": "passed", "tests/test_red.py": "base_red"})

    def test_a_red_the_base_shares_passes_a_pull_request(self) -> None:
        code, out = self.run_main(base_red=True, event="pull_request")
        self.assertEqual(code, 0, out)

    def test_a_red_the_base_does_not_share_fails_a_main_run(self) -> None:
        # The class stays covered: a red this repository's change makes (green on the base) still holds ci-stable.
        code, out = self.run_main(base_red=False)
        self.assertEqual(code, 1, out)
        self.assertIn("new red (1): ['tests/test_red.py']", out)
        self.assertEqual(self.receipt(out)["verdicts"]["tests/test_red.py"], "new_red")

    def test_a_red_the_base_does_not_share_fails_a_pull_request(self) -> None:
        code, out = self.run_main(base_red=False, event="pull_request")
        self.assertEqual(code, 1, out)

    def test_no_hand_kept_list_remains(self) -> None:
        self.assertFalse((Path(run_guards.__file__).parent / "base_reds.txt").exists(),
                         "the base reds are read from the base, not from cmux/base_reds.txt")
        self.assertFalse(hasattr(run_guards, "read_base_reds"))


class MainBaseIsCiStable(unittest.TestCase):
    """On a main run the base is ci-stable (the last promoted commit), not the parent. Main commit A brings in a red
    (say merge skew of two green PRs): A's run fails, but with HEAD^1 as the base the next commit B found the red on A
    too, called it a base red, passed, and ci-stable moved to B with A's break in it (review of cmux-infra#8690)."""

    WORKFLOW = Path(run_guards.__file__).resolve().parent.parent / ".github" / "workflows" / "cmux-guards.yml"

    def step(self) -> tuple[str, dict]:
        import yaml
        jobs = yaml.safe_load(self.WORKFLOW.read_text())["jobs"]
        found = [s for job in jobs.values() for s in job.get("steps", [])
                 if str(s.get("name", "")).startswith("base copy of cmux/")]
        self.assertEqual(len(found), 1, "one base copy step")
        return found[0]["run"], found[0].get("env") or {}

    def git(self, root: Path, *args: str) -> str:
        return subprocess.run(["git", "-C", str(root), "-c", "user.name=Guard test",
                               "-c", "user.email=test@example.invalid", *args],
                              check=True, capture_output=True, text=True).stdout

    def commit(self, repo: Path, red: bool, msg: str) -> None:
        (repo / "cmux" / "tests").mkdir(parents=True, exist_ok=True)
        (repo / "cmux" / "guards.txt").write_text("tests/test_red.py\n")
        (repo / "cmux" / "tests" / "test_red.py").write_text(f"raise SystemExit({int(red)})\n")
        (repo / "commit.txt").write_text(msg)  # A and B differ, so each is a commit
        self.git(repo, "add", "-A")
        self.git(repo, "commit", "-qm", msg)

    def run_event(self, event: str, promoted_head: bool = False) -> tuple[int, str]:
        import contextlib
        import io
        script, _env = self.step()
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            origin = tmp / "origin"
            origin.mkdir()
            self.git(origin, "init", "-q", "-b", "main")
            self.commit(origin, red=False, msg="promoted, green")
            self.git(origin, "branch", "ci-stable")
            self.commit(origin, red=True, msg="A: brings in the red")
            self.commit(origin, red=True, msg="B: the run under test")
            if promoted_head:  # an hourly schedule run after B was promoted: ci-stable is HEAD
                self.git(origin, "branch", "-f", "ci-stable", "HEAD")
            # As actions/checkout lays it: the main commit and its parent, no ci-stable ref.
            subprocess.run(["git", "clone", "-q", "--depth=2", "--single-branch", "-b", "main",
                            f"file://{origin}", str(tmp / "infra")], check=True, capture_output=True)
            subprocess.run(["bash", "-e", "-c", script], cwd=tmp, check=True, capture_output=True,
                           env=dict(os.environ, EVENT=event))
            # The deleted-file check after this step reads HEAD^1: fetching ci-stable must never shallow it away.
            self.git(tmp / "infra", "rev-parse", "--verify", "HEAD^1^{commit}")
            base = tmp / "base" / "cmux"
            (base / ".github" / "workflows").mkdir(parents=True)
            cmux = tmp / "cmux"
            (cmux / ".github" / "workflows").mkdir(parents=True)
            (cmux / "tests").mkdir()
            (cmux / "tests" / "test_red.py").write_text("raise SystemExit(1)\n")

            @contextlib.contextmanager
            def base_tree(*_args):
                yield base

            out = io.StringIO()
            with mock.patch.object(run_guards, "ensure_requirements"), \
                    mock.patch.object(run_guards, "overlay"), \
                    mock.patch.object(run_guards, "base_tree", base_tree), \
                    mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": event}), \
                    contextlib.redirect_stdout(out):
                code = run_guards.main(["--cmux", str(cmux), "--jobs", "1", "--timeout", "30",
                                        "--only", "tests/test_red.py"])
            return code, out.getvalue()

    def test_a_red_parent_with_a_green_ci_stable_fails_a_main_run(self) -> None:
        for event in ("push", "schedule"):
            with self.subTest(event=event):
                code, out = self.run_event(event)
                self.assertEqual(code, 1, out)
                self.assertIn("new red (1): ['tests/test_red.py']", out)

    def test_ci_stable_at_head_keeps_the_parent(self) -> None:
        # ci-stable == HEAD: the base is HEAD itself, so the red is cmux's own, and HEAD^1 still resolves.
        code, out = self.run_event("schedule", promoted_head=True)
        self.assertEqual(code, 0, out)
        self.assertIn("base red (1): ['tests/test_red.py']", out)

    def test_a_pull_request_still_compares_with_its_base(self) -> None:
        # A pull request's HEAD^1 is its base (the merge commit's first parent): a red there too is not the PR's.
        code, out = self.run_event("pull_request")
        self.assertEqual(code, 0, out)

    def test_the_step_reads_the_event(self) -> None:
        _script, env = self.step()
        self.assertIn("github.event_name", str(env.get("EVENT", "")))


if __name__ == "__main__":
    unittest.main()
