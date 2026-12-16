"""Protocol IR routing against real committed blobs, including missing sides of a diff."""
from __future__ import annotations

import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import acpmux_protocol_ir_gate as gate  # noqa: E402


class Scan(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        root = patch.object(gate, "ROOT", self.root)
        root.start()
        self.addCleanup(root.stop)
        self.git("init", "-q")
        self.src = "cmux-tui/crates/acpmux/src/"

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.root), *args])

    def put(self, name, text):
        file = self.root / self.src / name
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_bytes(text)

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")

    def test_same_verdict_as_reading_each_revision(self):
        self.put("old schema.rs", b"#[derive(JsonSchema)]")
        self.put("retired.rs", b"schemars::schema")
        self.put("plain.rs", b"JsonSchemaSuffix")
        self.put("a.rs", b"JsonSchema")
        self.commit()
        (self.root / self.src / "old schema.rs").unlink()
        self.put("retired.rs", b"struct T;")
        self.put("plain.rs", b"_schemars")
        self.put("[a].rs", b"struct T;")
        self.put("added:\t蓝.rs", b"impl JsonSchema for T {}")
        self.put("protocol/mod.rs", b"mod commands;")
        self.commit()
        self.put("plain.rs", b"JsonSchema")  # dirty content must not select this file
        paths = [self.src + name for name in ("retired.rs", "[a].rs", "added:\t蓝.rs", "protocol/mod.rs",
                                              "plain.rs", "old schema.rs", "retired.rs")]

        def read(rev):
            return lambda path: subprocess.run(["git", "-C", str(self.root), "show", f"{rev}:{path}"],
                                               capture_output=True, text=True).stdout

        expected = gate.ir_inputs(paths, read("HEAD"), read("HEAD^"))
        self.assertEqual(expected, [paths[i] for i in (0, 2, 3, 5, 6)])
        with patch.object(subprocess, "run", wraps=subprocess.run) as calls:
            self.assertEqual(gate.changed_ir_inputs(paths, "HEAD^"), expected)
        self.assertLessEqual(calls.call_count, 4)

    def test_invalid_base_does_not_turn_into_a_clean_skip(self):
        self.put("plain.rs", b"struct T;")
        self.commit()
        with self.assertRaises(subprocess.CalledProcessError):
            gate.changed_ir_inputs([self.src + "plain.rs"], "missing-base")

    def test_invalid_source_does_not_turn_into_a_clean_skip(self):
        self.put("plain.rs", b"struct T;")
        self.commit()
        self.put("plain.rs", b"\xff")
        self.commit()
        with self.assertRaises(UnicodeDecodeError):
            gate.changed_ir_inputs([self.src + "plain.rs"], "HEAD^")

    def test_missing_blob_is_not_a_deleted_path(self):
        self.put("a.rs", b"before")
        self.commit()
        self.put("a.rs", b"JsonSchema")
        self.commit()
        oid = self.git("rev-parse", "HEAD:" + self.src + "a.rs").decode().strip()
        obj = self.root / ".git" / "objects" / oid[:2] / oid[2:]
        obj.rename(self.root / "unreadable")
        with self.assertRaises((ValueError, subprocess.CalledProcessError)):
            gate.changed_ir_inputs([self.src + "a.rs"], "HEAD^")

    def test_real_diff_and_generator_verdict(self):
        self.put("plain.rs", b"struct T;")
        self.commit()
        self.put("new\nblue.rs", b"JsonSchema")
        self.commit()
        for rc in (0, 1, 101):
            with self.subTest(rc=rc), patch.object(subprocess, "call", return_value=rc) as cargo:
                output = io.StringIO()
                with contextlib.redirect_stdout(output):
                    self.assertEqual(gate.main([]), rc)
                self.assertEqual("stale" in output.getvalue(), rc == 1)
                cargo.assert_called_once_with(
                    ["cargo", "run", "--locked", "-q", "-p", "acpmux", "--features", "protocol-ir",
                     "--bin", "acpmux-protocol-ir", "--", "--check"], cwd=self.root / "cmux-tui")

    def test_unconditional_paths_need_no_git_reads(self):
        paths = [*gate.ALWAYS, gate.SPEC + "x", gate.PROTOCOL_DIR + "mod.rs", "docs/a.md"]
        with patch.object(subprocess, "run") as run:
            self.assertEqual(gate.changed_ir_inputs(paths, "missing-base"), paths[:-1])
        run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
