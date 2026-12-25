#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/check-type-scale.py."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/check-type-scale.py"
SPEC = importlib.util.spec_from_file_location("check_type_scale", SCRIPT)
assert SPEC and SPEC.loader
ts = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = ts
SPEC.loader.exec_module(ts)


class TypeScaleTests(unittest.TestCase):
    def test_count_patterns_and_exemptions(self) -> None:
        sample = (
            ".a { font-size: 12px; }\n"
            ".b { font-size: var(--text-body); }\n"
            ".c { font: 600 13px/18px sans-serif; }\n"
            ".d { font: inherit; }\n"
            "const s = { fontSize: 14, fontSize2: '1.2em' };\n"
            '<div className="text-[11px] text-body" />\n'
        )
        found, lines = ts.count(sample)
        self.assertEqual(found, {"size": 4})
        self.assertEqual(lines, [1, 3, 5, 6])

    def test_parallel_fork_pool_and_symlink_dir_safety(self) -> None:
        self.assertIs(getattr(sys.modules.get(ts.__name__), "_scan_batch", None), ts._scan_batch)
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            src = root / "webviews/src"
            # Token file itself must be skipped.
            tok = src / "pages/shared/desktop.css"
            tok.parent.mkdir(parents=True)
            tok.write_text(":root { font-size: 13px; }\n", encoding="utf-8")
            # Symlink-to-directory named like a source file must not raise IsADirectoryError.
            target_dir = root / "external_dir"
            target_dir.mkdir()
            (target_dir / "nested.css").write_text(".x { font-size: 19px; }\n", encoding="utf-8")
            os.symlink(target_dir, src / "fake.css")
            # Create >= 260 files to trigger the fork-pool path.
            for idx in range(260):
                p = src / f"mod_{idx:03d}/comp_{idx:03d}.css"
                p.parent.mkdir(parents=True, exist_ok=True)
                if idx in (5, 140, 255):
                    p.write_text(f".k{idx} {{ font-size: 12px; }}\n", encoding="utf-8")
                else:
                    p.write_text(f".k{idx} {{ color: var(--fg); }}\n", encoding="utf-8")
            items = list(ts.sources(str(root)))
            par = sorted((r, c, ls) for r, c, ls in ts._scan_all(items) if c)
            ser = sorted((r, c, ls) for r, c, ls in ts._scan_batch(items) if c)
            self.assertEqual(par, ser)
            self.assertEqual(
                par,
                [
                    ("webviews/src/mod_005/comp_005.css", 1, [1]),
                    ("webviews/src/mod_140/comp_140.css", 1, [1]),
                    ("webviews/src/mod_255/comp_255.css", 1, [1]),
                ],
            )

    def test_update_baseline_initial_creation_and_refusal_on_growth(self) -> None:
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            css = root / "webviews/src/app.css"
            css.parent.mkdir(parents=True)
            css.write_text(".a { font-size: 12px; }\n", encoding="utf-8")
            baseline = root / "baseline.txt"
            r1 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--root", str(root), "--baseline", str(baseline), "--update-baseline"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn("baseline written (1 rows)", r1.stdout)
            self.assertTrue(baseline.exists())

            css.write_text(".a { font-size: 12px; }\n.b { font-size: 14px; }\n", encoding="utf-8")
            r2 = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--root", str(root), "--baseline", str(baseline), "--update-baseline"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r2.returncode, 1)
            self.assertIn("refusing to raise the baseline", r2.stderr)


if __name__ == "__main__":
    unittest.main()
