#!/usr/bin/env python3
"""Regression tests for SwiftPM plugin .buildCommand conversions, --stamp warm fast paths, and Xcode phase deps."""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
PLUGINS = ROOT / "Packages/macOS/CmuxNext/Plugins"
PBXPROJ = ROOT / "cmux.xcodeproj/project.pbxproj"

sys.path.insert(0, str(ROOT / "cmux-tui/bindings"))
from codegen.swift_ffi import rust_types  # noqa: E402


class StaticBuildCommandPluginsTests(unittest.TestCase):
    """The 4 fixed-input/fixed-output plugins use .buildCommand with complete inputFiles and outputFiles."""

    CASES = [
        (
            "AgentPanePolicyPlugin",
            ["scripts/cmux-next/gen-agent-pane-policy-swift.py", "cmux-tui/crates/cmux-agent-pane-policy/policy.json"],
            ["AcpmuxPaneMethods+Policy.generated.swift"],
            ["scripts/cmux-next/gen-agent-pane-policy-swift.py", "--swift-out"],
        ),
        (
            "BackdropArtEntriesPlugin",
            ["scripts/cmux-next/art/generate_backdrop_art.py", "art/manifest.json"],
            ["BackdropArt.swift", "BackdropArt+Entries.swift"],
            ["scripts/cmux-next/art/generate_backdrop_art.py", "--entries-out"],
        ),
        (
            "DaemonCapabilitiesPlugin",
            ["scripts/cmux-next/gen-daemon-capabilities.py", "cmux-tui/spec/gui-capabilities.json"],
            ["DaemonCapability.generated.swift"],
            ["scripts/cmux-next/gen-daemon-capabilities.py", "--swift-out"],
        ),
        (
            "DesignScalePlugin",
            ["scripts/cmux-next/gen-design-scale-swift.py", "schemas/design-scale/design-scale.json"],
            ["DesignScale.generated.swift"],
            ["scripts/cmux-next/gen-design-scale-swift.py", "--swift-out"],
        ),
    ]

    def test_plugins_use_build_command_and_outputs_match_generators(self) -> None:
        for plugin_name, expected_inputs, expected_outputs, cmd_prefix in self.CASES:
            with self.subTest(plugin=plugin_name):
                source = (PLUGINS / plugin_name / "plugin.swift").read_text(encoding="utf-8")
                self.assertIn(".buildCommand(", source)
                self.assertNotIn(".prebuildCommand(", source)
                self.assertIn("inputFiles:", source)
                self.assertIn("outputFiles:", source)
                for rel_input in expected_inputs:
                    self.assertIn(rel_input, source)
                    self.assertTrue((ROOT / rel_input).is_file(), f"missing declared input {rel_input}")
                for out_name in expected_outputs:
                    self.assertIn(out_name, source)

                with tempfile.TemporaryDirectory() as td:
                    out_dir = Path(td) / "out"
                    res = subprocess.run(
                        [sys.executable, "-I", str(ROOT / cmd_prefix[0]), cmd_prefix[1], str(out_dir)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(res.returncode, 0, res.stderr)
                    actual_outputs = sorted(p.name for p in out_dir.iterdir() if p.is_file())
                    self.assertEqual(actual_outputs, sorted(expected_outputs))


class SwiftFFIOptimizationAndStampTests(unittest.TestCase):
    def test_strip_line_comment_preserves_strings_and_strips_comments(self) -> None:
        cases = [
            ("let x = 1;", "let x = 1;"),
            ("let x = 1; // trailing", "let x = 1; "),
            ('let u = "https://example.com/a//b";', 'let u = "https://example.com/a//b";'),
            ('let u = "https://example.com"; // comment', 'let u = "https://example.com"; '),
            (r'let s = "quote \" // still string"; // end', r'let s = "quote \" // still string"; '),
        ]
        for raw, expected in cases:
            self.assertEqual(rust_types._strip_line_comment(raw), expected)

    def test_swift_ffi_stamp_skips_warm_and_invalidates_on_changes(self) -> None:
        gen = ROOT / "cmux-tui/bindings/codegen/swift_ffi/generate.py"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            src = repo / "crates/demo/src"
            src.mkdir(parents=True)
            rs_file = src / "lib.rs"
            rs_file.write_text(
                "#[derive(serde::Serialize, serde::Deserialize)]\n"
                "pub struct Ping { pub count: u32 }\n",
                encoding="utf-8",
            )
            bindings = tmp / "demo.json"
            bindings.write_text(
                json.dumps(
                    {
                        "rust_src": "crates/demo/src",
                        "sources_root": "Sources/Demo",
                        "output": "DemoWire.generated.swift",
                        "imports": [],
                        "types": {"Ping": {"swift": "DemoPing", "access": "internal"}},
                    }
                ),
                encoding="utf-8",
            )
            out_dir = tmp / "WireTypes"
            stamp = tmp / "prebuild.stamp"

            def run_gen(target_out: Path = out_dir) -> subprocess.CompletedProcess[str]:
                return subprocess.run(
                    [
                        sys.executable, "-I", "-B", str(gen),
                        "--repo-root", str(repo),
                        "--bindings", str(bindings),
                        "--out", str(target_out),
                        "--stamp", str(stamp),
                    ],
                    capture_output=True,
                    text=True,
                    check=False,
                )

            # Ensure initial fixture files predate the first build's stamp tick.
            time.sleep(0.02)

            # 1. Cold run generates file and stamp.
            r1 = run_gen()
            self.assertEqual(r1.returncode, 0, r1.stderr)
            out_file = out_dir / "DemoWire.generated.swift"
            self.assertTrue(out_file.is_file())
            self.assertTrue(stamp.is_file())
            self.assertIn("var count: Int", out_file.read_text(encoding="utf-8"))

            # 2. Warm run preserves output mtime & stamp mtime (fast-path return).
            stamp_mtime_1 = stamp.stat().st_mtime_ns
            out_mtime_1 = out_file.stat().st_mtime_ns
            time.sleep(0.02)
            r2 = run_gen()
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)
            self.assertEqual(out_file.stat().st_mtime_ns, out_mtime_1)

            # 2b. Racy-tick check: if stamp.mtime_ns <= max_input_ns with identical digest, must regenerate.
            max_in_ns = max(
                os.stat(rs_file).st_mtime_ns, os.stat(rs_file).st_ctime_ns,
                os.stat(bindings).st_mtime_ns, os.stat(bindings).st_ctime_ns,
            )
            os.utime(stamp, ns=(max_in_ns, max_in_ns))
            time.sleep(0.02)
            r_racy = run_gen()
            self.assertEqual(r_racy.returncode, 0, r_racy.stderr)
            self.assertGreater(stamp.stat().st_mtime_ns, max_in_ns)

            # 2c. Reusing the same stamp against a second --out dir must not alias.
            out_dir_b = tmp / "WireTypesB"
            out_dir_b.mkdir()
            stale_b = out_dir_b / "DemoWire.generated.swift"
            stale_b.write_text("// GENERATED by cmux-tui/bindings/codegen/swift_ffi/generate.py\n// stale\n", encoding="utf-8")
            r_b = run_gen(out_dir_b)
            self.assertEqual(r_b.returncode, 0, r_b.stderr)
            self.assertIn("var count: Int", stale_b.read_text(encoding="utf-8"))
            # Re-prime stamp for out_dir before remaining assertions.
            time.sleep(0.02)
            self.assertEqual(run_gen().returncode, 0)
            stamp_mtime_1 = stamp.stat().st_mtime_ns

            # 3. Editing an input .rs file invalidates stamp and regenerates.
            time.sleep(0.02)
            rs_file.write_text(
                "#[derive(serde::Serialize, serde::Deserialize)]\n"
                "pub struct Ping { pub count: u32, pub active: bool }\n",
                encoding="utf-8",
            )
            r3 = run_gen()
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertIn("var active: Bool", out_file.read_text(encoding="utf-8"))
            self.assertNotEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # 4. Adding a new .rs file invalidates stamp.
            stamp_mtime_3 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            (src / "extra.rs").write_text("pub struct Extra {}\n", encoding="utf-8")
            r4 = run_gen()
            self.assertEqual(r4.returncode, 0, r4.stderr)
            self.assertNotEqual(stamp.stat().st_mtime_ns, stamp_mtime_3)

            # 5. Deleting the generated output invalidates stamp and restores it.
            out_file.unlink()
            r5 = run_gen()
            self.assertEqual(r5.returncode, 0, r5.stderr)
            self.assertTrue(out_file.is_file())
            self.assertIn("var active: Bool", out_file.read_text(encoding="utf-8"))

            # 6. Tampering with generated output invalidates stamp and restores it.
            out_file.write_text("// GENERATED by cmux-tui/bindings/codegen/swift_ffi/generate.py\n// stale\n", encoding="utf-8")
            r6 = run_gen()
            self.assertEqual(r6.returncode, 0, r6.stderr)
            self.assertIn("var active: Bool", out_file.read_text(encoding="utf-8"))

    def test_swift_ffi_stamp_tracks_transitive_module_items_parent_and_sibling(self) -> None:
        gen = ROOT / "cmux-tui/bindings/codegen/swift_ffi/generate.py"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            crate_src = repo / "crates/rules/src"
            crate_src.mkdir(parents=True)
            (crate_src / "lib.rs").write_text(
                "#[derive(serde::Serialize, serde::Deserialize)]\n"
                "pub struct Reply { pub ok: bool }\n",
                encoding="utf-8",
            )
            ffi_dir = repo / "crates/ffi/src"
            sub_dir = ffi_dir / "dispatch"
            sub_dir.mkdir(parents=True)
            parent_rs = ffi_dir / "dispatch.rs"
            sibling_rs = sub_dir / "types.rs"
            sub_rs = sub_dir / "sub.rs"
            parent_rs.write_text(
                "#[derive(serde::Deserialize)]\n"
                "struct ParentReq { a: i32 }\n",
                encoding="utf-8",
            )
            sibling_rs.write_text(
                "#[derive(serde::Deserialize)]\n"
                "struct SiblingReq { x: i32 }\n",
                encoding="utf-8",
            )
            sub_rs.write_text(
                "fn handle(op: &[u8], request: &[u8]) {\n"
                "    match op {\n"
                '        b"window_parent" => { let req: ParentReq = read(request); }\n'
                '        b"window_sibling" => { let req: SiblingReq = read(request); }\n'
                "    }\n"
                "}\n",
                encoding="utf-8",
            )
            # ffi_src matches ONLY the submodule file; parent.rs and sibling types.rs are read transitively via _module_items().
            bindings = tmp / "ffi.json"
            bindings.write_text(
                json.dumps(
                    {
                        "rust_src": "crates/rules/src",
                        "ffi_src": ["crates/ffi/src/dispatch/sub.rs"],
                        "sources_root": "Sources/Demo",
                        "output": "FfiWire.generated.swift",
                        "imports": [],
                        "types": {"Reply": {"swift": "DemoReply", "access": "internal"}},
                        "methods": {
                            "callParent": {"op": "window_parent", "args": "a", "reply": "DemoReply"},
                            "callSibling": {"op": "window_sibling", "args": "x", "reply": "DemoReply"},
                        },
                    }
                ),
                encoding="utf-8",
            )
            out_dir = tmp / "WireTypes"
            stamp = tmp / "prebuild.stamp"
            cmd = [
                sys.executable, "-I", "-B", str(gen),
                "--repo-root", str(repo),
                "--bindings", str(bindings),
                "--out", str(out_dir),
                "--stamp", str(stamp),
            ]
            time.sleep(0.02)
            r1 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            out_file = out_dir / "FfiWire.generated.swift"
            self.assertIn("a: Int", out_file.read_text(encoding="utf-8"))
            self.assertIn("x: Int", out_file.read_text(encoding="utf-8"))

            # Warm run hits stamp.
            stamp_mtime_1 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            r2 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # Editing parent.rs (not directly matched by ffi_src glob) invalidates stamp and regenerates.
            time.sleep(0.02)
            parent_rs.write_text(
                "#[derive(serde::Deserialize)]\n"
                "struct ParentReq { a: bool }\n",
                encoding="utf-8",
            )
            r3 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertIn("a: Bool", out_file.read_text(encoding="utf-8"))

            # Editing sibling types.rs (not directly matched by ffi_src glob) invalidates stamp and regenerates.
            time.sleep(0.02)
            sibling_rs.write_text(
                "#[derive(serde::Deserialize)]\n"
                "struct SiblingReq { x: String }\n",
                encoding="utf-8",
            )
            r4 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r4.returncode, 0, r4.stderr)
            self.assertIn("x: String", out_file.read_text(encoding="utf-8"))


class StringCatalogsStampTests(unittest.TestCase):
    def test_build_target_stamp_warm_invalidation_and_racy_tick(self) -> None:
        script = ROOT / "scripts/cmux-next/string_catalogs.py"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            target = tmp / "Target"
            cat_dir = target / "Localizable.xcstrings.d"
            cat_dir.mkdir(parents=True)
            entry_a = cat_dir / "a.xcstrings"
            entry_a.write_text(
                json.dumps(
                    {
                        "sourceLanguage": "en",
                        "strings": {"a": {"localizations": {"en": {"stringUnit": {"state": "translated", "value": "One"}}}}},
                        "version": "1.0",
                    }
                ),
                encoding="utf-8",
            )
            out_dir = tmp / "Tables"
            stamp = tmp / "prebuild.stamp"

            def run_bt(target_out: Path = out_dir) -> subprocess.CompletedProcess[str]:
                return subprocess.run(
                    [sys.executable, "-I", str(script), "build-target", str(target), str(target_out), "--stamp", str(stamp)],
                    capture_output=True,
                    text=True,
                    check=False,
                )

            time.sleep(0.02)
            r1 = run_bt()
            self.assertEqual(r1.returncode, 0, r1.stderr)
            table = out_dir / "Localizable.xcstrings"
            self.assertTrue(table.is_file())
            self.assertTrue(stamp.is_file())

            stamp_mtime_1 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            r2 = run_bt()
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # Racy-tick check: stamp.mtime_ns == max_input_ns must miss and refresh stamp.
            max_in_ns = max(
                os.stat(entry_a).st_mtime_ns, os.stat(entry_a).st_ctime_ns,
                os.stat(cat_dir).st_mtime_ns, os.stat(cat_dir).st_ctime_ns,
            )
            os.utime(stamp, ns=(max_in_ns, max_in_ns))
            time.sleep(0.02)
            r_racy = run_bt()
            self.assertEqual(r_racy.returncode, 0, r_racy.stderr)
            self.assertGreater(stamp.stat().st_mtime_ns, max_in_ns)

            # Reusing stamp with a different output dir must not alias.
            out_dir_b = tmp / "TablesB"
            r_b = run_bt(out_dir_b)
            self.assertEqual(r_b.returncode, 0, r_b.stderr)
            self.assertTrue((out_dir_b / "Localizable.xcstrings").is_file())
            time.sleep(0.02)
            self.assertEqual(run_bt().returncode, 0)
            stamp_mtime_1 = stamp.stat().st_mtime_ns

            # Adding a new key entry file invalidates the stamp and updates the table.
            time.sleep(0.02)
            (cat_dir / "b.xcstrings").write_text(
                json.dumps(
                    {
                        "sourceLanguage": "en",
                        "strings": {"b": {"localizations": {"en": {"stringUnit": {"state": "translated", "value": "Two"}}}}},
                        "version": "1.0",
                    }
                ),
                encoding="utf-8",
            )
            r3 = run_bt()
            self.assertEqual(r3.returncode, 0, r3.stderr)
            data = json.loads(table.read_text(encoding="utf-8"))
            self.assertEqual(sorted(data["strings"]), ["a", "b"])
            self.assertNotEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # Removing an entry file invalidates and updates the table.
            stamp_mtime_3 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            (cat_dir / "b.xcstrings").unlink()
            r4 = run_bt()
            self.assertEqual(r4.returncode, 0, r4.stderr)
            data = json.loads(table.read_text(encoding="utf-8"))
            self.assertEqual(sorted(data["strings"]), ["a"])
            self.assertNotEqual(stamp.stat().st_mtime_ns, stamp_mtime_3)

            # Deleting output table invalidates and regenerates it.
            table.unlink()
            r5 = run_bt()
            self.assertEqual(r5.returncode, 0, r5.stderr)
            self.assertTrue(table.is_file())


class SettingsAndDaemonStampTests(unittest.TestCase):
    def test_settings_schema_stamp_warm_racy_and_restore(self) -> None:
        script = ROOT / "scripts/cmux-next/gen-settings-sources.py"
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            out_dir = tmp / "Schema"
            stamp = tmp / "prebuild.stamp"
            cmd = [sys.executable, "-I", str(script), "--swift-out", str(out_dir), "--stamp", str(stamp)]

            r1 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue(stamp.is_file())
            generated = sorted(out_dir.glob("*.generated.swift"))
            self.assertGreater(len(generated), 10)

            stamp_mtime_1 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            r2 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # Racy-tick check: backdating stamp to script's mtime_ns forces regeneration.
            script_ns = max(os.stat(script).st_mtime_ns, os.stat(script).st_ctime_ns)
            os.utime(stamp, ns=(script_ns, script_ns))
            time.sleep(0.02)
            r_racy = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r_racy.returncode, 0, r_racy.stderr)
            self.assertGreater(stamp.stat().st_mtime_ns, script_ns)

            # Deleting one generated file must miss the stamp and restore it.
            removed = generated[0]
            removed.unlink()
            r3 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertTrue(removed.is_file())

    def test_daemon_wire_types_stamp_warm_racy_transitive_and_restore(self) -> None:
        # Copy codegen into a temp tree so we can safely test transitive naming.py and writer.py edits.
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            codegen_copy = tmp / "bindings/codegen"
            shutil.copytree(
                ROOT / "cmux-tui/bindings/codegen",
                codegen_copy,
                ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "tests"),
            )
            script = codegen_copy / "swift_app/generate.py"
            schema = ROOT / "cmux-tui/spec/sdk-schema.json"
            bindings = codegen_copy / "swift_app/bindings.json"
            out_dir = tmp / "Requests"
            stamp = tmp / "prebuild.stamp"
            cmd = [
                sys.executable, "-I", "-B", str(script),
                "--schema", str(schema),
                "--bindings", str(bindings),
                "--repo-root", str(ROOT),
                "--out", str(out_dir),
                "--stamp", str(stamp),
            ]

            time.sleep(0.02)
            r1 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertTrue(stamp.is_file())
            generated = sorted(out_dir.glob("*.generated.swift"))
            self.assertGreater(len(generated), 10)

            stamp_mtime_1 = stamp.stat().st_mtime_ns
            time.sleep(0.02)
            r2 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(stamp.stat().st_mtime_ns, stamp_mtime_1)

            # Racy-tick check: backdating stamp to bindings' mtime_ns forces regeneration.
            bindings_ns = max(os.stat(bindings).st_mtime_ns, os.stat(bindings).st_ctime_ns)
            os.utime(stamp, ns=(bindings_ns, bindings_ns))
            time.sleep(0.02)
            r_racy = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r_racy.returncode, 0, r_racy.stderr)
            self.assertGreater(stamp.stat().st_mtime_ns, bindings_ns)

            # Editing transitive local imports (naming.py and writer.py) must invalidate the stamp.
            for mod_name in ("naming.py", "writer.py"):
                prev_mtime = stamp.stat().st_mtime_ns
                time.sleep(0.02)
                mod_path = codegen_copy / mod_name
                mod_path.write_text(mod_path.read_text(encoding="utf-8") + "\n# touched\n", encoding="utf-8")
                time.sleep(0.02)
                res = subprocess.run(cmd, capture_output=True, text=True, check=False)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertNotEqual(stamp.stat().st_mtime_ns, prev_mtime, f"editing {mod_name} did not invalidate stamp")

            # Deleting one generated file must miss the stamp and restore it.
            removed = generated[0]
            removed.unlink()
            r3 = subprocess.run(cmd, capture_output=True, text=True, check=False)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            self.assertTrue(removed.is_file())


class BundleRemoteLayerSamplePhaseTests(unittest.TestCase):
    def test_pbxproj_remote_layer_sample_phase_has_complete_io(self) -> None:
        pbx = PBXPROJ.read_text(encoding="utf-8")
        section = pbx.split("/* Begin PBXShellScriptBuildPhase section */", 1)[1].split(
            "/* End PBXShellScriptBuildPhase section */", 1
        )[0]
        match = re.search(
            r"CE7A0000000000000000004B /\* Bundle remote layer sample \*/ = \{.*?\n\t\t\};",
            section,
            re.DOTALL,
        )
        self.assertIsNotNone(match)
        block = match.group(0)
        self.assertNotIn("alwaysOutOfDate = 1;", block)
        self.assertIn('"$(TARGET_TEMP_DIR)/bundle-remote-layer-sample.stamp"', block)
        self.assertIn('"$(SRCROOT)/scripts/cmux-next/bundle-remote-layer-sample.sh"', block)
        self.assertIn('"$(SRCROOT)/Packages/Shared/CmuxRemoteLayerKit/Sources"', block)
        self.assertIn('"$(CMUX_NEXT_SKIP_REMOTE_LAYER_SAMPLE)"', block)
        self.assertIn('"$(CONFIGURATION)"', block)
        self.assertIn('"$(ARCHS)"', block)
        self.assertIn('"$(EXPANDED_CODE_SIGN_IDENTITY)"', block)

        pkg_root = ROOT / "Packages/Shared/CmuxRemoteLayerKit"
        for src_file in sorted(pkg_root.rglob("*")):
            if (
                not src_file.is_file()
                or ".build" in src_file.parts
                or ".swiftpm" in src_file.parts
                or "Tests" in src_file.parts
                or src_file.suffix == ".md"
            ):
                continue
            rel = src_file.relative_to(ROOT).as_posix()
            self.assertIn(f'"$(SRCROOT)/{rel}"', block, f"missing inputPath for {rel}")


if __name__ == "__main__":
    unittest.main()
