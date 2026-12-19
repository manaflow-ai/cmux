#!/usr/bin/env python3
"""The joined cmux-tui Cargo workspace is compiled on the merge the fast gates judge, and its result is
part of cmux-next/fast-gates, so a merger's fresh dispatch (the PR merged into feat-cmux-next's current tip) builds
it again.

Before: only ios-link-ffi-linux built it, on the push-time merge ref, and nothing a merger reruns; two PRs each green on
their own base broke the TestFlight archive together (#59215 + #58214 `RacePolicy`, #54075 + #50638
`dial::Connected`, #58500 + #56625 the `url` dependency). Each test here fails on that wiring.
"""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
REACH = ROOT / "scripts/ci/ios_rust_reach.py"
spec = importlib.util.spec_from_file_location("ios_rust_reach", REACH)
reach_mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reach_mod)


def jobs() -> dict:
    return yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]


class Wiring(unittest.TestCase):
    def test_the_job_compiles_the_workspace_on_the_prepared_merge(self):
        job = jobs()["compile-ios-rust"]
        steps = job["steps"]
        names = [s.get("name", "") for s in steps]
        merge = steps[names.index("Merge with the base")]["run"]
        # Both events go through prepare: the merge ref on a pull request, the PR merged into the current tip on a
        # dispatch. A job that compiled the checkout as it came would build only the push-time merge.
        self.assertIn("prepare --event workflow_dispatch", merge)
        self.assertIn("prepare --event pull_request", merge)
        self.assertIn('git rev-parse HEAD^1)" == "$BASE"', merge)
        compile_step = next(s for s in steps if "cargo test --locked --workspace --no-run" in s.get("run", ""))
        # The phone command remains rooted at its anchor manifest, which names cmux-tui as its workspace.
        self.assertEqual(compile_step["working-directory"], "cmux-next-ios/rust")
        self.assertLess(names.index("Merge with the base"), steps.index(compile_step))
        # The workspace compiles in files from all over the tree (include_str!): no sparse checkout.
        checkout = steps[names.index("Checkout")]["with"]
        self.assertNotIn("sparse-checkout", checkout)

    def test_a_dispatch_runs_it(self):
        # compile-rust and compile-swift run on pull_request only; this one must run when a merger dispatches.
        condition = jobs()["compile-ios-rust"]["if"]
        self.assertNotIn("github.event_name == 'pull_request' &&", condition.split("||")[0])
        receipt = (" && (needs.resolve.outputs.receipt_valid != 'true' "
                   "|| needs.resolve.outputs.receipt_audit == 'true')")
        self.assertEqual(condition, jobs()["fast-gates"]["if"].replace(receipt, "", 1))

    def test_a_lane_receipt_does_not_skip_it(self):
        # The lane receipt covers fast gates only; skipping this compile under it let #69204 break the base.
        self.assertNotIn("receipt_valid", jobs()["compile-ios-rust"]["if"])

    def test_its_failure_fails_the_fast_gates_status(self):
        post = jobs()["post"]
        self.assertIn("compile-ios-rust", post["needs"])
        status = next(s for s in post["steps"] if s.get("id") == "status")
        self.assertEqual(status["env"]["IOS_RUST"], "${{ needs.compile-ios-rust.result }}")
        self.assertIn('if [[ "${IOS_RUST:-skipped}" == failure ]]; then state=failure; fi', status["run"])


@unittest.skipUnless((ROOT / "cmux-tui/Cargo.toml").is_file(),
                     "the joined workspace is absent from the infra-only mirror")
class Reach(unittest.TestCase):
    def test_reach_covers_the_culprits_paths_and_not_unrelated_ones(self):
        paths = reach_mod.reach(ROOT)
        # #65536's culprit (cmux-cloud-handlers/src/wake_hint.rs, Hint) left the list when #73277 put the iPhone app
        # back to 2026-11-22: cmux-mobile-link-ffi no longer depends on cmux-cloud-handlers, so the iPhone Rust compile
        # does not reach it.
        culprits = ["cmux-tui/crates/cmux-braid-path/src/race.rs",                 # #59215 RacePolicy
                    "cmux-tui/Cargo.toml", "cmux-tui/rust-toolchain.toml"]
        self.assertEqual(reach_mod.reached(paths, culprits), culprits)
        self.assertEqual(
            reach_mod.reached(
                paths,
                [
                    "webviews/src/app.ts",
                    "Packages/macOS/CmuxNext/Package.swift",
                    "cmux-tui/crates/acpmux/src/hub/steer_end.rs",
                    "cmux-tui/crates/cmux-customize/src/library.rs",
                    "cmux-tui/crates/cmux-tui/src/main.rs",
                ],
            ),
            [],
        )
        self.assertEqual(
            reach_mod.reached(paths, ["cmux-tui/vendor/smoltcp/src/lib.rs"]),
            ["cmux-tui/vendor/smoltcp/src/lib.rs"],
        )

    def test_a_crate_reached_through_another_crates_path_dependency(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "cmux-next-ios/rust/Cargo.toml": '[package]\nname = "phone-anchor"\nworkspace = "../../cmux-tui"\n',
                "cmux-next-ios/rust/crates/a/Cargo.toml": '[package]\nname = "a"\nworkspace = "../../../../cmux-tui"\n'
                                                       '[dependencies]\nb.workspace = true\n',
                "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["../cmux-next-ios/rust", "../cmux-next-ios/rust/crates/a"]\n'
                                  '[workspace.dependencies]\nb = { path = "../lib/b" }\n',
                "lib/Cargo.toml": '[workspace]\nmembers = ["b", "c"]\n[workspace.dependencies]\nc = { path = "c" }\n',
                "lib/b/Cargo.toml": '[package]\nname = "b"\n[dependencies]\nc.workspace = true\n',
                "lib/c/Cargo.toml": '[package]\nname = "c"\n',
                "lib/d/Cargo.toml": '[package]\nname = "d"\n',
            }
            for path, text in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text)
            paths = reach_mod.reach(root)
            self.assertIn("lib/c/", paths)
            self.assertIn("lib/Cargo.lock", paths)
            self.assertNotIn("lib/d/", paths)

    def test_a_joined_phone_anchor_reaches_phone_crates_and_included_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["../cmux-next-ios/rust", "../cmux-next-ios/rust/crates/a"]\n'
                                      '[workspace.dependencies]\nb = { path = "../lib/b" }\n',
                "cmux-tui/Cargo.lock": "",
                "cmux-tui/rust-toolchain.toml": "channel = 'stable'\n",
                "cmux-next-ios/rust/Cargo.toml": '[package]\nname = "phone-anchor"\nworkspace = "../../cmux-tui"\n',
                "cmux-next-ios/rust/crates/a/Cargo.toml": '[package]\nname = "a"\nworkspace = "../../../../cmux-tui"\n'
                                                       '[dependencies]\nb.workspace = true\n',
                "cmux-next-ios/rust/crates/a/src/lib.rs": 'include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "../../../backend/src/placement.ts"));\n',
                "cmux-next-ios/backend/src/placement.ts": "export const placement = true;\n",
                "lib/Cargo.toml": '[workspace]\nmembers = ["b", "c"]\n[workspace.dependencies]\nc = { path = "c" }\n',
                "lib/b/Cargo.toml": '[package]\nname = "b"\n[dependencies]\nc.workspace = true\n',
                "lib/c/Cargo.toml": '[package]\nname = "c"\n',
            }
            for path, text in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text)
            paths = reach_mod.reach(root)
            # Nested crates are represented by their containing reached directory.
            self.assertIn("cmux-next-ios/rust/", paths)
            self.assertIn("lib/c/", paths)
            self.assertIn("cmux-next-ios/backend/src/placement.ts", paths)

    def test_an_unloadable_manifest_compiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cmux-tui").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text('[workspace]\nmembers = []\na = 1\na = 1\n')
            done = subprocess.run([sys.executable, "-I", str(REACH), "--root", str(root), "--list"],
                                  capture_output=True, text=True)
            self.assertEqual((done.returncode, done.stdout.strip()), (2, "true"))


if __name__ == "__main__":
    unittest.main()
