#!/usr/bin/env python3
"""Parity and regression tests for scripts/live-code Wave 1 optimizations."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parents[1] / "scripts/live-code"


def _load(rel: str, name: str):
    spec = importlib.util.spec_from_file_location(name, str(HERE / rel))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


live_mode = _load("live-mode.py", "live_mode_w1")
patch_mod = _load("patch.py", "patch_w1")
patch_res = _load("patch-resources.py", "patch_res_w1")
yield_signer = _load("yield-signer.py", "yield_signer_w1")
why_unexported = _load("lib/why_unexported.py", "why_unexported_w1")
relink = _load("lib/relink.py", "relink_w1")
carry_commands = _load("lib/carry_commands.py", "carry_commands_w1")


class LiveCodeWave1Tests(unittest.TestCase):
    def test_slug_and_changed_sources_edge_cases(self):
        for raw, expected in [
            ("My--Feature  #123", "my-feature-123"),
            ("---Alpha___Beta---", "alpha-beta"),
            ("simple", "simple"),
            ("", ""),
        ]:
            self.assertEqual(live_mode.slug(raw), expected)

        base = {
            f"{live_mode.SOURCES}/CmuxNextApp/A.swift": (10, "aaa"),
            f"{live_mode.SOURCES}/CmuxNextApp/Del.swift": (10, "ddd"),
            f"{live_mode.SOURCES}/Other/B.swift": (10, "bbb"),
        }
        cur = {
            f"{live_mode.SOURCES}/CmuxNextApp/A.swift": (20, "aaa2"),
            f"{live_mode.SOURCES}/CmuxNextApp/New.swift": (20, "nnn"),
            f"{live_mode.SOURCES}/Other/B.swift": (20, "bbb2"),
        }
        patchable, waiting = live_mode.changed_sources(base, cur)
        self.assertEqual(patchable, [f"{live_mode.SOURCES}/CmuxNextApp/A.swift"])
        self.assertEqual(
            waiting,
            sorted([
                f"{live_mode.SOURCES}/CmuxNextApp/Del.swift",
                f"{live_mode.SOURCES}/CmuxNextApp/New.swift",
                f"{live_mode.SOURCES}/Other/B.swift",
            ]),
        )

    def test_swift_sources_cold_and_warm_raw_fd(self):
        with tempfile.TemporaryDirectory(prefix="lc-w1-src.") as td:
            tree = Path(td)
            app = tree / live_mode.SOURCES / "CmuxNextApp"
            app.mkdir(parents=True)
            a = app / "A.swift"
            b = app / "B.swift"
            a.write_text("struct A {}\n")
            b.write_text("struct B {}\n")
            (app / "ignore.txt").write_text("noop\n")

            cold = live_mode.swift_sources(tree)
            self.assertEqual(len(cold), 2)
            rel_a = f"{live_mode.SOURCES}/CmuxNextApp/A.swift"
            stale = {rel_a: (cold[rel_a][0], "cached-sha")}
            warm = live_mode.swift_sources(tree, stale)
            self.assertEqual(warm[rel_a][1], "cached-sha")
            self.assertEqual(
                warm[f"{live_mode.SOURCES}/CmuxNextApp/B.swift"],
                cold[f"{live_mode.SOURCES}/CmuxNextApp/B.swift"],
            )

    def test_mmap_log_scanners_empty_cr_and_consecutive_blocks(self):
        with tempfile.TemporaryDirectory(prefix="lc-w1-log.") as td:
            root = Path(td)
            empty = root / "empty.log"
            empty.write_bytes(b"")
            self.assertEqual(patch_mod.scan_commands(str(empty), "CmuxNextApp"), (None, None))
            self.assertIsNone(relink.find_link(str(empty), "/tmp/cmux"))
            self.assertEqual(carry_commands.commands(str(empty), re.compile(r"-module-name (\S+) ")), {})

            cr_log = root / "cr.log"
            cr_log.write_bytes(
                b"progress 10%\r    /tc/usr/bin/swift-frontend -frontend -c -filelist /b/A.list "
                b"-module-name CmuxNextApp -Onone -enable-testing -o /b/A.o\n"
            )
            fe, fl = patch_mod.scan_commands(str(cr_log), "CmuxNextApp")
            self.assertIsNotNone(fe)
            self.assertEqual(fl, "/b/A.list")

            into = root / "merged.log"
            live_mode.merge_log(type("A", (), {"into": str(into), "log": str(cr_log)})())
            self.assertIn("-module-name CmuxNextApp", into.read_text())

            exe = root / "cmux DEV.app/Contents/MacOS/cmux DEV"
            exe.parent.mkdir(parents=True)
            exe.write_bytes(b"")
            ld_log = root / "ld.log"
            esc = str(exe).replace(" ", "\\ ")
            ld_log.write_text(
                f"Ld /tmp/first normal\n    cd /tmp\n    /usr/bin/clang -o /tmp/first\n\n"
                f"Ld {esc} normal\n    cd {root}\n    /usr/bin/clang -Xlinker -reproducible -o {esc}\n"
            )
            found = relink.find_link(str(ld_log), str(exe))
            self.assertIsNotNone(found)
            self.assertTrue(found[2])
            self.assertEqual(found[1][-1], str(exe))

    def test_patches_tail_scan_crlf_and_edge_lines(self):
        with tempfile.TemporaryDirectory(prefix="lc-w1-patches.") as td:
            home = Path(td)
            log = home / "Library/Caches/cmux-next/live-code/live-code.log"
            log.parent.mkdir(parents=True)
            log.write_bytes(
                b"applied old.dylib\n"
                b"live code: watching /tmp/live\r\n"
                b"2026 applied p1.dylib\r\n"
                b"applied p2.dylib\n"
                b"rolled back p2.dylib\n"
                b"p3.dylib refused: layout\n"
            )
            self.assertEqual(live_mode.patches(home), {"applied": 1, "refused": 1})

    def test_sidecar_record_and_why_unexported_raw_fd(self):
        with tempfile.TemporaryDirectory(prefix="lc-w1-git.") as td:
            root = Path(td)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "t@t"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "t"], check=True)
            f = root / "A.swift"
            f.write_text("struct A {}\n")
            subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)
            rec_clean = patch_mod.sidecar_record([str(f)])
            self.assertFalse(rec_clean["commit"].endswith("+dirty"))
            self.assertEqual(rec_clean["files"], ["A.swift"])
            f.write_text("struct A { let x = 1 }\n")
            rec_dirty = patch_mod.sidecar_record([str(f)])
            self.assertTrue(rec_dirty["commit"].endswith("+dirty"))

            bc = root / "bc.o"
            obj = root / "obj.o"
            bc.write_bytes(b"BC\xc0\xde1234")
            obj.write_bytes(b"\xcf\xfa\xed\xfe1234")
            self.assertEqual(why_unexported.kind(str(bc)), "bitcode")
            self.assertEqual(why_unexported.kind(str(obj)), "object")
            self.assertEqual(why_unexported.kind(str(root / "missing.o")), "unreadable")
            self.assertEqual(why_unexported.swift_module("_$s11CmuxNextApp4mainyyF"), "CmuxNextApp")
            self.assertEqual(why_unexported.swift_module("$s8Settings4loadyyF"), "Settings")
            self.assertIsNone(why_unexported.swift_module("_objc_msgSend"))
            self.assertIsNone(why_unexported.swift_module("_$s99Short"))

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                why_unexported.symbols([
                    "00000001 t _$s11CmuxNextApp1ayyF",
                    "00000002 T $s8Settings1byyF",
                    "00000003 U _puts",
                ])
            self.assertIn(
                "3 symbols, 1 local, 2 Swift; Swift modules by count: CmuxNextApp 1, Settings 1",
                buf.getvalue(),
            )

    def test_patch_resources_single_hash_idempotent(self):
        with tempfile.TemporaryDirectory(prefix="lc-w1-res.") as td:
            root = Path(td)
            app = root / "cmux DEV.app"
            res = app / "Contents/Resources/CmuxNext_CmuxNextBrowser.bundle/Contents/Resources"
            res.mkdir(parents=True)
            (res / "a.js").write_text("old")
            src = root / "tree/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/a.js"
            src.parent.mkdir(parents=True)
            src.write_text("new")
            state = root / "state"
            args = type("A", (), {
                "app": str(app), "tree": str(root / "tree"), "state": str(state),
                "allow_sealed": False, "json": True,
                "files": ["Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/Resources/a.js"],
            })()
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                self.assertEqual(patch_res.cmd_apply(args), 0)
            first = json.loads(buf.getvalue())
            self.assertFalse(first["applied"][0]["unchanged"])

            buf2 = io.StringIO()
            with contextlib.redirect_stdout(buf2):
                self.assertEqual(patch_res.cmd_apply(args), 0)
            second = json.loads(buf2.getvalue())
            self.assertTrue(second["applied"][0]["unchanged"])

    def test_yield_signer_parallel_early_exit(self):
        runs_json = json.dumps({"workflow_runs": [{"id": i, "status": "in_progress"} for i in range(1, 5)]})

        def fake_co(cmd, **kwargs):
            if "workflows/nightly.yml/runs" in cmd[2]:
                return runs_json
            if "/runs/2/" in cmd[2]:
                return json.dumps({"jobs": [{"name": "pick-nightly-next-signer", "status": "in_progress"}]})
            return json.dumps({"jobs": [{"name": "unrelated", "status": "in_progress"}]})

        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "0"}), \
             mock.patch.object(subprocess, "check_output", fake_co):
            self.assertTrue(yield_signer.primary_pressure())


if __name__ == "__main__":
    unittest.main()
