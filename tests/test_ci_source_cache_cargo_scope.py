#!/usr/bin/env python3
"""An explicit Cargo lock scope never widens to unrelated workspace locks."""
from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = "scripts/ci/source-cache-cargo.sh"
LOCKS = ("cmux-tui/Cargo.lock", "cmux-tui/other/Cargo.lock",
         "cmux-tui/build-support/notices/cargo-zigbuild-0.20.0.Cargo.lock")


class SourceCacheScope(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        script = self.root / SCRIPT
        script.parent.mkdir(parents=True)
        shutil.copy2(ROOT / SCRIPT, script)
        for rel in LOCKS:
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("version = 4\n", encoding="utf-8")
        fetch = self.root / "cmux-tui/build-support/notices/fetch_crates.py"
        fetch.write_text("import json, sys\nprint(json.dumps(sys.argv[1:]))\n", encoding="utf-8")
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        subprocess.run(["git", "-C", str(self.root), "add", *LOCKS], check=True)

    def invoke(self, *args):
        return subprocess.run(["bash", str(self.root / SCRIPT), *args], cwd=self.root,
                              env={**os.environ, "CARGO_HOME": str(self.root / "cache")},
                              capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)

    def selected(self, result):
        self.assertEqual(result.returncode, 0, result.stderr)
        args = json.loads(result.stdout.splitlines()[-1])
        return [args[i + 1] for i, arg in enumerate(args) if arg == "--lock"]

    def test_default_retains_every_tracked_workspace_lock(self):
        self.assertCountEqual(self.selected(self.invoke()), [str(self.root / rel) for rel in LOCKS])

    def test_projected_lock_is_the_only_prefill_input(self):
        projected = self.root / "reducer space" / "Cargo.lock"
        projected.parent.mkdir()
        projected.write_text("version = 4\n", encoding="utf-8")
        self.assertEqual(self.selected(self.invoke("--lock", str(projected))), [str(projected)])

    def test_missing_empty_or_invalid_scope_fails_without_prefill(self):
        empty = self.root / "empty.lock"
        empty.touch()
        for args in (("--lock", "missing.lock"), ("--lock", str(empty)), ("--lock",),
                     ("--unknown", LOCKS[0]), ("--lock", LOCKS[0], LOCKS[1])):
            with self.subTest(args=args):
                result = self.invoke(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn("NONEMPTY_LOCKFILE", result.stderr)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
