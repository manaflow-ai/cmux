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
- a Swift `#if DEBUG` or Rust `cfg(debug_assertions)` site (code one channel never runs) not recorded with its
  reason on its gate line, beyond the legacy count (scripts/cmux-next/dev_nightly_sites.py says how sites are recorded);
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
sys.path.insert(0, os.path.dirname(str(ROOT / "scripts" / "cmux-next" / "dev_nightly_sites.py")))
import dev_nightly_sites  # noqa: E402
ALLOWLIST_PATH = ROOT / "tests" / "dev_nightly_parity_allowlist.json"
ALLOWLIST = _allowlist_json.load(ALLOWLIST_PATH)
HINT = f"record it with its reason in {ALLOWLIST_PATH.relative_to(ROOT)} (intended) or fix the divergence"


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
        cfg = ALLOWLIST["debug_sites"]
        for lang in dev_nightly_sites.SUFFIX:
            count, empty = dev_nightly_sites.tree_scan(ROOT, cfg, lang)
            with self.subTest(lang=lang):
                self.assertFalse(empty, f"{lang}: `dev-nightly:` markers with no reason: {empty}")
                self.assertLessEqual(count, cfg[lang]["baseline"],
                                     f"{lang}: {count} unmarked build-mode-gated sites, legacy baseline "
                                     f"{cfg[lang]['baseline']}: a new site runs in one channel only. Gate behaviour on "
                                     f"a flag or the build identity instead, or add `// dev-nightly: <reason>` to its "
                                     f"gate line (`python3 scripts/cmux-next/dev_nightly_sites.py --root . --base "
                                     f"origin/feat-cmux-next FILE...` names the line)")
                self.assertGreaterEqual(count, cfg[lang]["baseline"],
                                        f"{lang}: {count} unmarked sites, below the legacy baseline "
                                        f"{cfg[lang]['baseline']}: lower debug_sites.{lang}.baseline to {count}")


class ChangeCheck(unittest.TestCase):
    """dev_nightly_sites.check_change, the per-pull-request check agent-preflight runs, on a scratch repo."""

    def setUp(self) -> None:
        import json
        import subprocess
        import tempfile
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.json, self.subprocess = json, subprocess
        self.git("init", "-q")
        self.write_allowlist(10, 5)
        self.write("Packages/macOS/A.swift", "#if DEBUG\nlet a = 1\n#endif\n")
        self.write("cmux-tui/src/a.rs", "#[cfg(debug_assertions)]\nfn a() {}\n")
        self.base = self.commit()

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def git(self, *args: str) -> str:
        return self.subprocess.run(["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@t",
                                    *args], check=True, capture_output=True, text=True).stdout.strip()

    def write(self, rel: str, text: str) -> None:
        (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
        (self.root / rel).write_text(text, encoding="utf-8")

    def write_allowlist(self, swift: int, rust: int) -> None:
        sites = {k: dict(v) for k, v in ALLOWLIST["debug_sites"].items() if k in dev_nightly_sites.SUFFIX}
        sites["swift"]["baseline"], sites["rust"]["baseline"] = swift, rust
        self.write(dev_nightly_sites.ALLOWLIST, self.json.dumps({"debug_sites": sites}))

    def commit(self) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "c")
        return self.git("rev-parse", "HEAD")

    def check(self, *files: str) -> list[str]:
        return dev_nightly_sites.check_change(self.root, self.base, list(files))

    def test_unmarked_new_site_fails_naming_the_line(self) -> None:
        self.write("Packages/macOS/A.swift", "#if DEBUG\nlet a = 1\n#endif\n#if DEBUG\nlet b = 1\n#endif\n")
        problems = self.check("Packages/macOS/A.swift")
        self.assertTrue(any(p.startswith("Packages/macOS/A.swift:4:") for p in problems), problems)

    def test_marked_new_site_passes_without_a_baseline_change(self) -> None:
        self.write("Packages/macOS/A.swift", "#if DEBUG\nlet a = 1\n#endif\n"
                                             "#if DEBUG // dev-nightly: debug tooling\nlet b = 1\n#endif\n")
        self.write("cmux-tui/src/b.rs", "#[cfg(debug_assertions)] // dev-nightly: test keyring seam\nfn b() {}\n")
        self.assertEqual(self.check("Packages/macOS/A.swift", "cmux-tui/src/b.rs"), [])

    def test_marker_without_reason_fails(self) -> None:
        self.write("cmux-tui/src/b.rs", "#[cfg(debug_assertions)] // dev-nightly:\nfn b() {}\n")
        self.assertTrue(self.check("cmux-tui/src/b.rs"))

    def test_raising_the_baseline_fails(self) -> None:
        self.write("cmux-tui/src/b.rs", "#[cfg(debug_assertions)]\nfn b() {}\n")
        self.write_allowlist(10, 6)
        self.assertTrue(self.check("cmux-tui/src/b.rs", dev_nightly_sites.ALLOWLIST))

    def test_removed_site_needs_the_baseline_lowered(self) -> None:
        self.write("cmux-tui/src/a.rs", "fn a() {}\n")
        self.assertTrue(self.check("cmux-tui/src/a.rs"))
        self.write_allowlist(10, 4)
        self.assertEqual(self.check("cmux-tui/src/a.rs", dev_nightly_sites.ALLOWLIST), [])

    def test_test_sources_are_not_counted(self) -> None:
        self.write("Packages/macOS/FooTests/T.swift", "#if DEBUG\n#endif\n")
        self.write("cmux-tui/crates/x/tests/t.rs", "#[cfg(debug_assertions)]\nfn t() {}\n")
        self.assertEqual(self.check("Packages/macOS/FooTests/T.swift", "cmux-tui/crates/x/tests/t.rs"), [])


if __name__ == "__main__":
    unittest.main()
