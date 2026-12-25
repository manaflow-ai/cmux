#!/usr/bin/env python3
"""scripts/cmux-next/check-fixture-host-names.py: real machine names stay out of public sample data."""

from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SCRIPT = os.path.join(ROOT, "scripts/cmux-next/check-fixture-host-names.py")
SPEC = importlib.util.spec_from_file_location("check_fixture_host_names", SCRIPT)
check = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(check)

# A stand-in for the maintainers' checker: refuses the word "refused-name" under cmux-tui/, says where only.
FAKE_CHECKER = '''
import os, sys
assert sys.argv[1] == "check-tree"
hits = []
for folder, _, names in os.walk(os.path.join(sys.argv[2], "cmux-tui")):
    for name in names:
        path = os.path.join(folder, name)
        for i, line in enumerate(open(path, encoding="utf-8"), 1):
            if "refused-name" in line:
                hits.append(f"  - {os.path.relpath(path, sys.argv[2])}:{i}")
print("\\n".join(hits))
sys.exit(1 if hits else 0)
'''


class FixtureHostNamesTest(unittest.TestCase):
    def hits(self, line: str) -> list[str]:
        return check.scan_file("webviews/src/x.gallery.ts", line)

    def run_script(self, root: str, checker: str) -> subprocess.CompletedProcess:
        env = {**os.environ, check.CHECKER_ENV: checker}
        return subprocess.run([sys.executable, "-I", SCRIPT, root], capture_output=True, text=True, env=env)

    def test_a_default_mac_host_name_is_a_hit(self):
        for line in ("http://someones-mac-mini:31415/v1", 'host: "Jordans-Mac-mini-2"'):
            with self.subTest(line=line):
                self.assertEqual(len(self.hits(line)), 1)

    def test_neutral_names_and_product_words_pass(self):
        for line in ('text: "studio-mac"', 'peers: ["lab-box", "Office Mac"]', "cmux #22231", "cmux-next",
                     "cmux-tui", "http://mini.tail1234.ts.net:7320", "a blue-green ring", "Mac mini (M4)"):
            with self.subTest(line=line):
                self.assertEqual(self.hits(line), [])

    def test_only_gallery_fixture_files_are_scanned(self):
        for rel in ("Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceHoverCardGallery.swift",
                    "Packages/macOS/CmuxNext/Sources/CmuxNextApp/HomeShowcase.swift",
                    "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Model/SidebarNestedFixture.swift",
                    "webviews/src/a/b.gallery.tsx", "webviews/src/a/b.gallery.ts",
                    "webviews/src/gallery/fixtures/cases.md", "webviews/src/a/runBoardFixture.ts"):
            with self.subTest(rel=rel):
                self.assertTrue(check.is_fixture(rel))
        for rel in ("Packages/macOS/CmuxNext/Sources/CmuxNextApp/AgentTabs.swift", "webviews/src/a/b.tsx",
                    "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/AgentChatActionFixture.swift",
                    "Packages/Shared/CmuxMessagesLab/Sources/MessagesLabHome/Vendor/catalyst/Fixture.swift",
                    "webviews/test/fixtures/palette-eval/overlay.json", "scripts/gallery-compare.sh"):
            with self.subTest(rel=rel):
                self.assertFalse(check.is_fixture(rel))

    def test_the_script_names_the_line_and_fails(self):
        with tempfile.TemporaryDirectory() as root:
            path = os.path.join(root, "Packages/macOS/CmuxNext/Sources/Views/CardGallery.swift")
            os.makedirs(os.path.dirname(path))
            with open(path, "w", encoding="utf-8") as stream:
                stream.write('let ok = "studio-mac"\nlet machine = "someones-mac-mini"\n')
            done = self.run_script(root, "off")
            self.assertEqual(done.returncode, 1)
            self.assertIn("Packages/macOS/CmuxNext/Sources/Views/CardGallery.swift:2: machine name", done.stdout)
            with open(path, "w", encoding="utf-8") as stream:
                stream.write('let machine = "build-box"\n')
            done = self.run_script(root, "off")
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("not readable here, skipped", done.stdout)

    def test_the_maintainers_list_refuses_where_it_can_be_read_and_never_echoes_the_line(self):
        with tempfile.TemporaryDirectory() as root:
            checker = os.path.join(root, "checker.py")
            with open(checker, "w", encoding="utf-8") as stream:
                stream.write(FAKE_CHECKER)
            path = os.path.join(root, "cmux-tui/crates/a/src/a_tests.rs")
            os.makedirs(os.path.dirname(path))
            with open(path, "w", encoding="utf-8") as stream:
                stream.write('let ok = "host-a";\nlet peer = "refused-name";\n')
            done = self.run_script(root, checker)
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertIn("cmux-tui/crates/a/src/a_tests.rs:2", done.stdout)
            self.assertNotIn("refused-name", done.stdout + done.stderr)
            with open(path, "w", encoding="utf-8") as stream:
                stream.write('let peer = "host-b";\n')
            done = self.run_script(root, checker)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("Maintainers' name list: ok", done.stdout)

    def test_a_missing_or_failing_checker_skips_and_never_refuses(self):
        with tempfile.TemporaryDirectory() as root:
            self.assertEqual(self.run_script(root, os.path.join(root, "absent.py")).returncode, 0)
            broken = os.path.join(root, "broken.py")
            with open(broken, "w", encoding="utf-8") as stream:
                stream.write("import sys\nsys.exit(2)\n")
            done = self.run_script(root, broken)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertIn("skipped", done.stdout)

    def test_the_cached_checker_is_reused_for_a_day_and_a_failed_fetch_keeps_the_old_copy(self):
        with tempfile.TemporaryDirectory() as home:
            old = {k: os.environ.get(k) for k in ("XDG_CACHE_HOME", check.CHECKER_ENV)}
            os.environ["XDG_CACHE_HOME"] = home
            os.environ.pop(check.CHECKER_ENV, None)
            try:
                fetched = []
                fetch = lambda: fetched.append(1) or "def main(): pass\n"
                self.assertIsNone(check.private_checker(fetch=lambda: None))
                path = check.private_checker(fetch=fetch)
                self.assertEqual(path, check.cache_path())
                self.assertEqual(check.private_checker(fetch=fetch), path)
                self.assertEqual(len(fetched), 1)
                later = os.path.getmtime(path) + check.CHECKER_MAX_AGE_S + 1
                self.assertEqual(check.private_checker(now=later, fetch=lambda: None), path)
                self.assertEqual(check.private_checker(now=later, fetch=fetch), path)
                self.assertEqual(len(fetched), 2)
            finally:
                for key, value in old.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value


    def test_an_actions_job_never_spends_the_shared_budget_on_a_list_its_token_cannot_read(self):
        # The job token reads only this repository, so the fetch always failed and, with nothing to cache,
        # ran again on every call: 234 GETs in one cmux-next guards job (run 48869178671, 12-11) while the
        # repository's shared REST budget sat at 0.
        self.assertEqual(self.fetches_for({"GITHUB_ACTIONS": "true"}, runs=3), 0)
        self.assertEqual(self.fetches_for({}, runs=1), 1)  # a maintainer's machine still reads it

    def fetches_for(self, env: dict[str, str], runs: int = 5, *, home_per_run: bool = False) -> int:
        """How many `gh api` reads `runs` checks make, with the CI variables cleared and `env` set: a fetch
        that always fails, as the job token's does. `home_per_run` gives each run its own HOME and
        XDG_CACHE_HOME, as the pre-push gate tests do."""
        calls = []
        real_run = check.subprocess.run
        check.subprocess.run = lambda *a, **k: calls.append(a) or subprocess.CompletedProcess(a, 1, "", "")
        ci_keys = [k for k in os.environ if k.startswith(("GITHUB_", "RUNNER_", "ACTIONS_")) or k == "CI"]
        keys = ("XDG_CACHE_HOME", "HOME", "TMPDIR", check.CHECKER_ENV, *ci_keys, *env)
        old = {k: os.environ.get(k) for k in keys}
        with tempfile.TemporaryDirectory() as scratch:
            try:
                for key in (check.CHECKER_ENV, *ci_keys):
                    os.environ.pop(key, None)
                os.environ.update(env)
                os.environ["TMPDIR"] = os.path.join(scratch, "tmp")
                os.makedirs(os.environ["TMPDIR"])
                tempfile.tempdir = None
                for i in range(runs):
                    home = os.path.join(scratch, f"home-{i if home_per_run else 0}")
                    os.environ["HOME"] = home
                    os.environ["XDG_CACHE_HOME"] = os.path.join(home, ".cache")
                    self.assertIsNone(check.private_checker())
            finally:
                check.subprocess.run = real_run
                for key, value in old.items():
                    if value is None:
                        os.environ.pop(key, None)
                    else:
                        os.environ[key] = value
                tempfile.tempdir = None
        return len(calls)

    def test_a_runner_with_github_actions_cleared_still_never_fetches(self):
        # Tests of the pre-push gate clear GITHUB_ACTIONS (it turns the hook's guardrails off) and run this check
        # from a fresh HOME each time, so the fetch above ran again on every gate run: 714 GETs of the list in one
        # `pr pipeline / linux` job and 264 in a cmux-next guards job (2026-12-13 15:22Z and 15:46Z), the bulk of
        # the repository's GITHUB_TOKEN hour that left the gh-merge-green bundle publish with 0 calls.
        for marker in ({"GITHUB_RUN_ID": "1"}, {"GITHUB_WORKFLOW": "pr router"}, {"RUNNER_TEMP": "/tmp/r"},
                       {"ACTIONS_RUNTIME_TOKEN": "x"}, {"CI": "true"}):
            with self.subTest(marker=marker):
                self.assertEqual(self.fetches_for(marker), 0)

    def test_a_list_this_machine_cannot_read_is_asked_for_once_an_hour(self):
        # Where every CI variable is cleared too, a failed read is remembered outside HOME (the gate tests give
        # each run its own HOME) for an hour, so the same machine never asks again on every run.
        self.assertEqual(self.fetches_for({}, runs=5, home_per_run=True), 1)
        self.assertEqual(self.fetches_for({}, runs=5), 1)


if __name__ == "__main__":
    unittest.main()
