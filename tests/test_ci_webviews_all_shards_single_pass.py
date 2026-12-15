#!/usr/bin/env python3
"""Tests for single-pass all-shard listing in webviews_test_shards.py, run-webviews-tests.sh, and webviews_pr_shards.py."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402
import webviews_pr_shards as wps  # noqa: E402
import webviews_test_shards as wts  # noqa: E402


class WebviewsAllShardsSinglePassTests(unittest.TestCase):
    def test_assign_all_matches_single_shard_assign(self) -> None:
        files = [f"test/f{i:02d}.test.ts" for i in range(12)]
        serial = {"test/f00.test.ts", "test/f05.test.ts"}
        durations = {f: float((i + 1) * 3) for i, f in enumerate(files[:10])}
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            f_path = td / "files"
            s_path = td / "serial"
            d_path = td / "durations.json"
            f_path.write_bytes(b"".join(x.encode() + b"\0" for x in files))
            s_path.write_bytes(b"".join(x.encode() + b"\0" for x in sorted(serial)))
            d_path.write_text(json.dumps(durations), encoding="utf-8")

            env = dict(os.environ, CMUX_WEB_TEST_SHARD_HEAD_START="1:60")
            all_out = subprocess.check_output(
                [sys.executable, str(ROOT / "scripts/ci/webviews_test_shards.py"),
                 "assign-all", str(f_path), str(s_path), str(d_path), "4", "6,2,2"],
                env=env, text=True,
            )
            by_shard: dict[int, list[str]] = {s: [] for s in range(1, 5)}
            for line in all_out.splitlines():
                sh, _, name = line.partition("\t")
                by_shard[int(sh)].append(name)

            for sh in range(1, 5):
                single_raw = subprocess.check_output(
                    [sys.executable, str(ROOT / "scripts/ci/webviews_test_shards.py"),
                     "assign", str(f_path), str(s_path), str(d_path), str(sh), "4", "6,2,2"],
                    env=env,
                )
                expected = [x.decode() for x in single_raw.split(b"\0") if x]
                self.assertEqual(by_shard[sh], expected, f"shard {sh} mismatch")

    def test_all_shard_files_respects_monkeypatched_shard_files(self) -> None:
        seen: list[int] = []
        real = wps.shard_files
        wps.shard_files = lambda repo, shard, count, selected: (seen.append(shard), {f"webviews/test/s{shard}.test.ts"})[1]
        try:
            got = wps.all_shard_files(ROOT, 4, None, [2, 4])
        finally:
            wps.shard_files = real
        self.assertEqual(seen, [2, 4])
        self.assertEqual(got, {2: {"webviews/test/s2.test.ts"}, 4: {"webviews/test/s4.test.ts"}})

    def test_outside_doc_fast_path_matches_comments_and_non_matches(self) -> None:
        self.assertFalse(wa.outside_doc(wa.UNTRACKED, "export const x = 1;\n// plain comment\n"))
        self.assertFalse(wa.outside_doc(wa.UNTRACKED, "/** readFileSync in doc comment */\nexport const x = 1;\n"))
        self.assertTrue(wa.outside_doc(wa.UNTRACKED, "import { readFileSync } from 'node:fs';\n"))


if __name__ == "__main__":
    unittest.main()
