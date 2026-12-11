#!/usr/bin/env python3
# guard-inputs: tests/dev_nightly_parity_allowlist.json tests/allowlist_json.py cmux.next-dev.entitlements cmux.nightly.entitlements cmux.rc.entitlements cmux.release.entitlements cmux.xcodeproj/ scripts/ci/ scripts/cmux-next/ Packages/macOS/ Packages/Shared/ cmux-tui/
"""DEV vs NIGHTLY parity: every divergence between the channels is recorded with its reason.

Leo: "speaking of dev builds and stuff, i want to make sure it's at near enough full parity with the existing
nightly/release candidate stuff and there's no odd funky bugs with it. generally that's the case."

The allowlist is tests/dev_nightly_parity_allowlist.json (its "about" says what may go there). This fails on:
- an entitlement a channel's file has, lacks or sets differently from cmux.nightly.entitlements;
- a build setting the app target or the project sets differently in Debug and Release (cmux.xcodeproj);
- an Info.plist key the NIGHTLY identity rewrite touches, or a build setting the DEV compile overrides;
- a scripts/cmux-next script that branches on CONFIGURATION (it embeds something in one build mode only);
- growth of the Swift `#if DEBUG` and Rust `cfg(debug_assertions)` sites (a ratchet: code one channel never runs);
and on an allowlist row that no longer diverges, so the file stays the true list. Source only: no build, no Mac.
"""
from __future__ import annotations

import sys
import importlib.util
import os
import plistlib
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, os.path.dirname(str(ROOT / "tests" / "allowlist_json.py")))
import allowlist_json as _allowlist_json  # by name: one module object per file (tests/test_script_module_loads.py)
ALLOWLIST_PATH = ROOT / "tests" / "dev_nightly_parity_allowlist.json"
ALLOWLIST = _allowlist_json.load(ALLOWLIST_PATH)
HINT = f"record it with its reason in {ALLOWLIST_PATH.relative_to(ROOT)} (intended) or fix the divergence"
SOURCE_SUFFIX = {"swift": ".swift", "rust": ".rs"}
SKIP_DIRS = {".build", "target", "node_modules", ".git", "DerivedData", "build"}


def entitlements(name: str) -> dict:
    return plistlib.loads((ROOT / name).read_bytes())


def config_list(pbx: str, owner: str) -> dict[str, str]:
    m = re.search(r"/\* Build configuration list for %s \*/ = \{\s*isa = XCConfigurationList;\s*"
                  r"buildConfigurations = \((.*?)\);" % re.escape(owner), pbx, re.S)
    if not m:
        raise AssertionError(f"cmux.xcodeproj has no configuration list for {owner}")
    return {name: cid for cid, name in re.findall(r"(\w+) /\* (\w+) \*/", m.group(1))}


def build_settings(pbx: str, cid: str) -> dict[str, str]:
    m = re.search(r"\n\t\t%s /\* \w+ \*/ = \{\s*isa = XCBuildConfiguration;\s*buildSettings = \{(.*?)\n\t\t\t\};"
                  % re.escape(cid), pbx, re.S)
    if not m:
        raise AssertionError(f"cmux.xcodeproj has no XCBuildConfiguration {cid}")
    pairs = re.findall(r'\n\t\t\t\t("?[\w\[\]=*,. -]+"?) = (\((?:.|\n)*?\)|"(?:[^"\\]|\\.)*"|[^;\n]+);', m.group(1))
    return {k.strip('"'): re.sub(r"\s+", " ", v) for k, v in pairs}


def count_sites(roots: list[str], pattern: str, suffix: str) -> int:
    rx = re.compile(pattern)
    total = 0
    for root in roots:
        for dirpath, dirnames, filenames in os.walk(ROOT / root):
            dirnames[:] = [d for d in dirnames if d not in SKIP_DIRS]
            for name in filenames:
                if name.endswith(suffix):
                    with open(os.path.join(dirpath, name), encoding="utf-8", errors="ignore") as fh:
                        total += sum(1 for line in fh if rx.search(line))
    return total


class Parity(unittest.TestCase):
    def assert_recorded(self, what: str, actual: set[str], recorded: dict) -> None:
        missing = sorted(actual - set(recorded))
        stale = sorted(set(recorded) - actual)
        self.assertFalse(missing, f"{what}: new divergence {missing}; {HINT}")
        self.assertFalse(stale, f"{what}: {stale} no longer diverge; remove the rows")
        empty = sorted(k for k, reason in recorded.items() if not str(reason).strip())
        self.assertFalse(empty, f"{what}: rows {empty} have no reason")

    def test_entitlements_per_channel(self) -> None:
        cfg = ALLOWLIST["entitlements"]
        base = entitlements(cfg["base"])
        channel_files = sorted(p.name for p in ROOT.glob("cmux.*.entitlements") if p.name != cfg["base"])
        self.assertEqual(channel_files, sorted(cfg["files"]),
                         f"the channel entitlements files changed; list each in {ALLOWLIST_PATH.name} entitlements.files")
        for name, rows in cfg["files"].items():
            ent = entitlements(name)
            with self.subTest(file=name):
                self.assert_recorded(f"{name}: keys only in {cfg['base']}", set(base) - set(ent), rows["only_in_base"])
                self.assert_recorded(f"{name}: keys only in {name}", set(ent) - set(base), rows["only_in_file"])
                self.assert_recorded(f"{name}: values unlike {cfg['base']}",
                                     {k for k in set(ent) & set(base) if ent[k] != base[k]}, rows["value_differs"])

    def test_debug_vs_release_build_settings(self) -> None:
        pbx = (ROOT / "cmux.xcodeproj" / "project.pbxproj").read_text(encoding="utf-8")
        for section in ("app_target_debug_vs_release", "project_debug_vs_release"):
            cfg = ALLOWLIST[section]
            ids = config_list(pbx, cfg["target"])
            debug, release = build_settings(pbx, ids["Debug"]), build_settings(pbx, ids["Release"])
            differs = {k for k in set(debug) | set(release) if debug.get(k) != release.get(k)}
            with self.subTest(section=section):
                self.assert_recorded(f"{cfg['target']} Debug vs Release", differs, cfg["differs"])

    def test_nightly_identity_rewrite_keys(self) -> None:
        cfg = ALLOWLIST["nightly_identity_rewrite"]
        text = (ROOT / cfg["script"]).read_text(encoding="utf-8")
        keys = set(re.findall(r'pb "(?:Set|Add|Delete) :([\w:]+)', text))
        self.assertTrue(keys, f"{cfg['script']}: no PlistBuddy edits found; the parser no longer matches the script")
        self.assert_recorded(f"{cfg['script']} Info.plist edits", keys, cfg["keys"])

    def test_dev_compile_overrides(self) -> None:
        cfg = ALLOWLIST["dev_compile_overrides"]
        text = (ROOT / cfg["script"]).read_text(encoding="utf-8")
        keys = set(re.findall(r'xcode_args\+=\("([A-Z_]+)=', text))
        self.assertTrue(keys, f"{cfg['script']}: no build-setting overrides found; the parser no longer matches")
        self.assert_recorded(f"{cfg['script']} build-setting overrides", keys, cfg["keys"])

    def test_configuration_branches(self) -> None:
        cfg = ALLOWLIST["configuration_branches"]
        rx = re.compile(r"\$\{?CONFIGURATION\b")
        found = {str(p.relative_to(ROOT)) for p in (ROOT / cfg["dir"]).glob("*.sh")
                 if rx.search(p.read_text(encoding="utf-8", errors="ignore"))}
        self.assert_recorded(f"{cfg['dir']} scripts that branch on CONFIGURATION", found, cfg["scripts"])

    def test_debug_only_code_sites(self) -> None:
        for lang, suffix in SOURCE_SUFFIX.items():
            cfg = ALLOWLIST["debug_sites"][lang]
            count = count_sites(cfg["roots"], cfg["pattern"], suffix)
            with self.subTest(lang=lang):
                self.assertLessEqual(count, cfg["baseline"],
                                     f"{lang}: {count} build-mode-gated sites, baseline {cfg['baseline']}: a new site runs in "
                                     f"one channel only. Gate behaviour on a flag or the build identity instead, or raise "
                                     f"debug_sites.{lang}.baseline in {ALLOWLIST_PATH.name} and name what it gates in the PR")
                self.assertGreaterEqual(count, cfg["baseline"],
                                        f"{lang}: {count} sites, below the baseline {cfg['baseline']}: lower "
                                        f"debug_sites.{lang}.baseline to {count}")


if __name__ == "__main__":
    unittest.main()
