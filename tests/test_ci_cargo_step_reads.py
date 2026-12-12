#!/usr/bin/env python3
"""The detector for scripts/ci/cargo_step_reads.py: each cargo step's ci/steps.d/NAME.reads matches the crate graph at
HEAD, and a one-file edit to what a step really compiles routes it (a deep dependency, a vendored patch, an included
file outside the crate, the lockfile, the toolchain, the step's own scripts and list), while an edit to a crate the
step never builds does not route acpmux-skew-matrix, the one step whose inputs this narrowed (it was `cmux-tui/**`).
"""
from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cargo_step_reads  # noqa: E402
import ci_steps  # noqa: E402

# Shared by every cargo step: the workspace's own pins.
PINS = ["cmux-tui/Cargo.lock", "cmux-tui/Cargo.toml", "cmux-tui/rust-toolchain.toml", ".cargo/config.toml",
        "cmux-tui/.cargo/config.toml"]

MUST_ROUTE = {
    "acpmux-skew-matrix": PINS + [
        "cmux-tui/crates/acpmux/src/lib.rs",
        "cmux-tui/crates/cmux-tui/src/main.rs",
        "cmux-tui/crates/acpmux-core/src/lib.rs",           # a path dependency of acpmux
        "cmux-tui/crates/cmux-config/src/lib.rs",
        "cmux-tui/vendor/crossterm/src/lib.rs",              # [patch.crates-io]
        "cmux-tui/vendor/smoltcp/src/lib.rs",
        "ghostty-next",                                      # the submodule a build script compiles
        "cmux-tui/crates/acpmux/tests/fake_agent.py",        # the matrix's stand-in agent
        "scripts/cmux-next/acpmux-skew-matrix.py",
        "scripts/cmux-next/rust-live.py",
        "scripts/ci/cmux-tui-test-target.sh",
        "tests/test_acpmux_skew_matrix.py",
        "ci/steps.d/acpmux-skew-matrix.toml",
        "ci/steps.d/acpmux-skew-matrix.reads",
    ],
    "acpmux-icount": PINS + [
        "cmux-tui/crates/acpmux/benches/icount.rs",
        "cmux-tui/crates/acpmux-core/src/lib.rs",            # 3 of 114 crates were listed by hand
        "cmux-tui/crates/ghostty-vt/src/lib.rs",             # on only with features another member turns on
        "cmux-tui/crates/acpmux/spec/acpmux-abi.compat.json",  # include_bytes!, once ignored
        "cmux-tui/crates/acpmux/skills/agents/SKILL.md",     # include_str!, once ignored
        "cmux-tui/vendor/smoltcp/src/lib.rs",
        "ci/steps.d/acpmux-icount.reads",
    ],
    "cmux-next-idle-wakeups": PINS + [
        "cmux-tui/crates/cmux-tui/tests/it/idle_wakeups.rs",
        "cmux-tui/crates/cmux-tui-hooks/src/lib.rs",         # a package the gate names beside cmux-tui
        "cmux-tui/crates/acpmux/skills/agents/SKILL.md",     # include_str!, once ignored (crates/**/*.md)
        "cmux-tui/vendor/terminput-crossterm/src/lib.rs",
        "scripts/ci/cmux-next-member-tests.sh",
        "scripts/ci/cmux-next-daemon-test-packages.sh",
        "ci/steps.d/cmux-next-idle-wakeups.reads",
    ],
    "agent-pane-real-acpmux": PINS + [
        "cmux-tui/crates/cmux-proxy/src/lib.rs",             # missing from the hand list
        "cmux-tui/crates/cmux-braid-carrier/src/lib.rs",
        "webviews/src/main.tsx",
        "ci/steps.d/agent-pane-real-acpmux.reads",
    ],
    "ios-matrix-protocol": [
        "cmux-next-ios/rust/Cargo.lock",
        "cmux-next-ios/rust/rust-toolchain.toml",
        "cmux-next-ios/rust/crates/cmux-mobile-host/src/lib.rs",
        "cmux-tui/crates/cmux-egress/src/lib.rs",            # a cmux-tui crate its manifest names, once unlisted
        "cmux-tui/crates/cmux-scope/src/lib.rs",             # behind an optional feature of cmux-build-space
        "cmux-tui/crates/cmux-rd-engine/src/lib.rs",
        "cmux-tui/vendor/smoltcp/src/lib.rs",                # its own [patch.crates-io]
        "cmux-tui/crates/acpmux/data/protected-folders.json",  # include_str! from outside its workspace
        "cmux-next-ios/backend/src/placement.ts",
        "scripts/ci/ios_reliability_matrix.py",
        "ci/steps.d/ios-matrix-protocol.reads",
    ],
}

# acpmux-skew-matrix builds two binaries: a crate neither links, a dependency's tests and the workspace's other
# members' docs reach neither.
MUST_NOT_ROUTE = {
    "acpmux-skew-matrix": [
        "cmux-tui/crates/acpmux-core/tests/new_test.rs",
        "cmux-tui/crates/acpmux-core/benches/new_bench.rs",
        "cmux-tui/crates/cmux-wasm-not-a-crate/src/lib.rs",
        "cmux-tui/docs/notes.md",
    ],
}


class CargoStepReadsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.table = ci_steps.load()

    def test_every_reads_file_matches_the_crate_graph(self) -> None:
        run = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/ci/cargo_step_reads.py"), "--check"],
                             capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, run.stderr)

    def test_every_reads_file_is_its_steps_inputs_from(self) -> None:
        files = cargo_step_reads.files(ROOT)
        self.assertGreaterEqual(len(files), len(MUST_ROUTE))
        for path in files:
            name = path.name.removesuffix(cargo_step_reads.SUFFIX)
            with self.subTest(step=name):
                self.assertIn(name, self.table.steps)
                self.assertEqual(self.table.steps[name].inputs_from, path.relative_to(ROOT).as_posix())

    def test_a_one_file_edit_to_what_a_step_compiles_routes_it(self) -> None:
        for name, paths in MUST_ROUTE.items():
            step = self.table.steps[name]
            for path in paths:
                with self.subTest(step=name, path=path):
                    self.assertTrue(ci_steps.routed(step, [path]), f"{path} does not route {name}")

    def test_an_edit_the_build_never_reads_leaves_the_narrowed_step(self) -> None:
        for name, paths in MUST_NOT_ROUTE.items():
            step = self.table.steps[name]
            for path in paths:
                with self.subTest(step=name, path=path):
                    self.assertFalse(ci_steps.routed(step, [path]), f"{path} routes {name}")

    def test_a_crate_outside_the_closure_does_not_route_the_skew_matrix(self) -> None:
        reads = (ROOT / "ci/steps.d/acpmux-skew-matrix.reads").read_text(encoding="utf-8").splitlines()
        listed = {line.removesuffix("/**") for line in reads if line and not line.startswith("#")}
        crates = sorted(p.parent.relative_to(ROOT).as_posix() for p in (ROOT / "cmux-tui/crates").glob("*/Cargo.toml"))
        outside = [c for c in crates if c not in listed and not any(entry.startswith(c + "/") for entry in listed)]
        self.assertTrue(outside, "the skew matrix's closure holds every cmux-tui crate: this check checks nothing")
        step = self.table.steps["acpmux-skew-matrix"]
        for crate in outside[:20]:
            with self.subTest(crate=crate):
                self.assertFalse(ci_steps.routed(step, [f"{crate}/src/lib.rs"]))

    def test_a_header_with_no_crates_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            cargo_step_reads.header("# binaries: true\n" + cargo_step_reads.MARK + "\n")


if __name__ == "__main__":
    unittest.main()
