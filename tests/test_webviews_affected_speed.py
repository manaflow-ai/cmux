#!/usr/bin/env python3
"""Unit tests for webviews_affected.py optimizations: fast literal-leading UNTRACKED & bisect outside_doc,
reverse-BFS always-run detection, UTF-8 byte corpus named_by/select indexing, and content-addressed SCAN_CACHE."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402


def _make_git_repo(root: Path, files: dict[str, str]) -> None:
    for rel, content in files.items():
        target = root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q"], cwd=root, check=True, env=git_env)
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=root, check=True, env=git_env)


class WebviewsAffectedSpeedAndParityTests(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_fast_untracked_matches_regex_reference_across_edge_cases(self) -> None:
        cases = [
            # Clean static imports & comments
            ("import { x } from './helper';\nexport const y = 1;\n", True),
            ("// import fs from 'node:fs'\nexport const ok = true;\n", True),
            ("/**\n * Example: import(dynamicPath) or require('fs')\n */\nexport const ok = 1;\n", True),
            ("export const cmd = `node -e \"require(process.argv[1])\"`;\n", True),
            ("export const cmd = `node -e \"require(process.argv[1])\"`;\n", False),
            # Real untracked constructs
            ("import fs from 'node:fs';\n", True),
            ("import { readFile } from 'fs/promises';\n", True),
            ("import { createServer } from 'vite';\n", True),
            ("import { chromium } from 'playwright';\n", True),
            ("const cp = require('node:child_process');\n", True),
            ("const g = new Bun.Glob('*.ts');\n", True),
            ("const files = import.meta.glob('./*.ts');\n", True),
            ("const f = Bun.file('/tmp/x');\n", True),
            ("Bun.spawn(['echo', 'hi']);\n", True),
            ("import x from 'cmux:bridge';\n", True),
            ("const mod = await import(target);\n", True),
            ("const mod = await import(`./mods/${name}`);\n", True),
            ("const mod = await import('./static.ts');\n", True),
            ("const x = gr_import(ptr, len);\n", True),
            ("const x = obj.import(foo);\n", True),
            ("import /* comment */ './x';\n", True),
            ("import { a } from /* comment */ './x';\n", True),
            ("const r = require /* c */ ('./a');\n", True),
            ("const r = require(dynamicName);\n", True),
            ("const r = require('./static');\n", True),
            # Mixed ignored + real on later line
            ("// import fs from 'fs'\nimport { stat } from 'node:fs';\n", True),
        ]
        for narrow in (True, False):
            with mock.patch.object(wa, "NARROW", narrow):
                for text, app in cases:
                    ref = wa._pattern_outside_doc(wa._DEFAULT_UNTRACKED, text, app)
                    fast = wa.outside_doc(wa.UNTRACKED, text, app)
                    self.assertEqual(fast, ref, f"mismatch narrow={narrow} app={app} text={text!r}")

    def test_reverse_bfs_always_and_byte_corpus_named_by_match_semantics(self) -> None:
        files = {
            "webviews/src/util.ts": "export const u = 1;\n",
            "webviews/src/untrackedMod.ts": "import fs from 'node:fs';\nexport const f = fs;\n",
            "webviews/src/usesUntracked.ts": "import { f } from './untrackedMod';\nexport const g = f;\n",
            "webviews/src/namedReader.ts": "export const target = 'very-long-fixture-name.json';\n",
            "webviews/src/unreachable.ts": "export const orphan = 'very-long-fixture-name.json';\n",
            "webviews/src/clean.test.ts": "import { u } from './util';\nconsole.log(u);\n",
            "webviews/src/always.test.ts": "import { g } from './usesUntracked';\nconsole.log(g);\n",
            "webviews/src/reader.test.ts": "import { target } from './namedReader';\nconsole.log(target);\n",
            "webviews/package.json": '{"name":"webviews","scripts":{"dev":"echo ignored-script-file.json"},"exports":"./src/exported-entry.ts"}\n',
            "schemas/very-long-fixture-name.json": "{}\n",
            "schemas/ignored-script-file.json": "{}\n",
            "webviews/src/exported-entry.ts": "export const e = 1;\n",
        }
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            cache_file = Path(tmp) / "scan-v1.json"
            _make_git_repo(repo, files)
            with mock.patch.object(wa, "SCAN_CACHE", cache_file), mock.patch.object(
                wa, "GALLERY_EDGES", False
            ), mock.patch.dict(os.environ, {"CMUX_WEBVIEWS_AFFECTED_CACHE": "1"}, clear=False):
                sel = wa.Selector(repo)
                # Reverse BFS matches forward closure check
                self.assertEqual(sel.always, {"webviews/src/always.test.ts"})
                # Direct named_by picks reader.test.ts (ignores unreachable.ts safely)
                self.assertEqual(
                    sel.named_by("schemas/very-long-fixture-name.json"),
                    {"webviews/src/reader.test.ts"},
                )
                # select() returns reader.test.ts | always.test.ts
                selected, why = sel.select(["schemas/very-long-fixture-name.json"])
                self.assertEqual(why, "")
                self.assertEqual(selected, {"webviews/src/reader.test.ts", "webviews/src/always.test.ts"})
                # package.json scripts field is ignored under NARROW=True
                selected2, why2 = sel.select(["schemas/ignored-script-file.json"])
                self.assertEqual(why2, "")
                self.assertEqual(selected2, {"webviews/src/always.test.ts"})
                # package.json non-scripts resolution hit returns None (run everything)
                selected3, why3 = sel.select(["docs/exported-entry.ts"])
                self.assertIsNone(selected3)
                self.assertIn("resolution config", why3)

    def test_scan_cache_cold_warm_edit_corrupt_and_opt_out(self) -> None:
        files = {
            "webviews/src/a.ts": "export const a = 1;\n",
            "webviews/src/a.test.ts": "import { a } from './a';\nconsole.log(a);\n",
        }
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            cache_file = Path(tmp) / "scan-v1.json"
            _make_git_repo(repo, files)

            with mock.patch.object(wa, "SCAN_CACHE", cache_file), mock.patch.object(
                wa, "GALLERY_EDGES", False
            ), mock.patch.dict(os.environ, {"CMUX_WEBVIEWS_AFFECTED_CACHE": "1"}, clear=False):
                # Cold run scans both files and writes cache
                with mock.patch.object(
                    wa, "_default_untracked_outside_doc", wraps=wa._default_untracked_outside_doc
                ) as scan_spy:
                    sel1 = wa.Selector(repo)
                    self.assertEqual(scan_spy.call_count, 2)
                self.assertTrue(cache_file.is_file())

                # Warm run skips all regex scans (0 calls)
                with mock.patch.object(
                    wa, "_default_untracked_outside_doc", wraps=wa._default_untracked_outside_doc
                ) as scan_spy:
                    sel2 = wa.Selector(repo)
                    self.assertEqual(scan_spy.call_count, 0)
                self.assertEqual(sel1.always, sel2.always)
                self.assertEqual(sel1.imports, sel2.imports)

                # Editing 1 file only rescans that 1 file
                (repo / "webviews/src/a.ts").write_text("import fs from 'node:fs';\nexport const a = fs;\n", encoding="utf-8")
                with mock.patch.object(
                    wa, "_default_untracked_outside_doc", wraps=wa._default_untracked_outside_doc
                ) as scan_spy:
                    sel3 = wa.Selector(repo)
                    self.assertEqual(scan_spy.call_count, 1)
                self.assertEqual(sel3.always, {"webviews/src/a.test.ts"})

                # Corrupt cache fails closed and recovers
                cache_file.write_text("{corrupt", encoding="utf-8")
                with mock.patch.object(
                    wa, "_default_untracked_outside_doc", wraps=wa._default_untracked_outside_doc
                ) as scan_spy:
                    sel4 = wa.Selector(repo)
                    self.assertEqual(scan_spy.call_count, 2)
                self.assertEqual(sel4.always, {"webviews/src/a.test.ts"})

            # Opt-out bypasses disk cache
            with mock.patch.object(wa, "SCAN_CACHE", cache_file), mock.patch.object(
                wa, "GALLERY_EDGES", False
            ), mock.patch.dict(os.environ, {"CMUX_WEBVIEWS_AFFECTED_CACHE": "0"}, clear=False):
                with mock.patch.object(
                    wa, "_default_untracked_outside_doc", wraps=wa._default_untracked_outside_doc
                ) as scan_spy:
                    sel5 = wa.Selector(repo)
                    self.assertEqual(scan_spy.call_count, 2)
                self.assertEqual(sel5.always, {"webviews/src/a.test.ts"})


if __name__ == "__main__":
    unittest.main()
