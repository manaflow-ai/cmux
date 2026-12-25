#!/usr/bin/env python3
"""Keep pool-build-path.yml pull_request.paths aligned with cmux-app-ffi's Cargo reach."""
from __future__ import annotations

import importlib.util
import unittest
from pathlib import Path

from functools import lru_cache

import yaml

ROOT = Path(__file__).resolve().parents[1]
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
WORKFLOW = ROOT / ".github" / "workflows" / "pool-build-path.yml"


@lru_cache(maxsize=16)
def _load_yaml(path: Path) -> dict:
    return yaml.load(path.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)


FFI_ROOT = "cmux-tui/crates/cmux-app-ffi"


def load_rust_workspaces():
    spec = importlib.util.spec_from_file_location(
        "rust_workspaces_for_pool_build_path", ROOT / ".github" / "scripts" / "rust-workspaces.py"
    )
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


class PoolBuildPathScopeTests(unittest.TestCase):
    def test_pull_request_paths_cover_cmux_app_ffi_reach_and_skip_unrelated_crates(self) -> None:
        doc = _load_yaml(WORKFLOW)
        on_block = doc.get("on") or doc.get(True) or {}
        paths = set(on_block["pull_request"]["paths"])
        self.assertNotIn("cmux-tui/crates/**", paths, "keep pool-build-path.yml scoped to cmux-app-ffi's reach")

        rw = load_rust_workspaces()
        tree = rw.Tree(ROOT)
        reach = tree.reach(FFI_ROOT)
        missing = sorted(f"{d}/**" for d in reach if f"{d}/**" not in paths)
        self.assertEqual(missing, [], f"pool-build-path.yml paths missing cmux-app-ffi dependencies: {missing}")

        # Verify unrelated crates (when present in checkout) are not matched.
        for unrelated in ("cmux-tui/crates/acpmux/**", "cmux-tui/crates/cmux-tui/**"):
            self.assertNotIn(unrelated, paths)

    def test_checkout_uses_sparse_checkout(self) -> None:
        doc = _load_yaml(WORKFLOW)
        steps = doc["jobs"]["app-ffi"]["steps"]
        checkout = next(s for s in steps if str(s.get("uses", "")).startswith("actions/checkout@"))
        with_ = checkout.get("with") or {}
        sparse = str(with_.get("sparse-checkout", ""))
        for required in (
            "cmux-tui",
            "Resources/sidebar-looks",
            "Resources/theme-files",
            "art",
            "docs/mdm",
            "plans/cmux-next/spec-proposals/visuals",
            "schemas",
            "scripts/measure/screen-stream-eval",
        ):
            self.assertIn(required, sparse)
        self.assertTrue(with_.get("sparse-checkout-cone-mode"))

    def test_plan_scopes_to_ffi_root_in_sparse_checkout(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn('rust-workspaces.py plan "$ROOT" --base "$base" --own-only', text)

        rw = load_rust_workspaces()
        # Simulate a sparse checkout where unrelated workspaces (e.g. Native/OptChat/chief-turn)
        # are not materialized: planning only FFI_ROOT must not KeyError on missing roots.
        planned = rw.plan_paths(ROOT, [f"{FFI_ROOT}/src/lib.rs"], own_only=True, only_root=FFI_ROOT)
        self.assertEqual([j["root"] for j in planned], [FFI_ROOT])
        skipped = rw.plan_paths(ROOT, ["README.md"], own_only=True, only_root=FFI_ROOT)
        self.assertEqual(skipped, [])

    def test_pool_build_path_and_intro_walk_route_through_step_table(self) -> None:
        import sys

        if str(ROOT / "scripts" / "ci") not in sys.path:
            sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import ci_steps  # noqa: PLC0415

        table = ci_steps.load()
        cases = (
            (
                "pool-build-path",
                "pool-build-path.yml",
                f"{FFI_ROOT}/src/lib.rs",
                "webviews/scripts/intro-walk.mjs",
            ),
            (
                "intro-walk-check",
                "intro-walk-check.yml",
                "webviews/scripts/intro-walk.mjs",
                f"{FFI_ROOT}/src/lib.rs",
            ),
        )
        for step_name, wf_name, hit, miss in cases:
            with self.subTest(step=step_name):
                self.assertIn(step_name, table.steps)
                step = table.steps[step_name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "push")
                self.assertTrue(step.land_gate)
                self.assertFalse(step.pr_scope)
                self.assertIn(step_name, ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
                self.assertNotIn(step_name, ci_steps.nightly_gate_steps(table, [miss], ["linux"]))
                wf = _load_yaml(ROOT / ".github" / "workflows" / wf_name)
                on_block = wf.get("on") or wf.get(True) or {}
                self.assertEqual(on_block["pull_request"].get("branches-ignore"), ["feat-cmux-next", "main"])


if __name__ == "__main__":
    unittest.main()
