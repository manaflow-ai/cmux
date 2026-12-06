#!/usr/bin/env python3
"""scripts/ci/reuse_inputs_closed.py: a reused job gets no key when a keyed file reads a path outside the key."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import reuse_inputs_closed as R  # noqa: E402


def git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True)


class Outside(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")

    def write(self, rel: str, text: str) -> None:
        path = self.repo / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")
        git(self.repo, "add", rel)

    def leaks(self, keyed, skip=None):
        return R.outside(keyed, cwd=str(self.repo), skip=skip)

    def test_reads_inside_the_key_are_closed(self):
        self.write("backend/a.ts", 'import { b } from "./b"\nconst f = new URL("../backend/c.json", import.meta.url)\n')
        self.write("backend/b.ts", "export const b = 1\n")
        self.write("backend/c.json", "{}")
        self.assertEqual(self.leaks(["backend"]), [])

    def test_an_import_a_fixture_and_a_workspace_outside_are_leaks(self):
        self.write("backend/t.test.ts", 'import x from "../tui/fixture.json"\nreadFileSync(join(d, "../tui/v.json"))\n')
        self.write("backend/package.json", '{"workspaces": ["apps/*", "../workers/sdk"]}')
        self.assertEqual(self.leaks(["backend"]), ["tui/fixture.json <- backend/t.test.ts",
                                                   "tui/v.json <- backend/t.test.ts",
                                                   "workers/sdk <- backend/package.json"])
        self.assertEqual(self.leaks(["backend", "tui", "workers/sdk"]), [])

    def test_an_extensionless_import_finds_its_file(self):
        self.write("web/drivers/a.ts", 'import { b } from "../b"\n')
        self.assertEqual(self.leaks(["web/drivers"]), ["web/b <- web/drivers/a.ts"])
        self.assertEqual(self.leaks(["web/drivers", "web/b.ts"]), [])

    def test_a_skipped_file_is_not_read(self):
        self.write("scripts/journey.ts", 'import "./other.ts"\n')
        self.assertEqual(self.leaks(["scripts/journey.ts"], skip=["scripts/journey.ts"]), [])

    def test_a_test_file_read_by_another_file_is_a_leak(self):
        self.write("api/test/a.test.ts", 'import { x } from "./b.test.ts"\n')
        self.write("api/test/b.test.ts", "export const x = 1\n")
        self.assertEqual(len(self.leaks(["api"])), 1)

    def test_a_path_out_of_the_repository_is_a_leak(self):
        self.write("a/x.ts", 'import "../../../y.ts"\n')
        self.assertEqual(len(self.leaks(["a"])), 1)


class BackendKeyIsClosed(unittest.TestCase):  # the real tree, not a fixture
    """The detector for backend.yml's reused jobs: on this tree its key holds every path its keyed files read."""

    def test_backend_reuse_inputs_are_closed(self):
        done = subprocess.run([sys.executable, str(ROOT / "scripts/ci/reuse_inputs_closed.py"),
                               "--workflow", ".github/workflows/backend.yml",
                               "--also-file", "scripts/ci/backend-reuse-inputs.txt"],
                              capture_output=True, text=True, cwd=ROOT)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_the_reused_jobs_opt_in_and_a_retry_saves_nothing(self):
        text = (ROOT / ".github/workflows/backend.yml").read_text(encoding="utf-8")
        self.assertEqual(text.count('reuse-on-push: "true"'), 2)  # api-workerd shards and test
        self.assertEqual(text.count("tree_result.py said --dir \".tree-result-$n\""), 1)  # the scope's all-twelve check
        self.assertIn("steps.first-try.outputs.clean == 'true'", text)
        self.assertEqual(text.count("--vitest-root backend/apps/api --vitest-shard"), 3)  # key, check, scope
        self.assertIn("API_WORKERD_RETRIED_FILE", (ROOT / "scripts/ci/api-workerd-shard.sh").read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
