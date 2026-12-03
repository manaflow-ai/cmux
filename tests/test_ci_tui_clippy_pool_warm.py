"""cmux-tui-spec.yml's clippy job keeps a warm target on a cmux-runner-pool slot, behind a repo variable.

Set to 0 the job restores the stripped R2 build as before; unset (the default) or 1 a pool slot links its own
tree (scripts/ci/machine-channel-warm-target.sh pool-dir), and a run linked to it never saves to R2.
"""

from __future__ import annotations

import pathlib
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-spec.yml"


def clippy_steps() -> list[dict]:
    job = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["clippy"]
    return job["steps"]


def step(steps: list[dict], step_id: str) -> tuple[int, dict]:
    for index, item in enumerate(steps):
        if item.get("id") == step_id:
            return index, item
    raise AssertionError(f"no step with id {step_id}")


class ClippyPoolWarmTest(unittest.TestCase):
    def setUp(self) -> None:
        self.steps = clippy_steps()

    def test_on_unless_variable_is_0(self) -> None:
        _, locate = step(self.steps, "pool-warm")
        # #66772 reads a default-on switch through format('{0}', ...) so an unset variable compares as '' (on).
        self.assertIn("format('{0}', vars.CI_TUI_CLIPPY_POOL_WARM) != '0'", locate["if"])
        self.assertIn("startsWith(runner.name, 'cmux-runner-pool-')", locate["if"])
        self.assertTrue(locate.get("continue-on-error"))

    def test_hit_skips_rust_cache_and_r2_restore(self) -> None:
        for step_id in ("rust-cache", "r2-cargo-key"):
            _, item = step(self.steps, step_id)
            self.assertIn("steps.pool-warm.outputs.hit != 'true'", item["if"], step_id)

    def test_link_after_restores_before_clippy(self) -> None:
        link, _ = step(self.steps, "pool-link")
        for before in ("r2-cargo-target", "r2-cargo-registry", "rust-cache"):
            self.assertLess(step(self.steps, before)[0], link, before)
        self.assertLess(link, step(self.steps, "clippy")[0])

    def test_clippy_seed_reaches_a_cold_pool_slot(self) -> None:
        # The seed runs on every run without a recorded tree, before the link (which also links an empty tree).
        seed, item = step(self.steps, "clippy-seed")
        self.assertIn("steps.pool-warm.outputs.hit != 'true'", item["if"])
        self.assertNotIn("pool-link", item["if"])
        self.assertLess(step(self.steps, "pool-warm")[0], seed)
        self.assertLess(seed, step(self.steps, "rust-cache")[0])
        self.assertLess(seed, step(self.steps, "r2-cargo-key")[0])
        # Read under the seed's CARGO_HOME, kept for the job on a hit; a seeded run leaves the slot's tree alone.
        self.assertIn("cargo-home-prepare", item["run"])
        self.assertIn('CARGO_HOME="$want" CARGO_INCREMENTAL=0 bash scripts/ci/clippy-base-seed.sh restore', item["run"])
        self.assertIn('echo "CARGO_HOME=$want" >> "$GITHUB_ENV"', item["run"])
        _, link = step(self.steps, "pool-link")
        self.assertIn("steps.clippy-seed.outputs.dir == ''", link["if"])

    def test_linked_run_never_saves_to_r2(self) -> None:
        _, strip = step(self.steps, "r2-cargo-strip")
        self.assertIn("steps.pool-link.outputs.linked != 'true'", strip["if"])

    def test_record_then_release_last(self) -> None:
        names = [item.get("name", "") for item in self.steps]
        record = names.index("Record the pool warm clippy target")
        release = names.index("Release the pool warm clippy target")
        self.assertLess(record, release)
        self.assertEqual(release, len(names) - 1)
        self.assertGreater(record, names.index("visible-only frame work contracts"))


if __name__ == "__main__":
    unittest.main()
