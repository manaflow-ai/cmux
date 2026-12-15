#!/usr/bin/env python3
"""Regression coverage for Rust modules declared with a ``#[path]`` attribute."""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("reexport_visibility", ROOT / "scripts/cmux-next/reexport-visibility.py")
rv = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rv)


def crate(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    (root / "c" / "Cargo.toml").parent.mkdir(parents=True)
    (root / "c" / "Cargo.toml").write_text('[package]\nname = "c"\n')
    for rel, text in files.items():
        path = root / "c" / "src" / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    return root / "c" / "src"


class PathModuleLayout(unittest.TestCase):
    def test_path_module_layout_resolves(self):
        src = crate({
            "lib.rs": "mod hub;\n",
            "hub.rs": "mod model_probe;\n",
            "hub/model_probe.rs": "#[path = \"probe_early_options.rs\"]\n"
                                      "mod early_options;\npub(crate) use early_options::Item;\n",
            "hub/probe_early_options.rs": "pub(super) struct Item;\n",
        })
        found = rv.check(src / "hub/model_probe.rs")
        self.assertEqual(len(found), 1, found)
        self.assertIn("re-export of Item is visible in crate but Item is pub(super)", found[0])


if __name__ == "__main__":
    unittest.main()
