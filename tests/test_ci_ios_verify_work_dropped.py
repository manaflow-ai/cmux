#!/usr/bin/env python3
"""ios_verify removes its ios-verify-* work folder when main returns, and web-bundle-matrix.sh its own scratch OUT
on green: kept, both stayed in the session TMPDIR until it was swept (gcp-codex-swarm-04, 2026-11-29: 13.8 GiB in
/tmp/acpmux-1002/t; gcp-agent-lane-5 the same day, 16.6 GiB of ios-verify-* whose only read was comment.md)."""
from __future__ import annotations

import ast
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ios_verify  # noqa: E402


class DropWorkTest(unittest.TestCase):
    def test_drops_the_folder(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            work = Path(d) / "ios-verify-x"
            (work / "step-1").mkdir(parents=True)
            (work / "step-1" / "shot.png").write_bytes(b"x" * 1024)
            (work / "comment.md").write_text("proof")
            with mock.patch.dict(os.environ, {ios_verify.KEEP_WORK_ENV: ""}):
                ios_verify.drop_work(work)
            self.assertFalse(work.exists())

    def test_keep_env_keeps_and_names_it(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            work = Path(d) / "ios-verify-y"
            work.mkdir()
            with mock.patch.dict(os.environ, {ios_verify.KEEP_WORK_ENV: "1"}), \
                    mock.patch("sys.stderr") as err:
                ios_verify.drop_work(work)
            self.assertTrue(work.is_dir())
            self.assertIn(str(work), "".join(c.args[0] for c in err.write.call_args_list))

    def test_main_drops_work_in_a_finally(self) -> None:
        """Every return and raise after the mkdtemp (queued, detached, spooled, a crash) goes through drop_work."""
        tree = ast.parse((ROOT / "scripts/ci/ios_verify.py").read_text(encoding="utf-8"))
        main = next(n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name == "main")
        body = main.body
        made = next(i for i, n in enumerate(body) if isinstance(n, ast.Assign)
                    and "mkdtemp" in ast.unparse(n.value) and ast.unparse(n.targets[0]) == "work")
        after = body[made + 1:]
        self.assertEqual(len(after), 1, "main does work after the mkdtemp outside the try that drops it")
        self.assertIsInstance(after[0], ast.Try)
        self.assertIn("drop_work(work)", ast.unparse(after[0].finalbody))


class WebMatrixScratchTest(unittest.TestCase):
    def test_green_drops_only_a_scratch_it_made(self) -> None:
        script = (ROOT / "scripts/ci/web-bundle-matrix.sh").read_text(encoding="utf-8")
        self.assertIn('OUT="$(mktemp -d "${TMPDIR:-/tmp}/web-bundle-matrix.XXXXXX")"; MADE_OUT=1;', script)
        green = script.index('echo "web bundle matrix: green in')
        red = script.index('if [ -n "$FAILED" ]; then\n  name=')
        drop = script.index('rm -rf -- "$OUT"')
        self.assertGreater(drop, green, "the scratch goes only after the green line")
        self.assertGreater(green, red, "a red exits before the drop, keeping the log it names")
        self.assertIn('[ "$MADE_OUT" = 1 ]', script[green:drop + 40], "an --out DIR the caller named is never removed")


if __name__ == "__main__":
    unittest.main()
