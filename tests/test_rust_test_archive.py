import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

HELPER = Path(__file__).resolve().parents[1] / "scripts/ci/rust_test_archive.py"
_spec = importlib.util.spec_from_file_location("rust_test_archive", HELPER)
rta = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rta)

BASE = {"schema": rta.SCHEMA, "tree": "abc", "cargo_lock": "l", "workspace": "/w/cmux-tui",
        "host": "x86_64-unknown-linux-gnu", "libc": "glibc-2.39", "env": {}, "ghostty_next": "g",
        "selection": ["-p", "acpmux", "--lib"]}


class CompareTest(unittest.TestCase):
    def test_equal_is_a_hit(self):
        self.assertEqual(rta.compare(dict(BASE), dict(BASE)), [])

    def test_every_key_misses(self):
        for key in rta.KEYS:
            other = dict(BASE, **{key: "different"})
            reasons = rta.compare(BASE, other)
            self.assertTrue(reasons and reasons[0].startswith(key + ":"), key)

    def test_builder_toolchain_is_provenance_not_a_key(self):
        self.assertEqual(rta.compare(dict(BASE, rustc="rustc 1.90"), dict(BASE)), [])

    def test_dirty_archive_never_hits(self):
        dirty = dict(BASE, tree="abc+dirty")
        self.assertTrue(rta.compare(dirty, dict(dirty)))


class LoadTest(unittest.TestCase):
    def test_tampered_archive_misses(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / rta.ARCHIVE).write_bytes(b"one")
            (Path(d) / rta.PROVENANCE).write_text(json.dumps(dict(BASE, archive_sha256=rta.sha256(Path(d) / rta.ARCHIVE))))
            self.assertEqual(rta.load(d)[1], [])
            (Path(d) / rta.ARCHIVE).write_bytes(b"two")
            self.assertIn("archive_sha256", rta.load(d)[1][0])

    def test_missing_provenance_misses(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertIsNone(rta.load(d)[0])


class RunCommandsTest(unittest.TestCase):
    def test_hit_runs_the_archive_with_a_partition(self):
        mode, cmd = rta.run_commands("/a", BASE, [], Path("/r/cmux-tui"), Path("/x"), "hash:2/4", ["cmux_next_"], False)
        self.assertEqual(mode, "archive")
        self.assertIn("--archive-file", cmd)
        self.assertEqual(cmd[cmd.index("--workspace-remap") + 1], "/r/cmux-tui")
        self.assertEqual(cmd[cmd.index("--partition") + 1], "hash:2/4")
        self.assertNotIn("--locked", cmd)

    def test_miss_or_override_builds_fresh_with_the_same_selection(self):
        for reasons, fresh in ((["tree: x"], False), ([], True)):
            mode, cmd = rta.run_commands("/a", BASE, reasons, Path("/t"), Path("/x"), None, ["f"], fresh)
            self.assertEqual(mode, "fresh")
            self.assertEqual(cmd[:4], ["cargo", "nextest", "run", "--locked"])
            self.assertEqual(cmd[4:7], BASE["selection"])
            self.assertNotIn("--archive-file", cmd)


if __name__ == "__main__":
    unittest.main()
