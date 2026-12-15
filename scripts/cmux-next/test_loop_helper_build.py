#!/usr/bin/env python3
"""loop.py build_env: a change to the Screen Sharing helper's own crates lets the slot's build compile that helper
(CMUX_NEXT_SCREEN_HELPER_BUILD), so the leased DEV app runs the change's Computer Use engine and not the installed
NIGHTLY's helper (cmux#83668, 2026-12-14); any other change leaves the variable unset.
Run: python3 scripts/cmux-next/test_loop_helper_build.py
"""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

SCRIPT = (HERE / "build-screen-sharing-helper.sh").read_text(encoding="utf-8")


def git(repo, *args):
    subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args], check=True,
                   capture_output=True)


class HelperSourceChanged(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        git(self.repo, "init", "-q")
        (self.repo / "scripts/cmux-next").mkdir(parents=True)
        (self.repo / loop.HELPER_SCRIPT).write_text(SCRIPT, encoding="utf-8")
        (self.repo / "cmux-tui/crates/cmux-computer-use").mkdir(parents=True)
        (self.repo / "cmux-tui/crates/cmux-computer-use/lib.rs").write_text("a\n")
        (self.repo / "other.txt").write_text("a\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")
        git(self.repo, "update-ref", f"refs/remotes/origin/{loop.BASE_BRANCH}", "HEAD")
        self.p = {"checkout": self.repo}

    def commit(self, path):
        (self.repo / path).write_text("b\n")
        git(self.repo, "commit", "-qam", "change")

    def test_the_helper_inputs_are_read_from_the_script(self):
        paths = loop.helper_inputs(SCRIPT)
        self.assertIn("cmux-tui/crates/cmux-computer-use", paths)
        self.assertIn("scripts/ci/screen_sharing_helper_release.py", paths)

    def test_no_change_reads_false(self):
        self.assertFalse(loop.helper_source_changed(self.p))

    def test_an_unrelated_change_reads_false(self):
        self.commit("other.txt")
        self.assertFalse(loop.helper_source_changed(self.p))

    def test_a_computer_use_crate_change_reads_true(self):
        self.commit("cmux-tui/crates/cmux-computer-use/lib.rs")
        self.assertTrue(loop.helper_source_changed(self.p))

    def test_a_missing_checkout_reads_false(self):
        self.assertFalse(loop.helper_source_changed({"checkout": self.repo / "nope"}))


class BuildAllowed(unittest.TestCase):
    def allowed(self, **env):
        base = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS", "NX_JOB_ID",
                                                                 "CMUX_FLEET_BUILD_TAG", "CMUX_NEXT_SCREEN_HELPER_BUILD")}
        with tempfile.TemporaryDirectory() as d:
            base.update(env, CMUX_NO_LOCAL_BUILDS_FILE=str(Path(d) / "absent"))
            return subprocess.run([str(HERE / "build-screen-sharing-helper.sh"), "--check-build-allowed"], env=base,
                                  stdin=subprocess.DEVNULL, timeout=60).returncode == 0

    def test_only_the_slot_variable_or_a_fleet_tag_allows_a_build(self):
        self.assertFalse(self.allowed())
        self.assertTrue(self.allowed(CMUX_NEXT_SCREEN_HELPER_BUILD="1"))
        self.assertTrue(self.allowed(CMUX_FLEET_BUILD_TAG="t"))

    def test_a_marked_interactive_mac_still_builds_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            marker = Path(d) / "no-local-builds"
            marker.write_text("")
            env = {k: v for k, v in os.environ.items() if k not in ("CI", "GITHUB_ACTIONS", "NX_JOB_ID")}
            env.update(CMUX_NEXT_SCREEN_HELPER_BUILD="1", CMUX_NO_LOCAL_BUILDS_FILE=str(marker))
            done = subprocess.run([str(HERE / "build-screen-sharing-helper.sh"), "--check-build-allowed"], env=env,
                                  stdin=subprocess.DEVNULL, timeout=60)
            self.assertNotEqual(done.returncode, 0)


class BuildEnvTag(unittest.TestCase):
    """A tree cut before cmux#83703 ignores CMUX_NEXT_SCREEN_HELPER_BUILD, so the slot also names a fleet tag then."""

    def test_the_tag_is_set_only_when_the_helper_changed(self):
        src = (HERE / "loop.py").read_text(encoding="utf-8")
        block = src[src.index("if helper_source_changed(p):"):]
        block = block[:block.index("env.setdefault(\"CMUX_RELOAD_NO_GLOBAL_CLI_LINKS\"")]
        self.assertIn("CMUX_NEXT_SCREEN_HELPER_BUILD", block)
        self.assertIn("CMUX_FLEET_BUILD_TAG", block)


if __name__ == "__main__":
    unittest.main()
