#!/usr/bin/env python3
"""Tests for select_flows.py and the manifest. Run: python3 -I cmux-next-ios/FlowSuite/test_select_flows.py"""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
import importlib.util  # noqa: E402

spec = importlib.util.spec_from_file_location("select_flows", HERE / "select_flows.py")
fs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fs)
MANIFEST = fs.load_manifest(HERE / "flows.json")


class ManifestTests(unittest.TestCase):
    def test_manifest_matches_the_tree(self):
        self.assertEqual(fs.check(MANIFEST), [])

    def test_every_regression_row_has_a_flow(self):
        rows = {s for f in MANIFEST["flows"] for s in f["source"]}
        for n in list(range(1, 13)) + [21]:
            self.assertIn(f"regression:{n}", rows)

    def test_check_covers_every_numbered_readme_row(self):
        rows = fs.readme_regression_rows((HERE / "README.md").read_text())
        self.assertTrue({21, 24, 25, 26} <= rows)
        trimmed = {**MANIFEST, "flows": [f for f in MANIFEST["flows"] if "regression:26" not in f["source"]]}
        self.assertIn("regression row 26 has no flow", fs.check(trimmed))

    def test_composer_layout_change_runs_its_tests(self):
        r = fs.select(MANIFEST, ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/Composer/TerminalComposer.swift"])
        self.assertIn("composer-grow-and-controls", [f["id"] if isinstance(f, dict) else f for f in r["flows"]])


class SelectTests(unittest.TestCase):
    def sel(self, *paths):
        return fs.select(MANIFEST, list(paths))

    def test_unrelated_change_runs_nothing(self):
        r = self.sel("webviews/src/App.tsx", "docs/readme.md")
        self.assertFalse(r["ios"])
        self.assertEqual(r["flows"], [])
        self.assertEqual(fs.sim_args(r, 2), [])

    def test_ios_docs_only_runs_nothing(self):
        self.assertFalse(self.sel("cmux-next-ios/CLAUDE.md", "cmux-next-ios/verify/x/report.json")["ios"])

    def test_terminal_change_runs_its_flows_plus_smoke_and_compile(self):
        r = self.sel("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/KeyRow.swift")
        self.assertTrue(r["compile"])
        for f in ("smoke-launch-sign-in", "compile-app-and-tests", "terminal-key-row-layout",
                  "terminal-composer-bar", "terminal-first-attach"):
            self.assertIn(f, r["flows"])
        self.assertNotIn("chat-mac-look", r["flows"])
        self.assertIn("TerminalDockInsetUITests", r["ui"])
        self.assertTrue(r["build_for_testing"])

    def assert_compile_flows(self, result, *extra):
        # Only pathless build_for_testing flows (compile-app-and-tests) run on every compile hit;
        # path-scoped flows must never run unless one of their paths changed.
        self.assertTrue(result["compile"])
        required = {"smoke-launch-sign-in", "compile-app-and-tests", *extra}
        required.update(f["id"] for f in MANIFEST["flows"] if f.get("build_for_testing") and not f.get("paths"))
        self.assertCountEqual(result["flows"], required)

    def test_ios_file_matching_no_flow_runs_smoke_and_compile_only(self):
        r = self.sel("cmux-next-ios/UITests/Support/Launch.swift")
        self.assert_compile_flows(r)

    def test_any_kit_source_also_builds_the_macos_half(self):
        # Row 17: a macOS-only compile break in the kit hid its chat and model tests for days.
        r = self.sel("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileVoice/Recorder.swift")
        self.assert_compile_flows(r, "kit-macos-swift-test")

    def test_shared_rust_crate_the_app_links_is_ios_affecting(self):
        # cmux-wg links cmux-braid-path. The workspace regression also watches
        # cmux-tailnet, which is no longer in the mobile dependency graph.
        r = self.sel("cmux-tui/crates/cmux-braid-path/src/lib.rs")
        self.assertTrue(r["compile"])
        self.assertIn("workspaces-empty-mac-loads", r["flows"])
        self.assertIn("workspaces-empty-mac-loads", self.sel("cmux-tui/crates/cmux-tailnet/src/lib.rs")["flows"])

    def test_every_crate_the_ffi_compiles_is_ios_affecting(self):
        # The crates come from the FFI's Cargo graph (scripts/ci/ios_link_ffi_key.py), not a list: cmux-wg and
        # cmux-felt were outside the old path walk (the 2026-11 audit: 254 shared-Rust PRs never built for iOS).
        sys.path.insert(0, str(fs.REPO / "scripts/ci"))
        import ios_link_ffi_key as key
        sys.path.pop(0)
        crates, roots = fs.ffi_closure(fs.REPO)
        self.assertIn("cmux-tui/crates/cmux-wg", crates)
        self.assertEqual(crates, key.closure("HEAD")[0])
        for d in crates + [f"{r}/Cargo.lock" for r in roots]:
            r = self.sel(d if d.endswith(".lock") else f"{d}/src/lib.rs")
            self.assertTrue(r["compile"], d)
            self.assertIn("compile-app-and-tests", r["flows"], d)

    def test_redial_change_runs_the_reconnect_flow_on_a_paired_mac(self):
        for path in ("cmux-tui/crates/cmux-remote/src/connection.rs", "cmux-tui/crates/cmux-tui/src/remote_runtime.rs"):
            r = self.sel(path)
            self.assertIn("reconnect-after-drop", r["flows"], path)
            self.assertEqual(r["pair_e2e"], ["reconnect-drops=10,60"])
            self.assertEqual(fs.sim_args(r, 1)[-1], "pair-e2e reconnect-drops=10,60")
        self.assertNotIn("reconnect-after-drop", self.sel("cmux-tui/crates/cmux-tui/src/main.rs")["flows"])

    def test_pair_e2e_true_selects_the_paired_run_without_words(self):
        # flows.json marks some flows `"pair_e2e": true` (README); the selector crashed iterating the bool.
        r = self.sel("Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/MobileHost.swift")
        self.assertIn("pairing-mac-identity", r["flows"])
        self.assertTrue(r["pair"])
        self.assertTrue(all(isinstance(w, str) for w in r["pair_e2e"]))
        self.assertTrue(any(line.startswith("pair-e2e") for line in fs.sim_args(r, 1)))

    def test_shared_swift_package_the_app_links_is_ios_affecting(self):
        r = self.sel("Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/AuthCoordinator.swift")
        self.assertTrue(r["compile"])
        self.assertIn("launch-session-restore", r["flows"])

    def test_mac_pairing_change_selects_the_identity_flow_without_compile(self):
        r = self.sel("Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/Pairing.swift")
        self.assertTrue(r["ios"])
        self.assertIn("pairing-mac-identity", r["flows"])
        self.assertEqual(r["swift"], [{"package": "Packages/macOS/CmuxNext", "filter": "MobileHostMacIdentityKeychainTests"}])

    def test_a_flow_added_or_edited_in_flows_json_runs_in_that_pr(self):
        r = fs.select(MANIFEST, [fs.MANIFEST_PATH], edited=["read-first-kept-chat-first-frame"])
        self.assertIn("read-first-kept-chat-first-frame", r["flows"])
        self.assertIn("CmuxMobileLiveTests/KeptChatFirstFrameReadBackTests", r["kit"])
        self.assertNotIn("new-chat-starts-from-phone", r["flows"])
        self.assertEqual(r["reason"]["read-first-kept-chat-first-frame"], [fs.MANIFEST_PATH])

    def test_sim_args_shards_split_suites(self):
        r = self.sel("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileTerminal/KeyRow.swift")
        lines = fs.sim_args(r, 2)
        self.assertEqual(len(lines), 2)
        joined = " ".join(lines)
        for suite in r["ui"]:
            self.assertIn(suite, joined)
        self.assertTrue(all(line.startswith("test ") for line in lines))

    def test_large_window_layout_selection_fits_each_fleet_argument(self):
        for count, ui_count in ((127, 69), (1, 160)):
            with self.subTest(kit=count, ui=ui_count):
                kit = [f"CmuxMobileWorkspacesTests/WorkspaceLayout{i}Tests" for i in range(count)]
                ui = [f"AdaptiveWorkspace{i}UITests" for i in range(ui_count)]
                lines = fs.sim_args(dict(ios=True, kit=kit, ui=ui, pair_e2e=["reconnect-drops=10,60"]), 2)
                self.assertEqual(lines.pop(), "pair-e2e reconnect-drops=10,60")
                self.assertGreater(len(lines), 2)
                seen = {"only": [], "ui": []}
                for line in lines:
                    for arg in line.split()[1:]:
                        self.assertLessEqual(len(arg.encode()), 2048)
                        key, selectors = arg.split("=")
                        seen[key].extend(selectors.split(","))
                self.assertCountEqual(seen["only"], kit)
                self.assertCountEqual(seen["ui"], ui)

    def test_acpmux_chat_change_does_not_drag_in_unrelated_terminal_or_reconnect_flows(self):
        # PR #87970 touched AgentChat + Acpmux* in CmuxMobileLive and Package.swift: must not pull in
        # terminal/workspace build_for_testing flows or pair-e2e reconnect-after-drop.
        r = self.sel(
            "cmux-next-ios/CmuxMobileKit/Package.swift",
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/AccountSwitchAlert.swift",
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatPickerMenu.swift",
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxAccounts.swift",
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxConnection.swift",
            "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/AcpmuxHub.swift",
        )
        for unrelated in (
            "workspace-row-selection-clears",
            "terminal-composer-bar",
            "terminal-keybar-customize",
            "terminal-first-attach",
            "terminal-size-claim-release",
            "tab-overview-every-tab",
            "reconnect-after-drop",
        ):
            self.assertNotIn(unrelated, r["flows"], unrelated)
        for ui in ("TerminalPasteKeyUITests", "KeyBarCustomizeUITests", "WorkspaceRowNoHighlightUITests"):
            self.assertNotIn(ui, r["ui"], ui)
        self.assertFalse(r["pair"])
        self.assertEqual(r["pair_e2e"], [])

    def test_link_and_terminal_live_files_still_select_reconnect_and_terminal_flows(self):
        link = self.sel("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/LinkController.swift")
        self.assertIn("reconnect-after-drop", link["flows"])
        self.assertIn("terminal-first-attach", link["flows"])
        self.assertTrue(link["pair"])

        term = self.sel("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileLive/DaemonTerminalSession.swift")
        self.assertIn("terminal-size-claim-release", term["flows"])
        self.assertIn("terminal-first-attach", term["flows"])
        self.assertIn("reconnect-after-drop", term["flows"])

    def test_sim_args_caps_ui_and_kit_suites_per_shard(self):
        # 29 UI suites + 74 kit suites must fan out past 2 shards so no shard times out at 1800 s.
        ui = [f"ChatFlow{i}UITests" for i in range(29)]
        kit = [f"CmuxMobileAgentChatTests/ChatSuite{i}Tests" for i in range(74)]
        lines = fs.sim_args({"ios": True, "kit": kit, "ui": ui, "pair_e2e": []}, 2)
        self.assertEqual(len(lines), 5)
        seen_ui, seen_kit = [], []
        for line in lines:
            parts = dict(a.split("=", 1) for a in line.split()[1:])
            u = parts["ui"].split(",")
            k = parts["only"].split(",")
            self.assertLessEqual(len(u), fs.MAX_UI_PER_SHARD)
            self.assertLessEqual(len(k), fs.MAX_KIT_PER_SHARD)
            seen_ui.extend(u)
            seen_kit.extend(k)
        self.assertCountEqual(seen_ui, ui)
        self.assertCountEqual(seen_kit, kit)

        # Disabling the caps falls back to the caller's shard count (when within 2048-byte args).
        uncapped = fs.sim_args({"ios": True, "kit": [], "ui": ui, "pair_e2e": []}, 2,
                               max_ui_per_shard=0, max_kit_per_shard=0)
        self.assertEqual(len(uncapped), 2)

    def test_glob(self):
        self.assertTrue(fs.matches("a/b/c.swift", ["a/**"]))
        self.assertTrue(fs.matches("a/c.md", ["a/**/*.md"]))
        self.assertTrue(fs.matches("a/b/c.md", ["a/**/*.md"]))
        self.assertFalse(fs.matches("a/b/c.swift", ["a/*.swift"]))

    def test_cli_check(self):
        out = subprocess.run([sys.executable, "-I", str(HERE / "select_flows.py"), "--check"], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)

    def test_tagged_sim_self_test(self):
        out = subprocess.run(["bash", str(HERE / "tagged-sim.sh"), "self-test"], capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)


def flow(fid, **kw):
    return {"id": fid, "title": fid, "source": [], "kit": ["CmuxMobileTerminalTests"], **kw}


class FlowFolderTests(unittest.TestCase):
    """A flow can live in flows/<id>.json, so parallel PRs adding flows do not collide at flows.json's end."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="flowsuite-"))
        (self.dir / "flows").mkdir()
        (self.dir / "flows.json").write_text(json.dumps({"version": 1, "flows": [flow("z"), flow("y")]}))

    def write(self, name, body):
        (self.dir / "flows" / name).write_text(json.dumps(body))

    def test_folder_flows_follow_the_array_in_name_order(self):
        self.write("b.json", flow("b"))
        self.write("a.json", flow("a"))
        m = fs.load_manifest(self.dir / "flows.json")
        self.assertEqual([f["id"] for f in m["flows"]], ["z", "y", "a", "b"])
        self.assertEqual(fs.flow_path(m, "a"), "cmux-next-ios/FlowSuite/flows/a.json")
        self.assertEqual(fs.flow_path(m, "z"), fs.MANIFEST_PATH)

    def test_no_folder_is_just_flows_json(self):
        (self.dir / "flows").rmdir()
        m = fs.load_manifest(self.dir / "flows.json")
        self.assertEqual(m, json.loads((self.dir / "flows.json").read_text()))

    def test_a_folder_flow_reusing_an_array_id_is_reported(self):
        self.write("y.json", flow("y"))
        problems = fs.check(fs.load_manifest(self.dir / "flows.json"), self.dir)
        self.assertIn("duplicate flow ids: y", problems)

    def test_a_file_not_named_for_its_id_is_reported(self):
        self.write("other.json", flow("a"))
        problems = fs.check(fs.load_manifest(self.dir / "flows.json"), self.dir)
        self.assertIn("flows/other.json: holds flow a; name it a.json", problems)

    def test_a_file_without_one_flow_fails_to_load(self):
        self.write("a.json", [flow("a")])
        with self.assertRaisesRegex(ValueError, "flows/a.json"):
            fs.load_manifest(self.dir / "flows.json")

    def test_a_folder_change_is_a_manifest_change(self):
        self.assertTrue(fs.touches_manifest(["cmux-next-ios/FlowSuite/flows/new-flow.json"]))
        self.assertTrue(fs.touches_manifest([fs.MANIFEST_PATH]))
        self.assertFalse(fs.touches_manifest(["cmux-next-ios/FlowSuite/README.md"]))

    def test_a_folder_flow_added_since_the_base_is_edited(self):
        repo = self.dir / "repo"
        suite = repo / "cmux-next-ios/FlowSuite"
        suite.mkdir(parents=True)
        (suite / "flows.json").write_text(json.dumps({"version": 1, "flows": [flow("z")]}))

        def git(*args):
            return subprocess.run(["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", *args],
                                  check=True, capture_output=True, text=True).stdout.strip()
        git("init", "-q")
        git("add", "-A")
        git("commit", "-qm", "base")
        base = git("rev-parse", "HEAD")
        self.assertEqual(fs.manifest_at(base, repo)["flows"], [flow("z")])  # no folder at the base: fine
        (suite / "flows").mkdir()
        (suite / "flows" / "new-flow.json").write_text(json.dumps(flow("new-flow")))
        git("add", "-A")
        git("commit", "-qm", "add a flow")
        head = fs.load_manifest(suite / "flows.json")
        self.assertEqual(fs.changed_flow_ids(head, fs.manifest_at(base, repo)), ["new-flow"])
        self.assertEqual(fs.changed_flow_ids(head, fs.manifest_at(git("rev-parse", "HEAD"), repo)), [])
        (suite / "flows" / "new-flow.json").write_text(json.dumps(flow("new-flow", smoke=True)))
        self.assertEqual(fs.changed_flow_ids(fs.load_manifest(suite / "flows.json"), fs.manifest_at("HEAD", repo)),
                         ["new-flow"])
        self.assertEqual(fs.changed_flow_ids(head, None), ["z", "new-flow"])
        r = fs.select(head, ["cmux-next-ios/FlowSuite/flows/new-flow.json"], root=repo, edited=["new-flow"])
        self.assertEqual(r["reason"]["new-flow"], ["cmux-next-ios/FlowSuite/flows/new-flow.json"])


if __name__ == "__main__":
    unittest.main()
