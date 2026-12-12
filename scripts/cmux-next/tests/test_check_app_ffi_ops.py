#!/usr/bin/env python3
"""Tests for scripts/cmux-next/check_app_ffi_ops.py and its check-app-ffi-pin.sh integration.

Guards against Packages/macOS/CmuxNext/app-ffi-pin.json falling behind a merged FFI op the app
calls (both newly added ops missing from the pinned CCmuxAppFFI release and existing called ops
whose backing FFI crate changed after the pinned commit).
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
CHECKER = ROOT / "scripts/cmux-next/check_app_ffi_ops.py"
PIN_SCRIPT = ROOT / "scripts/cmux-next/check-app-ffi-pin.sh"
PIN_READER = ROOT / "scripts/ci/app_ffi_pin.py"

# Load tests/git_fixture_env.py by path (works under python3 -I).
_gf_spec = importlib.util.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
assert _gf_spec is not None and _gf_spec.loader is not None
git_fixture_env = importlib.util.module_from_spec(_gf_spec)
_gf_spec.loader.exec_module(git_fixture_env)

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(PIN_READER.parent) not in sys.path:
    sys.path.insert(0, str(PIN_READER.parent))
import app_ffi_pin  # noqa: E402

CHECKSUM = "a" * 64
MANIFEST = "import Foundation\nimport PackageDescription\n\n" + app_ffi_pin.loader(CHECKSUM)


class AppFFIOpPinTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        (self.root / "scripts/cmux-next").mkdir(parents=True)
        (self.root / "scripts/ci").mkdir(parents=True)
        shutil.copy(CHECKER, self.root / "scripts/cmux-next/check_app_ffi_ops.py")
        shutil.copy(PIN_SCRIPT, self.root / "scripts/cmux-next/check-app-ffi-pin.sh")
        shutil.copy(PIN_READER, self.root / "scripts/ci/app_ffi_pin.py")

        self.env = git_fixture_env.without_auto_maintenance(
            dict(
                os.environ,
                GIT_AUTHOR_NAME="t",
                GIT_AUTHOR_EMAIL="t@e",
                GIT_COMMITTER_NAME="t",
                GIT_COMMITTER_EMAIL="t@e",
            )
        )
        self.git("init", "-q", "-b", "main")
        self.write(
            "cmux-tui/Cargo.toml",
            '[workspace]\n[workspace.dependencies]\ncmux-cloud-start-core = { path = "crates/cmux-cloud-start-core" }\n',
        )
        self.write(
            "cmux-tui/crates/cmux-app-ffi/Cargo.toml",
            '[package]\nname = "cmux-app-ffi"\n[dependencies]\ncmux-layout-reducer-ffi = { path = "../cmux-layout-reducer-ffi" }\n',
        )
        self.write("cmux-tui/crates/cmux-app-ffi/src/lib.rs", "pub fn init() {}\n")
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/Cargo.toml",
            '[package]\nname = "cmux-layout-reducer-ffi"\n[dependencies]\ncmux-cloud-start-core.workspace = true\n',
        )
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool { matches!(operation, b"cloud_launch_create_params") }\n'
            'pub(crate) fn respond(operation: &[u8], _req: &[u8]) -> Result<Vec<u8>, i32> {\n'
            '    match operation {\n'
            '        b"cloud_launch_create_params" => Ok(create_flow::params().into_bytes()),\n'
            '        _ => Err(-2),\n'
            '    }\n'
            '}\n',
        )
        self.write(
            "cmux-tui/crates/cmux-cloud-start-core/Cargo.toml",
            '[package]\nname = "cmux-cloud-start-core"\n',
        )
        self.write(
            "cmux-tui/crates/cmux-cloud-start-core/src/create_flow.rs",
            'pub fn params() -> String { "v1".into() }\n',
        )
        self.write(
            "Packages/macOS/CmuxNext/Sources/CmuxNextCloudStart/CloudStart.swift",
            'func run() { _ = call("cloud_launch_create_params") }\n',
        )
        self.write("Packages/macOS/CmuxNext/Package.swift", MANIFEST)
        self.pinned = self.commit("initial ffi v1")
        self.pin(self.pinned)
        self.commit("pin v1")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        res = subprocess.run(
            ["git", "-C", str(self.root), *args],
            env=self.env,
            text=True,
            capture_output=True,
            check=True,
        )
        return res.stdout.strip()

    def write(self, rel: str, text: str) -> None:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self, msg: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-qm", msg)
        return self.git("rev-parse", "HEAD")

    def pin(self, sha: str) -> None:
        self.write("Packages/macOS/CmuxNext/app-ffi-pin.json", app_ffi_pin.render(sha, CHECKSUM))

    def run_checker(self, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-I", str(self.root / "scripts/cmux-next/check_app_ffi_ops.py"), "--repo", str(self.root), *extra],
            env=self.env,
            text=True,
            capture_output=True,
        )

    def test_clean_pin_passes_default_and_check_modified(self) -> None:
        r1 = self.run_checker()
        self.assertEqual(r1.returncode, 0, r1.stderr)
        r2 = self.run_checker("--check-modified")
        self.assertEqual(r2.returncode, 0, r2.stderr)

    def pane_fixture(self):
        policy_path = "cmux-tui/crates/cmux-agent-pane-policy/policy.json"
        contract_path = "schemas/agent-pane/methods.json"
        method = "_acpmux/route/default.set"
        policy = {
            "initialize": "initialize",
            "requests": [],
            "notifications": [],
            "known_params": {},
            "gesture_rules": {},
        }
        self.write(policy_path, json.dumps(policy))
        self.write(contract_path, json.dumps({"methods": {}}))
        self.pin(self.commit("pane policy before account switching"))
        self.commit("pin old pane policy")
        return policy_path, contract_path, method, policy

    def test_pane_method_missing_from_pin_even_when_ffi_ops_are_unchanged(self) -> None:
        policy_path, contract_path, method, policy = self.pane_fixture()
        policy["requests"] = [method]
        policy["known_params"][method] = {"params": ["scope", "routeId"], "acpmux": []}
        self.write(policy_path, json.dumps(policy))
        self.write(contract_path, json.dumps({"methods": {method: {"params": ["scope", "routeId"]}}}))
        corrected = self.commit("admit family account switching in source")
        for args in ((), ("--rev", corrected), ("--check-modified",)):
            with self.subTest(args=args):
                result = self.run_checker(*args)
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn(f"missing-in-pin pane method '{method}'", result.stderr)
        self.pin(corrected)
        repinned = self.commit("pin the corrected policy")
        result = self.run_checker("--rev", repinned, "--check-modified")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_pane_parameter_added_to_existing_method_is_checked(self) -> None:
        policy_path, contract_path, method, policy = self.pane_fixture()
        policy["requests"] = [method]
        policy["known_params"][method] = {"params": ["scope"], "acpmux": []}
        self.write(policy_path, json.dumps(policy))
        self.pin(self.commit("pin method before its routeId parameter"))
        self.commit("repin")
        policy["known_params"][method]["params"].append("routeId")
        self.write(policy_path, json.dumps(policy))
        self.write(contract_path, json.dumps({"methods": {method: {"params": ["scope", "routeId"]}}}))
        self.commit("new parameter")
        result = self.run_checker()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(f"missing-in-pin pane parameter '{method} routeId'", result.stderr)

    def test_release_checks_policy_behavior_but_ignores_notes(self) -> None:
        policy_path, _, method, policy = self.pane_fixture()
        policy["notes"] = {"why": "updated documentation"}
        self.write(policy_path, json.dumps(policy))
        self.commit("policy documentation only")
        result = self.run_checker("--check-modified")
        self.assertEqual(result.returncode, 0, result.stderr)
        policy["gesture_rules"][method] = "always"
        self.write(policy_path, json.dumps(policy))
        self.commit("change a behavioral rule without changing an FFI operation")
        result = self.run_checker("--check-modified")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("stale-in-pin pane policy field 'gesture_rules'", result.stderr)

    def test_step_a_rust_only_op_without_swift_caller_passes(self) -> None:
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool {\n'
            '    matches!(operation, b"cloud_launch_create_params" | b"cloud_launch_fallback_op")\n'
            '}\n',
        )
        self.commit("step A: add cloud_launch_fallback_op in Rust only")
        res = self.run_checker()
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_missing_in_pin_byte_op_fails_and_repin_clears(self) -> None:
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool {\n'
            '    matches!(operation, b"cloud_launch_create_params" | b"cloud_launch_fallback_op")\n'
            '}\n',
        )
        self.write(
            "Packages/macOS/CmuxNext/Sources/CmuxNextCloudStart/CloudStart.swift",
            'func run() { _ = call("cloud_launch_create_params"); _ = call("cloud_launch_fallback_op") }\n',
        )
        new_sha = self.commit("add cloud_launch_fallback_op in Rust and Swift without repin")

        res = self.run_checker()
        self.assertEqual(res.returncode, 1)
        self.assertIn("missing-in-pin op 'cloud_launch_fallback_op'", res.stderr)
        self.assertIn("CloudStart.swift", res.stderr)
        self.assertIn(self.pinned[:12], res.stderr)

        self.pin(new_sha)
        self.commit("repin to new_sha")
        res_ok = self.run_checker("--check-modified")
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)

    def test_missing_in_pin_dotted_op_fails(self) -> None:
        self.write(
            "cmux-tui/crates/cmux-app-ffi/src/updater/ops.rs",
            'pub fn dispatch(op: &str) -> Result<(), ()> {\n'
            '    match op { "appcast.parse" => Ok(()), _ => Err(()) }\n'
            '}\n',
        )
        self.write(
            "Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Appcast.swift",
            'func parse() { _ = call("appcast.parse") }\n',
        )
        self.commit("add dotted appcast.parse op without repin")

        res = self.run_checker()
        self.assertEqual(res.returncode, 1)
        self.assertIn("missing-in-pin op 'appcast.parse'", res.stderr)

    def test_prefixed_swift_op_caller_caught(self) -> None:
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/feed_push.rs",
            'pub(crate) fn handles(operation: &[u8]) -> bool { matches!(operation, b"feed_push_approve") }\n',
        )
        self.write(
            "Packages/macOS/CmuxNext/Sources/CmuxNextFeed/FeedRules.swift",
            'func send(_ op: String) { _ = raw("feed_push_" + op) }\n'
            'func approve() { send("approve") }\n',
        )
        self.commit("add prefixed feed_push_approve without repin")

        res = self.run_checker()
        self.assertEqual(res.returncode, 1)
        self.assertIn("missing-in-pin op 'feed_push_approve'", res.stderr)

    def test_check_modified_catches_stale_backing_crate_fix_and_ignores_tests(self) -> None:
        # Test-only change in backing crate does not trip --check-modified.
        self.write("cmux-tui/crates/cmux-cloud-start-core/tests/flow.rs", "fn t() {}\n")
        self.write("cmux-tui/crates/cmux-cloud-start-core/src/create_flow_tests.rs", "fn t2() {}\n")
        self.commit("test-only change in backing crate")
        res_tests = self.run_checker("--check-modified")
        self.assertEqual(res_tests.returncode, 0, res_tests.stderr)

        # Built source change in backing crate (like #72273 create_flow.rs fallback_op) trips --check-modified.
        self.write(
            "cmux-tui/crates/cmux-cloud-start-core/src/create_flow.rs",
            'pub fn params() -> String { "v2-fixed-unknown-op".into() }\n',
        )
        fixed_sha = self.commit("fix create_flow without repin")

        # Default mode still passes (op exists in pin), while --check-modified fails loud.
        res_default = self.run_checker()
        self.assertEqual(res_default.returncode, 0, res_default.stderr)
        res_mod = self.run_checker("--check-modified")
        self.assertEqual(res_mod.returncode, 1)
        self.assertIn("stale-in-pin op 'cloud_launch_create_params'", res_mod.stderr)
        self.assertIn("cmux-tui/crates/cmux-cloud-start-core/src/create_flow.rs", res_mod.stderr)

        # Repinning clears --check-modified.
        self.pin(fixed_sha)
        self.commit("repin after create_flow fix")
        res_ok = self.run_checker("--check-modified")
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)

    def test_unrelated_module_and_other_arm_do_not_stale_called_op(self) -> None:
        # Nightly runs 47244232364 and 47252613940 failed because a crate named anywhere in the
        # dispatcher was treated as backing every op. An uncalled module must not do that.
        self.write("cmux-tui/crates/cmux-cloud-start-core/src/moves.rs", "pub mod target_ask;\n")
        self.write(
            "cmux-tui/crates/cmux-cloud-start-core/src/moves/target_ask.rs",
            'pub fn verdict() -> String { "refused".into() }\n',
        )
        self.commit("uncalled moves module")
        res_mod = self.run_checker("--check-modified")
        self.assertEqual(res_mod.returncode, 0, res_mod.stderr + res_mod.stdout)

        # A later arm, and a function after the match, are not this op's implementation.
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool { matches!(operation, b"cloud_launch_create_params") }\n'
            'pub(crate) fn respond(operation: &[u8], _req: &[u8]) -> Result<Vec<u8>, i32> {\n'
            '    match operation {\n'
            '        b"cloud_launch_create_params" => Ok(create_flow::params().into_bytes()),\n'
            '        b"cloud_launch_other" => Ok(b"other".to_vec()),\n'
            '        _ => Err(-2),\n'
            '    }\n'
            '}\n'
            'pub fn after_the_match() -> i32 { 1 }\n',
        )
        self.commit("edit a different arm and a function outside the called arm")
        res_other = self.run_checker("--check-modified")
        self.assertEqual(res_other.returncode, 0, res_other.stderr + res_other.stdout)

        # The called arm itself changing is still stale, before any repin.
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool { matches!(operation, b"cloud_launch_create_params") }\n'
            'pub(crate) fn respond(operation: &[u8], _req: &[u8]) -> Result<Vec<u8>, i32> {\n'
            '    match operation {\n'
            '        b"cloud_launch_create_params" => Ok(create_flow::params().into_bytes()), // repin me\n'
            '        _ => Err(-2),\n'
            '    }\n'
            '}\n',
        )
        self.commit("rewrite the called arm without repin")
        res_arm = self.run_checker("--check-modified")
        self.assertEqual(res_arm.returncode, 1)
        self.assertIn("stale-in-pin op 'cloud_launch_create_params'", res_arm.stderr)
        self.assertIn("cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs", res_arm.stderr)

    def test_grouped_self_import_still_tracks_the_called_module(self) -> None:
        # `use path::create_flow::{self}` is how window_rules_workspaces.rs names workspaces::.
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow::{self};\n'
            'pub(crate) fn respond(operation: &[u8], _req: &[u8]) -> Result<Vec<u8>, i32> {\n'
            '    match operation {\n'
            '        b"cloud_launch_create_params" => Ok(create_flow::params().into_bytes()),\n'
            '        _ => Err(-2),\n'
            '    }\n'
            '}\n',
        )
        self.write(
            "cmux-tui/crates/cmux-cloud-start-core/src/create_flow.rs",
            'pub fn params() -> String { "v2".into() }\n',
        )
        self.commit("self-import of the called module, then edit it")
        res = self.run_checker("--check-modified")
        self.assertEqual(res.returncode, 1)
        self.assertIn("cmux-tui/crates/cmux-cloud-start-core/src/create_flow.rs", res.stderr)

    def test_check_app_ffi_pin_sh_blocks_swift_only_pr_calling_unpinned_op_on_drifted_base(self) -> None:
        # Base has merged Rust Step A op without a repin yet.
        self.write(
            "cmux-tui/crates/cmux-layout-reducer-ffi/src/cloud_launch.rs",
            'use cmux_cloud_start_core::create_flow;\n'
            'pub(crate) fn handles(operation: &[u8]) -> bool {\n'
            '    matches!(operation, b"cloud_launch_create_params" | b"cloud_launch_fallback_op")\n'
            '}\n',
        )
        base = self.commit("base: merged step A op without repin")

        # Swift-only PR adds a caller to the unpinned op.
        self.write(
            "Packages/macOS/CmuxNext/Sources/CmuxNextCloudStart/CloudStart.swift",
            'func run() { _ = call("cloud_launch_create_params"); _ = call("cloud_launch_fallback_op") }\n',
        )
        self.commit("pr: Swift-only caller for unpinned op")

        res = subprocess.run(
            ["bash", str(self.root / "scripts/cmux-next/check-app-ffi-pin.sh"), "--base", base, "--tree", str(self.root)],
            env=self.env,
            text=True,
            capture_output=True,
        )
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("missing-in-pin op 'cloud_launch_fallback_op'", res.stderr)


if __name__ == "__main__":
    unittest.main()
