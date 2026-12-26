#!/usr/bin/env python3
"""The ios-kit steps (ci/steps.toml ios-kit, ios-kit-macos) ignore a routed Rust crate's tests/, benches/ and examples/
sources: the FFI's release build never compiles them. This fails when a routed crate's library or build script reaches
one (#[path], include!, include_str!, include_bytes!), which would make the ignore hide a real input.

    python3 tests/test_ios_kit_rust_test_sources.py
"""

from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402
import ios_app_package_paths as pkg_paths  # noqa: E402
import ios_fast_verdict as fv  # noqa: E402

REACH = re.compile(r"""(#\[path\s*=|include(?:_str|_bytes)?!\s*\()[^\n]*\b(tests|benches|examples)/""")


def routed_crates(step: ci_steps.Step) -> list[Path]:
    crates = []
    for parent in ("cmux-tui/crates", "cmux-tui/vendor", "cmux-next-ios/rust/crates"):
        base = ROOT / parent
        if not base.is_dir():
            continue
        for crate in sorted(p for p in base.iterdir() if (p / "Cargo.toml").is_file()):
            if fv.routes_ios(step, f"{parent}/{crate.name}/src/lib.rs"):
                crates.append(crate)
    return crates


class RustTestSources(unittest.TestCase):
    def test_library_never_reaches_test_sources(self) -> None:
        table = ci_steps.load()
        hits = []
        for name in ("ios-kit", "ios-kit-macos"):
            crates = routed_crates(table.steps[name])
            self.assertTrue(crates, name)
            for crate in crates:
                files = [crate / "build.rs"] if (crate / "build.rs").is_file() else []
                files += [f for f in (crate / "src").rglob("*.rs") if not f.name.endswith("tests.rs")]
                for f in files:
                    for line in f.read_text(errors="replace").splitlines():
                        if REACH.search(line) and "fixtures/" not in line:
                            hits.append(f"{f.relative_to(ROOT)}: {line.strip()}")
        self.assertEqual(hits, [], "a routed crate's library reads a tests/, benches/ or examples/ source; "
                                   "drop that ignore from ci/steps.toml's ios-kit steps")

    def test_test_sources_skip_and_inputs_stay(self) -> None:
        table = ci_steps.load()
        for name in ("ios-kit", "ios-kit-macos"):
            step = table.steps[name]
            for path in ("cmux-next-ios/rust/crates/cmux-mobile-link/tests/roaming.rs",
                         "cmux-next-ios/rust/crates/cmux-mobile-link/benches/x.rs",
                         "cmux-tui/crates/cmux-window-rules/tests/rules.rs",
                         "cmux-tui/crates/cmux-window-rules/examples/demo/main.rs",
                         # Cargo reads only the building workspace's lock (cmux-next-ios/rust): cmux-tui's is no
                         # input (scripts/ci/ios_app_package_paths.py rust_inputs, which --check holds exact).
                         "cmux-tui/Cargo.lock"):
                self.assertFalse(fv.routes_ios(step, path), (name, path))
            for path in ("cmux-next-ios/rust/crates/cmux-mobile-link-ffi/tests/fixtures/connection_contract.json",
                         "cmux-next-ios/rust/crates/cmux-mobile-link/src/lib.rs",
                         "cmux-next-ios/rust/crates/cmux-mobile-link/Cargo.toml",
                         "cmux-tui/crates/cmux-window-rules/src/lib.rs",
                         "cmux-tui/Cargo.toml",
                         "cmux-next-ios/rust/Cargo.lock",
                         "cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLinkTests/X.swift"):
                self.assertTrue(fv.routes_ios(step, path), (name, path))

    def test_ios_kit_and_macos_inputs_cover_swift_rust_and_helper_closures(self) -> None:
        """Both ios-kit and ios-kit-macos must cover the full Swift package, Rust FFI Cargo, and helper script closures."""
        table = ci_steps.load()
        want_swift = {f"{pkg}/**" for pkg in pkg_paths.app_packages(ROOT)}
        packages, roots = pkg_paths.ffi_closure(ROOT)
        want_rust = set(pkg_paths.rust_inputs(packages, roots))
        shared_helpers = {
            "scripts/ci/ios-sim-runtime-pin.txt",
            "scripts/ci/deadline_http.py",
        }
        per_step_helpers = {
            "ios-kit": {"scripts/ci/github_refusal.py"},
            "ios-kit-macos": {"scripts/ci/hung_test_watchdog.py"},
        }
        for name in ("ios-kit", "ios-kit-macos"):
            raw = list(table.steps[name].inputs)
            self.assertEqual(len(raw), len(set(raw)), f"{name} has duplicate inputs")
            have = set(raw)
            self.assertEqual(sorted(want_swift - have), [], f"{name} misses Swift package inputs")
            self.assertEqual(sorted(want_rust - have), [], f"{name} misses Rust FFI closure inputs")
            self.assertEqual(
                sorted((shared_helpers | per_step_helpers[name]) - have),
                [],
                f"{name} misses transitive helper/pin inputs",
            )



    def test_src_unit_test_modules_are_cfg_test_gated(self) -> None:
        """Every `mod *test*;` declaration in a routed crate must be gated by #[cfg(test)] (or #[cfg(all(test, ...))]),
        so ignoring src/**/*_tests.rs, src/**/*_test.rs and src/**/tests.rs never hides a compiled library input."""
        table = ci_steps.load()
        mod_re = re.compile(r"^\s*(?:pub(?:\([^)]*\))?\s+)?mod\s+([A-Za-z0-9_]*tests?)\s*;")
        unguarded = []
        for crate in routed_crates(table.steps["ios-kit"]):
            src_dir = crate / "src"
            if not src_dir.is_dir():
                continue
            for f in sorted(src_dir.rglob("*.rs")):
                lines = f.read_text(errors="replace").splitlines()
                for idx, line in enumerate(lines):
                    if not mod_re.match(line):
                        continue
                    # Look up to 10 preceding lines for #[cfg(test)] / #[cfg(all(test, ...))].
                    ctx = "\n".join(lines[max(0, idx - 10):idx])
                    if not re.search(r"#\[cfg\([^\]]*\btest\b", ctx):
                        unguarded.append(f"{f.relative_to(ROOT)}:{idx + 1}: {line.strip()}")
        self.assertEqual(unguarded, [], "a routed crate declares a *test* module outside #[cfg(test)]; "
                                        "gate it with #[cfg(test)] or drop the src/*test*.rs ignore from ci/steps.toml")

    def test_ignored_desktop_cmux_rd_modules_are_not_used_by_ios(self) -> None:
        """Guard the desktop-only cmux-rd-{core,ffi,proto} ignores in ci/steps.toml:
        1) cmux-next-ios/rust never enables cmux-rd-core's `app` feature, and mac_screen/rd_devices/rd_hub stay gated on it;
        2) cmux-mobile-link, cmux-mobile-link-ffi and cmux-rd-ffi/{receiver,session,input}.rs never import the ignored
           desktop C ABI / UI / host modules."""
        # 1. cmux-rd-core app-feature modules stay behind #[cfg(feature = "app")].
        rd_core_lib = (ROOT / "cmux-tui/crates/cmux-rd-core/src/lib.rs").read_text(errors="replace").splitlines()
        for mod_name in ("mac_screen", "rd_devices", "rd_hub"):
            idx = next((i for i, l in enumerate(rd_core_lib) if re.match(rf"^\s*pub\s+mod\s+{mod_name}\s*;", l)), None)
            self.assertIsNotNone(idx, f"cmux-rd-core/src/lib.rs missing pub mod {mod_name}")
            ctx = "\n".join(rd_core_lib[max(0, idx - 3):idx])
            self.assertIn('feature = "app"', ctx, f"cmux-rd-core::{mod_name} must stay #[cfg(feature = \"app\")]")
        for cargo in (ROOT / "cmux-next-ios/rust").rglob("Cargo.toml"):
            content = cargo.read_text(errors="replace")
            for line in content.splitlines():
                if "cmux-rd-core" in line:
                    self.assertNotIn('"app"', line, f"{cargo.relative_to(ROOT)} enables cmux-rd-core app feature")

        # 2. No code reference to the ignored desktop modules in iOS link crates or the shared receiver/session/input core.
        desktop_import = re.compile(
            r"\b(?:cmux_rd_ffi::(?:bulk_ffi|clipboard_ffi|h264|input_ffi|line_reader_ffi|mp4|rb_client_ffi|"
            r"record|record_ffi|session_ffi|ui|upstream_ffi|view|view_ffi)|"
            r"cmux_rd_proto::(?:app_line|app_pane|clipboard|rd_doc)|"
            r"cmux_rd_core::(?:mac_screen|rd_devices|rd_hub))\b"
        )
        scan_files = list((ROOT / "cmux-next-ios/rust/crates/cmux-mobile-link/src").rglob("*.rs"))
        scan_files += list((ROOT / "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/src").rglob("*.rs"))
        scan_files += [ROOT / f"cmux-tui/crates/cmux-rd-ffi/src/{n}" for n in ("receiver.rs", "session.rs", "input.rs")]
        hits = []
        for f in scan_files:
            for lineno, line in enumerate(f.read_text(errors="replace").splitlines(), 1):
                if line.lstrip().startswith("//"):
                    continue
                if desktop_import.search(line):
                    hits.append(f"{f.relative_to(ROOT)}:{lineno}: {line.strip()}")
        self.assertEqual(hits, [], "iOS Rust code now imports an ignored desktop cmux-rd module; drop that ignore from ci/steps.toml")

    def test_desktop_app_pane_and_unit_test_paths_skip_while_ios_and_shared_protocol_route(self) -> None:
        table = ci_steps.load()
        for name in ("ios-kit", "ios-kit-macos"):
            step = table.steps[name]
            for path in (
                # PR #83870 desktop rd files & unit tests
                "cmux-tui/crates/cmux-rd-core/src/mac_screen/rd_host.rs",
                "cmux-tui/crates/cmux-rd-core/src/mac_screen/rd_host_tests.rs",
                "cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h",
                "cmux-tui/crates/cmux-rd-ffi/src/line_reader_ffi.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/line_reader_tests.rs",
                "cmux-tui/crates/cmux-rd-proto/src/clipboard_tests.rs",
                "cmux-tui/crates/cmux-rd-proto/src/rd_doc.rs",
                "cmux-tui/crates/cmux-rd-proto/src/rd_doc_tests.rs",
                # PR #84084 desktop UI reducers & app_pane module
                "cmux-tui/crates/cmux-rd-ffi/src/ui/app_pane.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/ui/app_pane_tests.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/ui/mod.rs",
                "cmux-tui/crates/cmux-rd-proto/src/app_pane.rs",
                "cmux-tui/crates/cmux-rd-proto/src/app_pane_tests.rs",
                # Unit test beside source & AppStoreReview prose
                "cmux-tui/crates/cmux-rd-ffi/src/tests.rs",
                "cmux-next-ios/AppStoreReview/review-notes-asc.txt",
            ):
                self.assertFalse(fv.routes_ios(step, path), (name, path))
            for path in (
                # Shared protocol & iOS-used rd core/ffi modules must still route
                "cmux-tui/crates/cmux-rd-core/src/cc.rs",
                "cmux-tui/crates/cmux-rd-core/src/reassembly.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/receiver.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/session.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/input.rs",
                "cmux-tui/crates/cmux-rd-proto/src/input.rs",
                "cmux-tui/crates/cmux-rd-proto/src/stream.rs",
                "cmux-tui/crates/cmux-rd-proto/src/datagram.rs",
                "cmux-tui/crates/cmux-wg/src/lib.rs",
                "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatTranscriptList.swift",
                "Packages/iOS/CmuxTabsKit/Sources/CmuxTabsKit/UI/TabsKitSymbol.swift",
                "Packages/Shared/CmuxTheme/Sources/CmuxTheme/Palette.swift",
            ):
                self.assertTrue(fv.routes_ios(step, path), (name, path))


if __name__ == "__main__":
    unittest.main()
