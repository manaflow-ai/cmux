#!/usr/bin/env python3
"""Must-invalidate cases: a one-file edit routes every downstream check that reads it, in every selector.

Leo, 2026-12-05: "Explicitly test cases where a small input change must invalidate downstream results."

Each case is one concrete file of this tree, edited alone, and the checks downstream of it that each change
selector must still route:

  - scripts/ci/ci_steps.py (ci/run's step table, ci/steps.toml + ci/steps.d/);
  - scripts/ci/affected_jobs.py (the Cargo crate graph behind cmux-tui-spec, -sdks, -windows-check, cmux-next);
  - scripts/ci/cmux_next_route.py (the CmuxNext tiers and Swift test targets, ci-target-graph.json);
  - scripts/ci/webviews_affected.py (the webviews import graph);
  - scripts/ci/affected_tests.py (the focused local plan).

Expectations come from the tree, not from the selectors: a test target that names a file in its sources, a crate
that depends on another by path, a step whose `run` reads a file. A selector that skips a downstream check here is
a stale result a pull request would ship green. A case a selector misses today is `expectedFailure` with the gap
spelled out (listed in the PR), so fixing the selector turns it into an unexpected success to promote.
"""

from __future__ import annotations

import os
import importlib.util
import json
import sys
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))


def _load(name: str):
    # By name, never by path: one module object per file, whichever test loads it first
    # (tests/test_script_module_loads.py).
    script = os.fspath(ROOT / "scripts" / "ci" / f"{name}.py")
    sys.path.insert(0, os.path.dirname(script))
    name = os.path.basename(script)[:-3]
    if "-" not in name:
        return importlib.import_module(name)
    canon = name.replace("-", "_")  # a hyphenated script has no import name: one canonical one
    if canon not in sys.modules:
        spec = importlib.util.spec_from_file_location(canon, script)
        module = importlib.util.module_from_spec(spec)
        sys.modules[canon] = module
        spec.loader.exec_module(module)
    return sys.modules[canon]


affected_jobs = _load("affected_jobs")
cmux_next_route = _load("cmux_next_route")
webviews_affected = _load("webviews_affected")
ci_steps = _load("ci_steps")
affected_tests = _load("affected_tests")

# affected_tests.plan redoes per-tree work on every call (about 20 s: every Python test's declared reads, and the CI
# jobs route). The tree does not change between cases, so the reads are read once per process; the CI-jobs list is
# left out (no case asserts on it: `jobs` asks affected_jobs directly).
_READS: dict = {}
_test_reads = affected_tests.focused_tests.test_reads


def _cached_reads(root, corpus, modules):
    if root not in _READS:
        _READS[root] = _test_reads(root, corpus, modules)
    return _READS[root]


affected_tests.focused_tests.test_reads = _cached_reads
affected_tests.ci_jobs = lambda root, base, head, files: []

# The rust-workspaces planner (.github/scripts/rust-workspaces.py) reads the tree's manifests and every workspace's
# literal reads on each call (about 4 s); loaded once here with its Tree and read_paths kept for the process. The
# plan for each case's files is still computed by the planner's own plan_paths.
_RUST: list = []


def _rust_workspaces(root, files):
    if not _RUST:
        spec = importlib.util.spec_from_file_location("cmux_rust_workspaces", ROOT / affected_tests.RUST_WORKSPACES)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        tree, reads, plain = module.Tree(ROOT), {}, module.Tree.read_paths

        def read_paths(directories, built_only=frozenset(), inner=frozenset()):
            key = (frozenset(directories), frozenset(built_only), frozenset(inner))
            if key not in reads:
                reads[key] = frozenset(plain(tree, directories, built_only, inner))
            return set(reads[key])

        tree.read_paths = read_paths
        module.Tree = lambda repo: tree
        _RUST.append(module)
    return {job["root"] for job in _RUST[0].plan_paths(root, files)}


affected_tests.rust_workspaces = _rust_workspaces

_TREE = affected_jobs.git_tree.GitTree(ROOT)
_TABLE = ci_steps.load()
_GRAPH = json.loads((ROOT / "Packages/macOS/CmuxNext/ci-target-graph.json").read_text())
_SELECTOR: list = []


def jobs(path: str) -> set[str]:
    route = affected_jobs.route(_TREE, [path])
    return {f"{Path(w).name}:{j}" for (w, j), run in route.run.items() if run}


def next_route(path: str) -> dict[str, str]:
    return cmux_next_route.outputs(cmux_next_route.route(ROOT, "pull_request", [path], set()))


def swift_targets(path: str) -> set[str] | str:
    out = next_route(path)["swift_targets"]
    return "all" if out == "all" else set(out.split())


def web_tests(path: str) -> set[str] | None:
    if not _SELECTOR:
        _SELECTOR.append(webviews_affected.Selector(ROOT))
    return _SELECTOR[0].select([path])[0]


def steps(path: str, pr_scope: bool = False) -> set[str]:
    return {s for routed in ci_steps.route(_TABLE, [path], pr_scope=pr_scope).values() for s in routed}


def plan_units(path: str) -> set[str]:
    return {u["name"] for u in affected_tests.plan(ROOT, "HEAD", "HEAD", [path], 1, False)["units"]}


def swift_tests_reaching(target: str) -> set[str]:
    """The CmuxNext test targets whose dependency closure (targets, in the committed graph) holds TARGET."""
    targets = _GRAPH["targets"]

    def closure(name: str, seen: set[str]) -> set[str]:
        for dep in targets.get(name, {}).get("targets", []):
            if dep not in seen:
                seen.add(dep)
                closure(dep, seen)
        return seen

    return {name for name, t in targets.items() if t.get("kind") == "test" and target in closure(name, set())}


def path_dependents(crate: str) -> set[str]:
    """The cmux-tui crates that depend on CRATE by path, directly or through `[workspace.dependencies]` (one hop;
    optional dependencies left out: a feature the CI jobs do not build, like cmux-rd-host's vp9 on cmux-codecs)."""
    workspace = tomllib.loads((ROOT / "cmux-tui/Cargo.toml").read_text()).get("workspace", {}).get("dependencies", {})
    out = set()
    for manifest in (ROOT / "cmux-tui/crates").glob("*/Cargo.toml"):
        data = tomllib.loads(manifest.read_text())
        deps = {**data.get("dependencies", {}), **data.get("dev-dependencies", {}), **data.get("build-dependencies", {})}
        for name, spec in deps.items():
            if not isinstance(spec, dict) or spec.get("optional"):
                continue
            if spec.get("workspace"):
                spec = workspace.get(name, {})
            if isinstance(spec, dict) and Path(spec.get("path", "")).name == crate:
                out.add(manifest.parent.name)
    return out


class GeneratedSchemas(unittest.TestCase):
    """A schema under schemas/ is read verbatim by tests in Swift, TypeScript and Rust."""

    def test_agent_bridge_contract_routes_its_swift_and_web_readers(self):
        path = "schemas/agent-bridge/contract.json"
        self.assertIn("CmuxNextAgentPaneTests", swift_targets(path))  # AgentBridgeContractTests.swift
        selected = web_tests(path)
        self.assertTrue(selected is None or "webviews/src/agent-session/acpmux/agentBridgeContract.test.ts" in selected)
        self.assertIn("generated-drift", steps(path))

    def test_attach_params_routes_its_swift_and_web_readers(self):
        path = "schemas/agent-pane/attach-params.json"
        self.assertIn("CmuxNextAgentPaneTests", swift_targets(path))  # AcpmuxPaneAttachParamsContractTests.swift
        selected = web_tests(path)
        self.assertTrue(selected is None or "webviews/test/agent-pane-attach-params-contract.test.ts" in selected)

    def test_cursor_visibility_vectors_route_the_swift_vector_tests(self):
        # Read by cmux-focus-core (Rust), CmuxNextAppTests/AgentCursorVisibilityVectorTests.swift and Package.swift.
        self.assertIn("CmuxNextAppTests", swift_targets("schemas/agent-cursor-visibility/vectors.json"))

    def test_pane_placement_vectors_route_the_ffi_workspace(self):
        # cmux-layout-reducer-ffi/tests/pane_placement.rs reads it; the crate is in the app FFI workspace.
        self.assertIn("workspace-cmux-tui-crates-cmux-app-ffi", plan_units("schemas/agent-pane-placement/vectors.json"))

    def test_openapi_routes_the_generated_sdk_check(self):
        # workers/cmux-vm/sdk/src/schema.d.ts is generated from it; the step checks the drift.
        self.assertIn("cmux-vm-sdk", steps("workers/cmux-vm/openapi.json"))
        self.assertIn("cmux-vm-sdk", steps("workers/cmux-vm/openapi.json", pr_scope=True))


class RustCrates(unittest.TestCase):
    """A crate edit reaches every crate built on it, including the FFI library Swift links."""

    def test_deep_leaf_crate_routes_its_dependents_jobs(self):
        routed = jobs("cmux-tui/crates/cmux-deadline/src/lib.rs")
        self.assertIn("cmux-next.yml:daemon-test", routed)
        self.assertTrue(any(j.startswith("cmux-tui-spec.yml:") for j in routed), routed)

    def test_leaf_under_the_app_ffi_routes_the_native_build(self):
        # cmux-app-ffi depends on cmux-config by path; the Swift app links libcmux_app_ffi (CCmuxAppFFI).
        self.assertIn("cmux-app-ffi", path_dependents("cmux-config"))
        for path in ("cmux-tui/crates/cmux-config/src/lib.rs", "cmux-tui/crates/cmux-config/Cargo.toml"):
            with self.subTest(path=path):
                self.assertEqual(next_route(path)["native"], "true")
                self.assertTrue(jobs(path))

    def test_a_dependency_routes_at_least_its_dependents_jobs(self):
        # Every affected_jobs job a dependent's edit runs, the dependency's edit runs too.
        for dep, user in (("cmux-config", "acpmux"), ("cmux-deadline", sorted(path_dependents("cmux-deadline"))[0])):
            with self.subTest(dep=dep, user=user):
                self.assertIn(user, path_dependents(dep))
                self.assertLessEqual(jobs(f"cmux-tui/crates/{user}/src/lib.rs"), jobs(f"cmux-tui/crates/{dep}/src/lib.rs"))
                # The Rust units only: a rule that maps the dependent's own source text to web/ tests (web-app)
                # reads that text, not what it builds.
                def rust(units: set[str]) -> set[str]:
                    return {u for u in units if u == "rust" or u.startswith(("workspace-", "native-"))}
                self.assertLessEqual(rust(plan_units(f"cmux-tui/crates/{user}/src/lib.rs")),
                                     rust(plan_units(f"cmux-tui/crates/{dep}/src/lib.rs")))

    def test_build_rs_routes_like_the_crates_source(self):
        # A build script is crate input: cmux-codecs/build.rs (the vp9 libvpx build) feeds what src/lib.rs feeds.
        for crate in ("cmux-codecs", "cmux-layout-reducer-ffi", "acpmux"):
            with self.subTest(crate=crate):
                base = f"cmux-tui/crates/{crate}"
                self.assertEqual(jobs(f"{base}/build.rs"), jobs(f"{base}/src/lib.rs"))
                self.assertEqual(plan_units(f"{base}/build.rs"), plan_units(f"{base}/src/lib.rs"))

    def test_cargo_lock_routes_every_cargo_job(self):
        routed = jobs("cmux-tui/Cargo.lock")
        self.assertIn("cmux-next.yml:daemon-test", routed)
        self.assertGreaterEqual(routed, jobs("cmux-tui/crates/cmux-deadline/src/lib.rs"))

    def test_app_ffi_lockfile_routes_the_native_build(self):
        # cmux-app-ffi is its own workspace with its own Cargo.lock: the library Swift links.
        self.assertEqual(next_route("cmux-tui/crates/cmux-app-ffi/Cargo.lock")["native"], "true")
        self.assertIn("workspace-cmux-tui-crates-cmux-app-ffi", plan_units("cmux-tui/crates/cmux-app-ffi/Cargo.lock"))


class NativeBindings(unittest.TestCase):
    def test_app_ffi_header_routes_the_native_build(self):
        # cbindgen writes include/cmux_home.h; the Swift side compiles against CCmuxAppFFI.
        for path in ("cmux-tui/crates/cmux-app-ffi/include/cmux_home.h", "cmux-tui/crates/cmux-app-ffi/cbindgen.toml"):
            with self.subTest(path=path):
                self.assertEqual(next_route(path)["native"], "true")
                self.assertIn("workspace-cmux-tui-crates-cmux-app-ffi", plan_units(path))


class SwiftPackages(unittest.TestCase):
    def test_package_resource_routes_every_test_target_using_the_package(self):
        path = "Packages/Shared/CmuxHomeRender/Sources/CmuxHomeRender/Resources/Localizable.xcstrings"
        users = {n for n, t in _GRAPH["targets"].items() if t.get("kind") == "test" and "CmuxHomeRender" in t.get("packages", [])}
        self.assertTrue(users)
        routed = swift_targets(path)
        self.assertTrue(routed == "all" or users <= routed, users - (set() if routed == "all" else routed))

    def test_target_routes_every_test_target_that_depends_on_it(self):
        for target, path in (
            ("CmuxNextAgentPermissions", "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPermissions/Model/PermissionKind.swift"),
            ("CmuxNextDesign", "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/AgentIdentityTone.swift"),
        ):
            with self.subTest(target=target):
                expected = swift_tests_reaching(target)
                self.assertTrue(expected)
                routed = swift_targets(path)
                self.assertTrue(routed == "all" or expected <= routed, sorted(expected - (set() if routed == "all" else routed)))


class Webviews(unittest.TestCase):
    def test_shared_module_routes_every_importing_test(self):
        selected = web_tests("webviews/src/cssEscape.ts")
        self.assertTrue(selected is None or len(selected) > 1)
        self.assertIn("web", plan_units("webviews/src/cssEscape.ts"))

    def test_manifest_and_lockfile_route_every_web_test(self):
        for path in ("webviews/package.json", "webviews/bun.lock"):
            with self.subTest(path=path):
                self.assertIsNone(web_tests(path))
                self.assertIn("webviews-typecheck", steps(path))


class ToolchainPins(unittest.TestCase):
    def test_rust_toolchain_routes_every_cargo_job_and_the_swift_tier(self):
        path = "cmux-tui/rust-toolchain.toml"
        self.assertGreaterEqual(jobs(path), jobs("cmux-tui/Cargo.lock"))
        self.assertEqual(next_route(path)["native"], "true")

    def test_xcode_pin_routes_every_swift_target(self):
        out = next_route(".xcode-version")
        self.assertEqual((out["full"], out["swift_targets"]), ("true", "all"))


if __name__ == "__main__":
    unittest.main()
