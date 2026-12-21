#!/usr/bin/env python3
"""Guard cross-channel kache/sccache key unification in cmux-tui/Cargo.toml."""
from pathlib import Path
import tomllib
import unittest

ROOT = Path(__file__).resolve().parents[1]
CARGO_TOML = ROOT / "cmux-tui/Cargo.toml"


class CargoProfileCacheUnificationTest(unittest.TestCase):
    def test_external_deps_unify_debuginfo_and_codegen_units_across_channels(self):
        data = tomllib.loads(CARGO_TOML.read_text(encoding="utf-8"))
        profiles = data["profile"]

        rel_ext = profiles["release"]["package"]["*"]
        self.assertIs(
            rel_ext.get("debug"),
            False,
            "[profile.release.package.\"*\"] must keep debug = false so external deps "
            "share kache/sccache keys between debug=none and line-tables-only channels",
        )

        dev_ext = profiles["dev"]["package"]["*"]
        self.assertIs(dev_ext.get("debug"), False)
        self.assertEqual(
            dev_ext.get("codegen-units"),
            16,
            "[profile.dev.package.\"*\"] must pin codegen-units = 16 so external deps "
            "share kache/sccache keys whether CARGO_INCREMENTAL is 0 or 1",
        )


if __name__ == "__main__":
    unittest.main()
