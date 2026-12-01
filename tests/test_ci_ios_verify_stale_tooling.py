#!/usr/bin/env python3
"""ios_verify refuses a --no-merge-base run whose head predates a base fix to the simulator tooling (cmux#62242 at
964d43e3 lacked cmux#65147 and spent a 71 min Mac build before pair-e2e failed), and runs once the head has it."""
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

PAIR = "scripts/ci/cmux_next_pair_e2e.py"


def fake_git(blobs_head: dict, blobs_base: dict, changed: list, fork: str = "f" * 40):
    def git(*args, check=True):
        if args[0] == "merge-base":
            return fork
        if args[0] == "diff":  # git diff -- PATHS lists only those paths
            paths = args[args.index("--") + 1:]
            return "\n".join(f for f in changed if f in paths)
        if args[0] == "rev-parse":
            rev, path = args[-1].split(":", 1)
            return (blobs_base if rev.startswith("origin/") else blobs_head).get(path, "")
        raise AssertionError(args)
    return git


class StaleTooling(unittest.TestCase):
    def test_base_fix_the_head_lacks_is_stale(self):
        git = fake_git({PAIR: "old"}, {PAIR: "new"}, [PAIR])
        with mock.patch.object(ios_verify, "git", git):
            self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next"), [PAIR])

    def test_head_already_carrying_the_fix_is_not(self):
        git = fake_git({PAIR: "new"}, {PAIR: "new"}, [PAIR])
        with mock.patch.object(ios_verify, "git", git):
            self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next"), [])

    def test_no_fork_point_is_not(self):
        git = fake_git({}, {}, [PAIR], fork="")
        with mock.patch.object(ios_verify, "git", git):
            self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next"), [])

    def test_tooling_lists_the_sim_script_and_pair_harness(self):
        self.assertIn(ios_verify.SIM_SCRIPT, ios_verify.SIM_TOOLING)
        self.assertIn(PAIR, ios_verify.SIM_TOOLING)
        root = Path(__file__).resolve().parents[1]
        for f in ios_verify.SIM_TOOLING:
            self.assertTrue((root / f).is_file(), f)

    def test_exit_code_is_distinct(self):
        self.assertNotIn(ios_verify.STALE_TOOLING_EXIT, (0, 1, ios_verify.UNSIGNED_EXIT))

    def test_auto_workflow_keeps_a_stale_head_off_the_base_reds(self):
        # A stale PR head is the PR's state: red here put the workflow on NOW as a base red (run 46237383819).
        wf = (Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()
        branch = f'if [[ "$rc" == {ios_verify.STALE_TOOLING_EXIT} ]]; then'
        self.assertIn(branch, wf)
        tail = wf.split(branch, 1)[1]
        self.assertLess(tail.index("            exit 0\n"), tail.index("\n          fi\n"))
        self.assertLess(wf.index(branch), wf.index('[[ "$rc" -le 1 ]] ||'))


# The head-suites check: ios_verify drops the UI suites and kit targets the head's tree lacks before planning,
# because the automatic run reads feat-cmux-next's flows.json but runs the head's sim script, which exits 2 on a
# suite the head has no class for (cmux#70879 at db9e026, TerminalTUIDragScrollsTheAppUITests, 2026-12-01).
def suites_repo(files: dict[str, str]) -> tuple[Path, str]:
    d = Path(tempfile.mkdtemp(prefix="head-suites-"))
    run = lambda *a: subprocess.run(["git", "-C", str(d), *a], check=True, capture_output=True, text=True).stdout.strip()
    run("init", "-q")
    for path, body in files.items():
        (d / path).parent.mkdir(parents=True, exist_ok=True)
        (d / path).write_text(body)
    run("add", "-A")
    run("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "head")
    return d, run("rev-parse", "HEAD")


def git_in(d: Path):
    def git(*args, check=True):
        p = subprocess.run(["git", "-C", str(d), *args], capture_output=True, text=True)
        if check and p.returncode:
            raise subprocess.CalledProcessError(p.returncode, args)
        return p.stdout.strip()
    return git


class HeadSuites(unittest.TestCase):
    def selection(self):
        return {"ios": True, "ui": ["KeyRowUITests", "TerminalTUIDragScrollsTheAppUITests/testDrag", "BaseUITests"],
                "kit": ["CmuxMobileDesignCoreTests/TerminalScrollDefaultTests", "CmuxMobileNewTests"]}

    def test_drops_suites_and_targets_the_head_lacks(self):
        d, head = suites_repo({
            "cmux-next-ios/UITests/KeyRow.swift": "final class KeyRowUITests: XCTestCase {}\n",
            "cmux-next-ios/UITests/Base.swift": "class BaseUITests: XCTestCase {}\n",
            "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileDesignCoreTests/A.swift": "struct TerminalScrollDefaultTests {}\n",
        })
        sel = self.selection()
        with mock.patch.object(ios_verify, "git", git_in(d)):
            dropped = ios_verify.drop_absent_suites(sel, head)
        self.assertEqual(dropped, ["ui=TerminalTUIDragScrollsTheAppUITests/testDrag", "only=CmuxMobileNewTests"])
        self.assertEqual(sel["ui"], ["KeyRowUITests", "BaseUITests"])
        self.assertEqual(sel["kit"], ["CmuxMobileDesignCoreTests/TerminalScrollDefaultTests"])

    def test_a_head_with_every_suite_keeps_the_selection(self):
        d, head = suites_repo({
            "cmux-next-ios/UITests/All.swift": "final class KeyRowUITests {}\nfinal class TerminalTUIDragScrollsTheAppUITests {}\n"
                                               "class BaseUITests {}\n",
            "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileDesignCoreTests/A.swift": "",
            "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileNewTests/B.swift": "",
        })
        sel = self.selection()
        with mock.patch.object(ios_verify, "git", git_in(d)):
            self.assertEqual(ios_verify.drop_absent_suites(sel, head), [])
        self.assertEqual(sel, self.selection())

    def test_a_head_without_the_test_dirs_is_left_alone(self):
        # The sim script skips both checks when the directory is missing, so nothing is dropped here either.
        d, head = suites_repo({"README.md": "x\n"})
        sel = self.selection()
        with mock.patch.object(ios_verify, "git", git_in(d)):
            self.assertEqual(ios_verify.drop_absent_suites(sel, head), [])
        self.assertEqual(sel, self.selection())

    def test_dirs_match_the_sim_script(self):
        sim = (Path(__file__).resolve().parents[1] / ios_verify.SIM_SCRIPT).read_text()
        self.assertIn(ios_verify.UI_TESTS_DIR, sim)
        self.assertIn(ios_verify.KIT_TESTS_DIR, sim)

    def test_this_tree_drops_nothing_its_own_manifest_names(self):
        import json
        import select_flows
        root = Path(__file__).resolve().parents[1]
        manifest = json.loads(select_flows.MANIFEST.read_text())
        sel = {"ui": sorted({u for f in manifest["flows"] for u in f.get("ui", [])}),
               "kit": sorted({k for f in manifest["flows"] for k in f.get("kit", [])})}
        with mock.patch.object(ios_verify, "git", git_in(root)):
            self.assertEqual(ios_verify.drop_absent_suites(sel, "HEAD"), [])



LOOP = "scripts/ci/ios_verify.py"


class LoopToolingFromBase(unittest.TestCase):
    """cmux#54206 was refused eight times on 11-29 (runs 46250980788 ... 46274049238) for base changes to
    ios_verify.py and proof_record.py, which the automatic run executes from feat-cmux-next, not from the head."""

    def test_loop_files_do_not_count_when_the_loop_runs_from_base(self):
        git = fake_git({LOOP: "old"}, {LOOP: "new"}, [LOOP])
        with mock.patch.object(ios_verify, "git", git):
            self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next",
                                                      ios_verify.tooling_for(Path("/tmp/head"))), [])

    def test_loop_files_count_from_the_head_checkout(self):
        git = fake_git({LOOP: "old"}, {LOOP: "new"}, [LOOP])
        with mock.patch.object(ios_verify, "git", git):
            self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next",
                                                      ios_verify.tooling_for(None)), [LOOP])

    def test_step_files_count_either_way(self):
        git = fake_git({PAIR: "old"}, {PAIR: "new"}, [PAIR])
        with mock.patch.object(ios_verify, "git", git):
            for at in (None, Path("/tmp/head")):
                self.assertEqual(ios_verify.stale_tooling("a" * 40, "origin/feat-cmux-next",
                                                          ios_verify.tooling_for(at)), [PAIR])

    def test_main_passes_the_scripts_at_tooling(self):
        src = (Path(__file__).resolve().parents[1] / "scripts/ci/ios_verify.py").read_text()
        self.assertIn("tooling_for(SCRIPTS_AT)", src)


class RefusalIsSeen(unittest.TestCase):
    wf = (Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()

    def test_stale_refusal_is_an_error_and_a_pr_comment(self):
        branch = f'if [[ "$rc" == {ios_verify.STALE_TOOLING_EXIT} ]]; then'
        body = self.wf.split(branch, 1)[1].split("\n          fi\n", 1)[0]
        self.assertIn("::error title=cmux ios verify (auto)::", body)
        self.assertIn('issues/$PR/comments', body)
        self.assertIn("cmux-ios-verify-base-merge-first $SHA", body)

    def test_catch_up_reruns_red_verify_dispatches(self):
        catch = self.wf.split("  catch-up:", 1)[1]
        self.assertIn("-f event=workflow_dispatch", catch)
        rescue = catch.split("vruns=", 1)[1]
        # A run whose catch-up job was cancelled reads `cancelled` with its verify job red (run 46277597250).
        self.assertIn('"$conclusion" =~ ^(failure|cancelled)$', rescue)
        self.assertIn('select(.name == "cmux ios verify" and .conclusion == "failure")', rescue)
        self.assertIn('gh run rerun "$id" --job "$job"', rescue)


SIM = "scripts/ci/cmux-next-ios-sim.sh"


def fake_git3(head: dict, fork: dict, base: dict):
    def git(*args, check=True):
        if args[0] == "merge-base":
            return "f" * 40
        rev, path = args[-1].split(":", 1)
        return (base if rev.startswith("origin/") else fork if rev == "f" * 40 else head).get(path, "")
    return git


class AutoRunsPastBaseOnlyHarnessChanges(unittest.TestCase):
    """#54206 at ae42bdcb: the base changed cmux-next-ios-sim.sh a minute after the head merged it (#67715)."""

    def test_base_only_change_runs_in_the_auto_path(self):
        git = fake_git3({SIM: "old"}, {SIM: "old"}, {SIM: "new"})
        with mock.patch.object(ios_verify, "git", git), mock.patch.object(ios_verify, "SCRIPTS_AT", Path("/tmp/h")):
            self.assertTrue(ios_verify.auto_tolerates("a" * 40, "origin/feat-cmux-next", [SIM]))

    def test_head_edit_of_a_base_changed_file_still_refuses(self):
        git = fake_git3({SIM: "mine"}, {SIM: "old"}, {SIM: "new"})
        with mock.patch.object(ios_verify, "git", git), mock.patch.object(ios_verify, "SCRIPTS_AT", Path("/tmp/h")):
            self.assertFalse(ios_verify.auto_tolerates("a" * 40, "origin/feat-cmux-next", [SIM]))

    def test_a_head_checkout_run_still_refuses(self):
        git = fake_git3({SIM: "old"}, {SIM: "old"}, {SIM: "new"})
        with mock.patch.object(ios_verify, "git", git), mock.patch.object(ios_verify, "SCRIPTS_AT", None):
            self.assertFalse(ios_verify.auto_tolerates("a" * 40, "origin/feat-cmux-next", [SIM]))


if __name__ == "__main__":
    unittest.main()
