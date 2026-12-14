"""Synthetic compiler receipts exercise isolation and failure handling, not Rust speed."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from benchlib.bench import BenchError, Context  # noqa: E402
from benches.rust_leaf_rebuild import BENCH, parse_test_log  # noqa: E402


class LeafRebuildTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "checkout"
        self.root.mkdir()
        self.source = self.root / "cmux-tui/src/lib.rs"
        self.source.parent.mkdir(parents=True)
        self.source.write_bytes(b"fn original() {}\n")
        self.git("init", "-q")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "add", ".")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "fixture")
        self.work = Path(temp.name) / "output"
        self.work.mkdir()
        stub = Path(temp.name) / "bin"
        stub.mkdir()
        (stub / "rustc").write_text("#!/bin/sh\necho rustc-fixture\n")
        (stub / "cargo").write_text('''#!/bin/sh
if [ "$1" = -V ]; then echo cargo-fixture; exit 0; fi
[ "$1" = test ] || exit 23
printf '%s\\n' "$CARGO_TARGET_DIR" >> "$BENCH_LOG"
if [ ! -f "$CARGO_TARGET_DIR/seen" ]; then
  touch "$CARGO_TARGET_DIR/seen"
  fresh=false
elif grep -q 'const _:' src/lib.rs; then
  [ "${FAIL_EDIT:-0}" = 0 ] || exit 42
  fresh=false
else
  fresh=true
fi
printf '{"reason":"compiler-artifact","fresh":%s}\\n' "$fresh"
printf '%s\\n' 'test policy::one ... ok' 'test policy::two ... ok' 'test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s'
''')
        for executable in stub.iterdir():
            executable.chmod(0o755)
        self.log = Path(temp.name) / "calls"
        self.env = {"PATH": str(stub) + os.pathsep + os.environ["PATH"], "BENCH_LOG": str(self.log)}
        self.args = {"disposable": "1", "checkout": str(self.root), "source": "cmux-tui/src/lib.rs",
                     "package": "leaf", "filter": "policy", "workload": "policy", "expected": "2", "rounds": "2"}
        self.ctx = Context(bench=BENCH, build={"channel": "sha", "sha": self.git("rev-parse", "HEAD")},
                           host_role="anywhere", args=self.args, workdir=self.work)

    def git(self, *args):
        return subprocess.check_output(["git", *args], cwd=self.root, text=True).strip()

    def test_test_only_target_and_inventory(self):
        with patch.dict(os.environ, self.env):
            BENCH.run(self.ctx)
        doc = json.loads((self.work / "rust-leaf-rebuild.json").read_text())
        self.assertEqual([row["phase"] for row in doc["rows"]], ["target-cold", "resident", "one-edit", "one-edit"])
        self.assertEqual([row["nonfresh_artifacts"] for row in doc["rows"]], [1, 0, 1, 1])
        self.assertEqual(doc["test_names"], ["policy::one", "policy::two"])
        calls = self.log.read_text().splitlines()
        self.assertEqual(len(calls), 5)
        self.assertEqual(len(set(calls)), 1)
        self.assertFalse(Path(calls[0]).exists())
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertEqual(len(self.ctx.rows), 6)
        self.assertEqual(self.source.read_bytes(), b"fn original() {}\n")

    def test_failed_edit_restores_source_and_emits_no_rows(self):
        with patch.dict(os.environ, {**self.env, "FAIL_EDIT": "1"}):
            with self.assertRaisesRegex(BenchError, "Cargo exited 42"):
                BENCH.run(self.ctx)
        self.assertEqual(self.source.read_bytes(), b"fn original() {}\n")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertFalse(self.ctx.rows)

    def test_dirty_checkout_refused_before_cargo(self):
        self.source.write_text("dirty")
        with patch.dict(os.environ, self.env):
            with self.assertRaisesRegex(BenchError, "checkout must be clean"):
                BENCH.run(self.ctx)
        self.assertFalse(self.log.exists())
        self.assertEqual(self.source.read_text(), "dirty")

    def test_missing_test_output_refused(self):
        log = self.work / "empty.log"
        log.write_text("test result: ok. 0 passed; 0 failed; 0 ignored;\n")
        with self.assertRaisesRegex(BenchError, "expected 2 distinct"):
            parse_test_log(log, 2)

    def test_wrong_sha_or_incomplete_receipt_refused(self):
        with patch.dict(os.environ, self.env):
            BENCH.run(self.ctx)
        receipt = self.work / "rust-leaf-rebuild.json"
        doc = json.loads(receipt.read_text())
        for bad in ({**doc, "sha": "0" * 40}, {**doc, "rows": doc["rows"][:-1]}):
            receipt.write_text(json.dumps(bad))
            with self.assertRaisesRegex(BenchError, "invalid receipt"):
                BENCH.ingest(self.ctx, receipt)


    def test_receipt_comparison_keeps_measured_identity(self):
        with patch.dict(os.environ, self.env):
            BENCH.run(self.ctx)
        receipt = self.work / "rust-leaf-rebuild.json"
        doc = json.loads(receipt.read_text())
        measured = doc["host"]
        self.assertEqual(measured, self.ctx.host)

        def imported(value, args=None):
            receipt.write_text(json.dumps(value))
            ctx = Context(bench=BENCH, build=self.ctx.build, host_role="anywhere",
                          host={"name": "importer", "role": "anywhere", "os": "Other", "chip": "other"},
                          args=args or {}, workdir=self.work)
            BENCH.ingest(ctx, receipt)
            return ctx

        ctx = imported(doc)
        self.assertEqual(ctx.host, measured)
        self.assertTrue(all(row["host"] == measured for row in ctx.rows))
        labels = ctx.rows[0]["labels"]
        for changes in ({"test_names": ["different::one", "different::two"]},
                        {"rustc": "different compiler"}, {"cargo": "different Cargo"},
                        {"host": {**measured, "name": measured["name"] + "-other"}}):
            with self.subTest(changes=changes):
                self.assertNotEqual(labels, imported({**doc, **changes}).rows[0]["labels"])
        self.assertEqual(labels, imported({**doc, "test_names": list(reversed(doc["test_names"]))}).rows[0]["labels"])

        for changes in ({"test_names": "ab"}, {"test_names": ["one", "two", "one"]},
                        {"test_names": ["one", "one"]}, {"test_names": ["one", 3]},
                        {"test_names": ["one", ""]}, {"host": {}},
                        {"host": {**measured, "role": "fleet"}}, {"rustc": ""}, {"cargo": ""}):
            with self.subTest(changes=changes), self.assertRaisesRegex(BenchError, "invalid receipt"):
                imported({**doc, **changes})
        with self.assertRaisesRegex(BenchError, "capture host disagrees"):
            imported(doc, {"capture_host": measured["name"] + "-other"})


if __name__ == "__main__":
    unittest.main()
