#!/usr/bin/env python3
"""Guard that scripts/measure/ Python files and inline heredocs using PEP 604 `X | Y`
type annotations declare `from __future__ import annotations` (macOS Python 3.9 safety),
and verify mac-screen-replay-nightly.py's shared nightly-dmg-cache reuse."""
from __future__ import annotations

import ast
import importlib.util
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
HEREDOC_RE = re.compile(r"python3\b[^\n]*<<'?([A-Za-z_][A-Za-z0-9_]*)'?[^\n]*\n(.*?)\n\1(?:\n|$)", re.S)


def _uses_pep604_annotation(tree: ast.AST) -> bool:
    for node in ast.walk(tree):
        anns = []
        if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if node.returns is not None:
                anns.append(node.returns)
            for arg in (*node.args.posonlyargs, *node.args.args, *node.args.kwonlyargs):
                if arg.annotation is not None:
                    anns.append(arg.annotation)
            if node.args.vararg and node.args.vararg.annotation:
                anns.append(node.args.vararg.annotation)
            if node.args.kwarg and node.args.kwarg.annotation:
                anns.append(node.args.kwarg.annotation)
        elif isinstance(node, ast.AnnAssign) and node.annotation is not None:
            anns.append(node.annotation)
        for ann in anns:
            for sub in ast.walk(ann):
                if isinstance(sub, ast.BinOp) and isinstance(sub.op, ast.BitOr):
                    return True
    return False


def _has_future_annotations(tree: ast.Module) -> bool:
    for node in tree.body:
        if isinstance(node, ast.ImportFrom) and node.module == "__future__":
            if any(a.name == "annotations" for a in node.names):
                return True
    return False


class MeasurePython39AndDmgCacheTest(unittest.TestCase):
    def test_measure_py_files_with_pep604_import_future_annotations(self) -> None:
        offenders = []
        for path in sorted(ROOT.rglob("*.py")):
            src = path.read_text(encoding="utf-8", errors="ignore")
            tree = ast.parse(src, filename=str(path))
            if _uses_pep604_annotation(tree) and not _has_future_annotations(tree):
                offenders.append(str(path.relative_to(ROOT.parent.parent)))
        self.assertEqual(offenders, [], f"Missing 'from __future__ import annotations': {offenders}")

    def test_measure_sh_heredocs_with_pep604_import_future_annotations(self) -> None:
        offenders = []
        for path in sorted(ROOT.rglob("*.sh")):
            txt = path.read_text(encoding="utf-8", errors="ignore")
            for idx, m in enumerate(HEREDOC_RE.finditer(txt), 1):
                body = m.group(2)
                try:
                    tree = ast.parse(body, filename=f"{path}#heredoc{idx}")
                except SyntaxError:
                    continue
                if _uses_pep604_annotation(tree) and not _has_future_annotations(tree):
                    offenders.append(f"{path.relative_to(ROOT.parent.parent)}#heredoc{idx}")
        self.assertEqual(offenders, [], f"Missing 'from __future__ import annotations' in heredoc: {offenders}")

    def test_mac_screen_replay_reuses_shared_dmg_cache_and_bounds_to_2(self) -> None:
        spec = importlib.util.spec_from_file_location("mac_screen_replay", ROOT / "mac-screen-replay-nightly.py")
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        calls: list[list[str]] = []

        def fake_run(argv, **_kw):
            calls.append(list(argv))
            out_idx = argv.index("-o") + 1
            Path(argv[out_idx]).write_bytes(b"dmg:" + argv[-1].encode())

        with tempfile.TemporaryDirectory() as td:
            shared = Path(td) / "shared"
            out = Path(td) / "out"
            out.mkdir()
            with mock.patch.dict(os.environ, {"CI_SHARED_CACHE_DIR": str(shared)}), \
                    mock.patch.object(mod, "run", side_effect=fake_run):
                u1 = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1001.dmg"
                u2 = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1002.dmg"
                u3 = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-1003.dmg"
                mod.download_cached_dmg(u1, out / "a.dmg")
                mod.download_cached_dmg(u1, out / "b.dmg")
                self.assertEqual(len(calls), 1, "second download of same DMG should hit cache")
                self.assertEqual((out / "b.dmg").read_bytes(), f"dmg:{u1}".encode())
                mod.download_cached_dmg(u2, out / "c.dmg")
                mod.download_cached_dmg(u3, out / "d.dmg")
                cached_dmgs = list((shared / "nightly-dmg-cache").glob("*.dmg"))
                self.assertEqual(len(cached_dmgs), 2)


    def test_accounts_post_update_and_look_motion_reuse_shared_dmg_cache(self) -> None:
        u1 = "https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-2001.dmg"
        with tempfile.TemporaryDirectory() as td:
            shared = Path(td) / "shared"
            out = Path(td) / "out"
            out.mkdir()

            # 1. accounts-nightly-launch.py (also used by crash-notice-nightly.py) seeds the shared cache.
            spec_a = importlib.util.spec_from_file_location("accounts_launch_cache", ROOT / "accounts-nightly-launch.py")
            mod_a = importlib.util.module_from_spec(spec_a)
            spec_a.loader.exec_module(mod_a)
            calls_a: list[list[str]] = []

            def fake_attempt(argv):
                calls_a.append(list(argv))
                Path(argv[argv.index("-o") + 1]).write_bytes(b"dmg-2001")

            with mock.patch.dict(os.environ, {"CI_SHARED_CACHE_DIR": str(shared)}, clear=False):
                mod_a.download(u1, out / "a1.dmg", attempt=fake_attempt)
                mod_a.download(u1, out / "a2.dmg", attempt=fake_attempt)
                self.assertEqual(len(calls_a), 1)
                self.assertEqual((out / "a2.dmg").read_bytes(), b"dmg-2001")

                # 2. post-update-hitches.py hits the exact same cached DMG with zero urlopen calls.
                spec_p = importlib.util.spec_from_file_location("post_update_cache", ROOT / "post-update-hitches.py")
                mod_p = importlib.util.module_from_spec(spec_p)
                spec_p.loader.exec_module(mod_p)
                with mock.patch.object(mod_p.urllib.request, "urlopen", side_effect=AssertionError("unexpected network")):
                    mod_p.download(u1, out / "p1.dmg")
                self.assertEqual((out / "p1.dmg").read_bytes(), b"dmg-2001")

                # 3. look_motion_record.py hits the exact same cached DMG with zero urlopen calls.
                spec_l = importlib.util.spec_from_file_location("look_motion_cache", ROOT / "look_motion_record.py")
                mod_l = importlib.util.module_from_spec(spec_l)
                spec_l.loader.exec_module(mod_l)
                with mock.patch.object(mod_l.urllib.request, "urlopen", side_effect=AssertionError("unexpected network")):
                    lm_out = out / "lm"
                    lm_out.mkdir()
                    dmg = mod_l.nightly_dmg(u1, lm_out)
                self.assertEqual(dmg.read_bytes(), b"dmg-2001")

            # 4. Non-versioned URLs bypass the cache (always invoke fetch directly).
            spec_c = importlib.util.spec_from_file_location("nightly_dmg_cache_t", ROOT / "nightly_dmg_cache.py")
            mod_c = importlib.util.module_from_spec(spec_c)
            spec_c.loader.exec_module(mod_c)
            bypass_calls = 0

            def fake_fetch(_u: str, target: Path) -> None:
                nonlocal bypass_calls
                bypass_calls += 1
                target.write_bytes(b"rolling")

            with mock.patch.dict(os.environ, {"CMUX_NIGHTLY_DMG_CACHE_DIR": str(Path(td) / "explicit")}, clear=False):
                mod_c.download_cached_dmg("https://example.invalid/latest.dmg", out / "r1.dmg", fetch=fake_fetch)
                mod_c.download_cached_dmg("https://example.invalid/latest.dmg", out / "r2.dmg", fetch=fake_fetch)
            self.assertEqual(bypass_calls, 2)


    def test_nightly_dmg_cache_supports_cmux_ci_cache_dir_and_shell_parity(self) -> None:
        spec = importlib.util.spec_from_file_location("nightly_dmg_cache_w13", ROOT / "nightly_dmg_cache.py")
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with mock.patch.dict(os.environ, {"CMUX_CI_CACHE_DIR": "/fleet/cmux-ci"}, clear=True):
            self.assertEqual(mod.resolve_cache_dir(), Path("/fleet/cmux-ci/nightly-dmg-cache"))
        with mock.patch.dict(os.environ, {"CMUX_CI_CACHE_DIR": "/fleet/cmux-ci", "CI_SHARED_CACHE_DIR": "/fleet/shared"}, clear=True):
            self.assertEqual(mod.resolve_cache_dir(), Path("/fleet/shared/nightly-dmg-cache"))
        with mock.patch.dict(os.environ, {"CMUX_NIGHTLY_DMG_CACHE_DIR": "/explicit/dmg", "CI_SHARED_CACHE_DIR": "/fleet/shared"}, clear=True):
            self.assertEqual(mod.resolve_cache_dir(), Path("/explicit/dmg"))


if __name__ == "__main__":
    unittest.main()
