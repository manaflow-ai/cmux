#!/usr/bin/env python3
"""The iPhone Rust workspace (cmux-next-ios/rust) is compiled on the merge the fast gates judge, and its result is
part of cmux-next/fast-gates, so a merger's fresh dispatch (the PR merged into feat-cmux-next's current tip) builds
it again.

Before: only ios-link-ffi-linux built it, on the push-time merge ref, and nothing a merger reruns; two PRs each green on
their own base broke the TestFlight archive together (#59215 + #58214 `RacePolicy`, #54075 + #50638
`dial::Connected`, #58500 + #56625 the `url` dependency). Each test here fails on that wiring.
"""
from __future__ import annotations

import importlib.util
import subprocess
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
        self.assertEqual(compile_step["working-directory"], "cmux-next-ios/rust")
        self.assertLess(names.index("Merge with the base"), steps.index(compile_step))
        # The workspace compiles in files from all over the tree (include_str!): no sparse checkout.
        checkout = steps[names.index("Checkout")]["with"]
        self.assertNotIn("sparse-checkout", checkout)

    def test_the_wire_manifest_assertion_runs_after_compile_on_the_merge(self):
        steps = jobs()["compile-ios-rust"]["steps"]
        compile_step = next(s for s in steps if "cargo test --locked --workspace --no-run" in s.get("run", ""))
        command = ("cargo test --locked --workspace --test wire_lockstep "
                   "manifest::mobile_link_manifest_is_current -- --exact")
        manifest_step = next(s for s in steps if command in s.get("run", "").splitlines())
        self.assertGreater(steps.index(manifest_step), steps.index(compile_step))
        self.assertEqual(manifest_step["working-directory"], compile_step["working-directory"])
        self.assertEqual(manifest_step["if"], compile_step["if"])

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


class Reach(unittest.TestCase):
    def test_the_runtime_wire_snapshot_routes_the_check(self):
        snapshot = "cmux-tui/spec/wire/mobile-link.json"
        paths = reach_mod.reach(ROOT)
        self.assertEqual(reach_mod.reached(paths, [snapshot]), [snapshot])

    def test_reach_covers_the_culprits_paths_and_not_unrelated_ones(self):
        paths = reach_mod.reach(ROOT)
        # #65536's culprit (cmux-cloud-handlers/src/wake_hint.rs, Hint) left the list when #73277 put the iPhone app
        # back to 2026-11-22: cmux-mobile-link-ffi no longer depends on cmux-cloud-handlers, so the iPhone Rust compile
        # does not reach it.
        culprits = ["cmux-tui/crates/cmux-braid-path/src/race.rs",                 # #59215 RacePolicy
                    "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",   # #56625, #60612
                    "cmux-next-ios/rust/crates/cmux-mobile-link/src/dial/mod.rs",  # #54075
                    "cmux-tui/Cargo.toml", "cmux-tui/rust-toolchain.toml",
                    "cmux-next-ios/backend/src/placement.ts"]                      # include_str! by cmux-region-pick
        self.assertEqual(reach_mod.reached(paths, culprits), culprits)
        self.assertEqual(reach_mod.reached(paths, ["webviews/src/app.ts", "cmux-tui/crates/acpmux/src/lib.rs",
                                                   "Packages/macOS/CmuxNext/Package.swift"]), [])

    def test_a_crate_reached_through_another_crates_path_dependency(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            files = {
                "cmux-next-ios/rust/Cargo.toml": '[workspace]\nmembers = ["crates/a"]\n'
                                                 '[workspace.dependencies]\nb = { path = "../../lib/b" }\n',
                "cmux-next-ios/rust/crates/a/Cargo.toml": '[package]\nname = "a"\n[dependencies]\nb.workspace = true\n',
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

    def test_an_unloadable_manifest_compiles(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cmux-next-ios/rust").mkdir(parents=True)
            (root / "cmux-next-ios/rust/Cargo.toml").write_text('[workspace]\nmembers = []\na = 1\na = 1\n')
            done = subprocess.run(["python3", "-I", str(REACH), "--root", str(root), "--list"],
                                  capture_output=True, text=True)
            self.assertEqual((done.returncode, done.stdout.strip()), (2, "true"))


if __name__ == "__main__":
    unittest.main()
