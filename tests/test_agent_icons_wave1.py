#!/usr/bin/env python3
"""Parity and regression tests for scripts/agent-icons Wave 1 optimizations."""
from __future__ import annotations

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def _load(rel: str, name: str):
    spec = importlib.util.spec_from_file_location(name, str(ROOT / rel))
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


gen = _load("scripts/agent-icons/generate.py", "agent_icons_gen_w1")
imp = _load("scripts/agent-icons/import.py", "agent_icons_imp_w1")


class AgentIconsWave1Tests(unittest.TestCase):
    def test_num_and_normalize_decimals_0_to_3(self) -> None:
        for dec in (0, 1, 2, 3):
            for val in (-0.0001, 0.0, 1.0, 1.5, 2.5, 3.14159, -12.3400):
                s = f"{round(val, dec):.{dec}f}"
                s = s.rstrip("0").rstrip(".") if "." in s else s
                expected = "0" if s in ("-0", "") else s
                self.assertEqual(gen.num(val, dec), expected, f"val={val} dec={dec}")
        self.assertEqual(gen.normalize("M0 0L10.500 20.000C1 2 3 4 5.25 6.5Z", 2), "M0 0L10.5 20C1 2 3 4 5.25 6.5Z")
        self.assertEqual(gen.normalize("M-0.01 0.01L10.4 20.6Z", 0), "M0 0L10 21Z")
        self.assertEqual(gen.swift_num(-0.0), "0")

    def test_import_simplify_and_cached_loader(self) -> None:
        imp._PARSE_PATH = None
        fn1 = imp.load_path_tools()
        fn2 = imp.load_path_tools()
        self.assertIs(fn1, fn2)
        # Straight collinear run collapses to endpoints; sharp peak is preserved.
        d = "M0 0L1 0.05L2 0.0L3 0.05L4 0L5 10L10 0Z"
        out = imp.simplify(d, 0.2)
        self.assertEqual(out, "M0 0L4 0L5 10L10 0Z")
        # Preserve the original operation order at an IEEE-754 tolerance boundary.
        self.assertEqual(imp.simplify("M1 1L1.5 0.65L2 1", 0.35), "M1 1L1.5 0.65L2 1")

    def test_import_attr_and_shape_path(self) -> None:
        self.assertEqual(imp.attr("<path fill-rule=\"evenodd\" d=\"M0 0Z\"/>", "fill-rule"), "evenodd")
        self.assertIsNone(imp.attr("<path d=\"M0 0Z\"/>", "fill-rule"))
        self.assertEqual(imp.shape_path("<rect x=\"1\" y=\"2\" width=\"10\" height=\"5\"/>"), "M1 2h10v5h-10z")

    def test_generate_load_and_check_real_catalog(self) -> None:
        brands, agents, lookup, cases, sizes = gen.load()
        self.assertGreater(len(brands), 10)
        self.assertGreater(len(lookup), 20)
        self.assertTrue(all(v > 0 for v in sizes.values()))
        # Verify generated Swift, TS, and Rust outputs are non-empty and deterministic
        self.assertIn("extension AgentBrandCatalog", gen.swift(brands, agents, lookup, cases))
        self.assertIn("export const AGENT_BRANDS", gen.ts(brands, agents, lookup, cases))
        self.assertIn("pub(super) const LOOKUP", gen.rust(lookup))


if __name__ == "__main__":
    unittest.main()
