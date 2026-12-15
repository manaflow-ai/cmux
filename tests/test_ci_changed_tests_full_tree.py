#!/usr/bin/env python3
"""The full-tree checkout in changed-tests.yml must widen the first checkout's sparse set.

A second actions/checkout without a sparse-checkout input keeps the sparse config the first one wrote, so a changed
test that reads a file outside the routing paths dies with FileNotFoundError (pin PRs went red on this). This test
also reads files outside that set (.node-version), so it proves the fix on the pull request that carries it.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class ChangedTestsFullTree(unittest.TestCase):
    def test_second_checkout_widens_sparse_set(self):
        text = (ROOT / ".github/workflows/changed-tests.yml").read_text()
        m = re.search(r"- name: Checkout the full tree for changed tests\n(.*?)\n      - name:", text, re.S)
        self.assertIsNotNone(m)
        self.assertRegex(m.group(1), r"sparse-checkout-cone-mode: false")
        self.assertRegex(m.group(1), r"sparse-checkout: \|\n\s+/\*")

    def test_full_tree_is_present(self):
        for rel in (".node-version", "scripts/cmux-next/settings-exports.txt", ".github/actions/cache-restore/action.yml"):
            self.assertTrue((ROOT / rel).exists(), rel)

    def test_changed_tests_run_from_the_pull_request_checkout(self):
        text = (ROOT / ".github/workflows/changed-tests.yml").read_text()
        self.assertNotIn("Lay ci-stable copied tests", text)
        self.assertNotIn("Restore changed test files from the pull request", text)
        self.assertIn("- name: Route every changed test file", text)

    def test_candidates_skips_full_checkout_for_non_runnable_tests(self):
        import os
        import stat
        import subprocess
        import tempfile
        import textwrap

        wf = (ROOT / ".github/workflows/changed-tests.yml").read_text(encoding="utf-8")
        m = re.search(
            r"- name: Look for test paths in the complete diff\n.*?<<'PY'\n(.*?)\n\s+PY",
            wf,
            re.S,
        )
        self.assertIsNotNone(m)
        script = textwrap.dedent(m.group(1))
        self.assertIn("- name: Checkout changed non-runnable test paths for routing", wf)

        with tempfile.TemporaryDirectory() as tmp:
            fake_bin = Path(tmp) / "bin"
            fake_bin.mkdir()
            fake_git = fake_bin / "git"
            fake_git.write_text(
                "#!/usr/bin/env python3\n"
                "import sys\n"
                "existing = {'webviews/test/foo.test.ts', 'Native/App/Tests/FooTests.swift'}\n"
                "args = sys.argv[1:]\n"
                "idx = args.index('--') + 1 if '--' in args else len(args)\n"
                "found = [p for p in args[idx:] if p in existing]\n"
                "sys.stdout.write(''.join(p + '\\0' for p in found))\n",
                encoding="utf-8",
            )
            fake_git.chmod(fake_git.stat().st_mode | stat.S_IXUSR)
            env = {**os.environ, "PATH": f"{fake_bin}:{os.environ.get('PATH', '')}"}

            def run_candidates(changed_paths):
                paths_file = Path(tmp) / "paths.txt"
                paths_file.write_text("\n".join(changed_paths) + "\n", encoding="utf-8")
                res = subprocess.run(
                    ["python3", "-I", "-c", script, str(paths_file)],
                    cwd=ROOT,
                    env=env,
                    check=True,
                    capture_output=True,
                    text=True,
                )
                return res.stdout

            out_js = run_candidates(["webviews/test/foo.test.ts", "Native/App/Tests/FooTests.swift"])
            self.assertIn("full=false\n", out_js)
            self.assertIn("non_runnable_sparse=true\n", out_js)
            self.assertIn("/webviews/test/foo.test.ts\n", out_js)
            self.assertIn("/Native/App/Tests/FooTests.swift\n", out_js)

            out_py = run_candidates(["webviews/test/foo.test.ts", "tests/test_bar.py"])
            self.assertIn("full=true\n", out_py)
            self.assertIn("non_runnable_sparse=false\n", out_py)

            out_deleted = run_candidates(["webviews/test/deleted.test.ts"])
            self.assertIn("full=false\n", out_deleted)
            self.assertIn("non_runnable_sparse=false\n", out_deleted)


if __name__ == "__main__":
    unittest.main()
