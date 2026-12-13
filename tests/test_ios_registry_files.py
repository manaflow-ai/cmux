#!/usr/bin/env python3
"""The iPhone app's registries list every entry declared beside them, exactly once.

Parallel lanes used to collide in a few shared files: every feature added its developer switch to one array in
DevSwitches.swift and its Settings rows to SettingsScreen.swift. Now each entry is its own file
(`DevSwitches/DevSwitch+<Name>.swift`, `FeatureRows/SettingsFeatureRows+<Name>.swift`) and a catalog file lists
them one per line, merged by the insertions driver so two appended lines both stay. This checks what a merge or a
forgotten line could break: a declaration missing from its catalog (the switch or row never shows), an entry
listed twice (two lanes appended the same line), and the driver attribute itself.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
KIT = ROOT / "cmux-next-ios/CmuxMobileKit/Sources"
SWITCHES = KIT / "CmuxMobileModel/DevSwitches"
ROWS = KIT / "CmuxMobileSettings/FeatureRows"


def catalog_entries(path: Path, type_name: str) -> list[str]:
    text = path.read_text()
    opener = f"static let catalog: [{type_name}] = ["
    start = text.index(opener) + len(opener)
    return re.findall(r"^\s*\.(\w+),\s*$", text[start:text.index("]", start)], re.M)


def declarations(folder: Path, type_name: str, catalog: Path) -> dict[str, Path]:
    found: dict[str, Path] = {}
    for path in sorted(folder.glob("*.swift")):
        if path == catalog:
            continue
        for name in re.findall(rf"^\s*(?:public\s+)?static let (\w+)\s*(?::\s*{type_name}\s*)?=", path.read_text(), re.M):
            found[name] = path
    return found


class RegistryFilesTests(unittest.TestCase):
    def check(self, folder: Path, type_name: str, catalog_name: str) -> None:
        catalog = folder / catalog_name
        listed = catalog_entries(catalog, type_name)
        declared = declarations(folder, type_name, catalog)
        self.assertTrue(listed, f"{catalog.relative_to(ROOT)} lists nothing")
        twice = sorted({n for n in listed if listed.count(n) > 1})
        self.assertEqual(twice, [], f"listed more than once in {catalog.name}")
        self.assertEqual(sorted(set(declared) - set(listed)), [], f"declared beside {catalog.name} but not listed in it")
        self.assertEqual(sorted(set(listed) - set(declared)), [], f"listed in {catalog.name} but declared in no file beside it")

    def test_every_dev_switch_is_in_the_catalog_once(self) -> None:
        self.check(SWITCHES, "DevSwitch", "DevSwitchCatalog.swift")
        names = re.findall(r'DevSwitch\(\s*"([^"]+)"', "".join(p.read_text() for p in SWITCHES.glob("*.swift")))
        self.assertEqual(len(names), len(set(names)), "a switch name is declared twice")

    def test_every_settings_feature_row_is_in_the_catalog_once(self) -> None:
        self.check(ROWS, "SettingsFeatureRows", "SettingsFeatureRowCatalog.swift")
        ids = re.findall(r'SettingsFeatureRows\(id:\s*"([^"]+)"', "".join(p.read_text() for p in ROWS.glob("*.swift")))
        self.assertEqual(len(ids), len(set(ids)), "a feature row id is declared twice")

    def test_the_catalogs_merge_with_the_insertions_driver(self) -> None:
        for path in (SWITCHES / "DevSwitchCatalog.swift", ROWS / "SettingsFeatureRowCatalog.swift"):
            out = subprocess.run(["git", "-C", str(ROOT), "check-attr", "merge", "--", str(path.relative_to(ROOT))],
                                 capture_output=True, text=True, check=True).stdout
            self.assertTrue(out.strip().endswith("merge: cmux-insertions-v1"), out)

    def test_the_catalog_reader_finds_entries_after_the_type_annotation(self) -> None:
        sample = "static let catalog: [DevSwitch] = [\n    .a,\n    .b,\n]\n"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "Catalog.swift"
            path.write_text(sample)
            self.assertEqual(catalog_entries(path, "DevSwitch"), ["a", "b"])

if __name__ == "__main__":
    unittest.main()
