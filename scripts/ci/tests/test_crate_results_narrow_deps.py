#!/usr/bin/env python3
"""Hermetic tests for crate_results.py dependency test/bench/example, cfg(test), and transitive dev-dep narrowing."""

from __future__ import annotations

import hashlib
import io
from pathlib import Path
import sys
import unittest


ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import crate_results  # noqa: E402


def make_ws(tree: dict[str, str]) -> crate_results.Workspace:
    files = {
        path: ("100644", hashlib.sha1(text.encode("utf-8")).hexdigest())
        for path, text in tree.items()
    }
    encoded = {path: text.encode("utf-8") for path, text in tree.items()}
    return crate_results.Workspace(files, encoded.get)


class CrateResultsNarrowDepsTests(unittest.TestCase):
    BASE_TREE = {
        "cmux-tui/Cargo.toml": (
            '[workspace]\nmembers = ["crates/app", "crates/dep", "crates/devonly", "crates/directdev"]\n'
            '[workspace.dependencies]\n'
            'dep = { path = "crates/dep" }\n'
            'devonly = { path = "crates/devonly" }\n'
            'directdev = { path = "crates/directdev" }\n'
        ),
        "cmux-tui/Cargo.lock": "# lock\n",
        "cmux-tui/crates/app/Cargo.toml": (
            '[package]\nname = "app"\n'
            '[dependencies]\ndep = { workspace = true }\n'
            '[dev-dependencies]\ndirectdev = { workspace = true }\n'
        ),
        "cmux-tui/crates/app/src/lib.rs": 'pub fn app() { dep::dep(); }\n',
        "cmux-tui/crates/app/tests/it.rs": (
            'const FIX: &str = include_str!("../../dep/tests/fixtures/shared.json");\n'
            '#[test] fn cmux_next_app() { let _ = FIX; }\n'
        ),
        "cmux-tui/crates/app/benches/perf.rs": 'const B: &str = include_str!("../../../../bench_only/data.txt");\n',
        "cmux-tui/crates/app/examples/demo.rs": 'const E: &str = include_str!("../../../../example_only/data.txt");\n',
        "cmux-tui/crates/dep/Cargo.toml": (
            '[package]\nname = "dep"\n'
            '[dev-dependencies]\ndevonly = { workspace = true }\n'
        ),
        "cmux-tui/crates/dep/src/lib.rs": (
            'pub fn dep() {}\n'
            'mod helper;\n'
            '#[cfg(test)]\nmod unit_tests;\n'
            '#[cfg(all(test, unix))]\nmod gated_dir;\n'
            'mod inner_only;\n'
        ),
        "cmux-tui/crates/dep/src/helper.rs": 'const H: &str = include_str!("../../../../dep_runtime/data.txt");\n',
        "cmux-tui/crates/dep/src/unit_tests.rs": 'const U: &str = include_str!("../../../../dep_src_test_only/data.txt");\n',
        "cmux-tui/crates/dep/src/gated_dir/sub.rs": 'const G: &str = include_str!("../../../../../dep_gated_dir_only/data.txt");\n',
        "cmux-tui/crates/dep/src/inner_only.rs": '#![cfg(test)]\nconst I: &str = include_str!("../../../../dep_inner_only/data.txt");\n',
        "cmux-tui/crates/dep/tests/swift_parity.rs": 'const S: &str = include_str!("../../../../swift_tree/App.swift");\n',
        "cmux-tui/crates/dep/tests/fixtures/shared.json": '{"ok": true}\n',
        "cmux-tui/crates/dep/benches/b.rs": 'const DB: &str = include_str!("../../../../dep_bench_only/data.txt");\n',
        "cmux-tui/crates/dep/examples/ex.rs": 'const DE: &str = include_str!("../../../../dep_example_only/data.txt");\n',
        "cmux-tui/crates/devonly/Cargo.toml": '[package]\nname = "devonly"\n',
        "cmux-tui/crates/devonly/src/lib.rs": 'const D: &str = include_str!("../../../../transitive_dev_only/data.txt");\n',
        "cmux-tui/crates/directdev/Cargo.toml": '[package]\nname = "directdev"\n',
        "cmux-tui/crates/directdev/src/lib.rs": 'pub fn directdev() {}\n',
        "swift_tree/App.swift": "struct App {}\n",
        "dep_runtime/data.txt": "r\n",
        "dep_src_test_only/data.txt": "u\n",
        "dep_gated_dir_only/data.txt": "g\n",
        "dep_inner_only/data.txt": "i\n",
        "dep_bench_only/data.txt": "db\n",
        "dep_example_only/data.txt": "de\n",
        "bench_only/data.txt": "b\n",
        "example_only/data.txt": "e\n",
        "transitive_dev_only/data.txt": "td\n",
    }

    def test_dep_tests_benches_examples_cfg_test_and_transitive_dev_deps_are_excluded(self) -> None:
        ws = make_ws(self.BASE_TREE)
        app = "cmux-tui/crates/app"
        dep = "cmux-tui/crates/dep"
        app_inputs = set(ws.inputs(app))

        # Closure includes app + dep + app's direct dev-dep, NOT dep's dev-dep (devonly).
        self.assertEqual(ws.closure(app), ["cmux-tui/crates/app", "cmux-tui/crates/dep", "cmux-tui/crates/directdev"])

        # Runtime dep files and their escapes stay included.
        self.assertIn("cmux-tui/crates/dep/src/lib.rs", app_inputs)
        self.assertIn("cmux-tui/crates/dep/src/helper.rs", app_inputs)
        self.assertIn("dep_runtime/data.txt", app_inputs)
        self.assertIn("cmux-tui/crates/directdev/src/lib.rs", app_inputs)

        # Target crate's own tests and cross-crate fixture include_str! stay included!
        self.assertIn("cmux-tui/crates/app/tests/it.rs", app_inputs)
        self.assertIn("cmux-tui/crates/dep/tests/fixtures/shared.json", app_inputs)

        # Dependency test/bench/example files, proven cfg(test) src modules, target benches/examples,
        # transitive dev-deps, and all of their escapes are excluded from app's key!
        for excluded in (
            "cmux-tui/crates/dep/tests/swift_parity.rs",
            "swift_tree/App.swift",
            "cmux-tui/crates/dep/benches/b.rs",
            "dep_bench_only/data.txt",
            "cmux-tui/crates/dep/examples/ex.rs",
            "dep_example_only/data.txt",
            "cmux-tui/crates/dep/src/unit_tests.rs",
            "dep_src_test_only/data.txt",
            "cmux-tui/crates/dep/src/gated_dir/sub.rs",
            "dep_gated_dir_only/data.txt",
            "cmux-tui/crates/dep/src/inner_only.rs",
            "dep_inner_only/data.txt",
            "cmux-tui/crates/app/benches/perf.rs",
            "bench_only/data.txt",
            "cmux-tui/crates/app/examples/demo.rs",
            "example_only/data.txt",
            "cmux-tui/crates/devonly/src/lib.rs",
            "transitive_dev_only/data.txt",
        ):
            self.assertNotIn(excluded, app_inputs, f"unexpectedly included in app inputs: {excluded}")
            self.assertFalse(ws.reaches(app, [excluded]), f"app unexpectedly reached by: {excluded}")

        # Meanwhile dep itself STILL includes its own tests, cfg(test) src modules, and dev-deps!
        dep_inputs = set(ws.inputs(dep))
        for kept_for_dep in (
            "cmux-tui/crates/dep/tests/swift_parity.rs",
            "swift_tree/App.swift",
            "cmux-tui/crates/dep/src/unit_tests.rs",
            "dep_src_test_only/data.txt",
            "cmux-tui/crates/dep/src/gated_dir/sub.rs",
            "dep_gated_dir_only/data.txt",
            "cmux-tui/crates/dep/src/inner_only.rs",
            "dep_inner_only/data.txt",
            "cmux-tui/crates/devonly/src/lib.rs",
            "transitive_dev_only/data.txt",
        ):
            self.assertIn(kept_for_dep, dep_inputs, f"dep must keep its own input: {kept_for_dep}")
            self.assertTrue(ws.reaches(dep, [kept_for_dep]), f"dep must be reached by: {kept_for_dep}")

    def test_reaches_is_never_weaker_than_crate_key(self) -> None:
        ws_base = make_ws(self.BASE_TREE)
        ctx = {"step": {}, "machine": {}}
        app = "cmux-tui/crates/app"
        base_key = crate_results.crate_key(ws_base, app, "app", ["--lib"], ["it"], ctx)

        for changed_path in (
            "cmux-tui/crates/dep/tests/swift_parity.rs",
            "swift_tree/App.swift",
            "cmux-tui/crates/dep/src/unit_tests.rs",
            "dep_src_test_only/data.txt",
            "cmux-tui/crates/devonly/src/lib.rs",
            "cmux-tui/crates/dep/tests/fixtures/shared.json",
            "cmux-tui/crates/dep/src/helper.rs",
            "dep_runtime/data.txt",
        ):
            tree2 = dict(self.BASE_TREE)
            tree2[changed_path] = tree2[changed_path] + "// edited\n"
            ws2 = make_ws(tree2)
            key2 = crate_results.crate_key(ws2, app, "app", ["--lib"], ["it"], ctx)
            reached = ws2.reaches(app, [changed_path])
            if not reached:
                self.assertEqual(key2, base_key, f"key moved for unreached path {changed_path}")
            else:
                self.assertNotEqual(key2, base_key, f"key did not move for reached path {changed_path}")

    def test_ambiguous_mod_declared_both_gated_and_ungated_fails_closed(self) -> None:
        tree = dict(self.BASE_TREE)
        # Declare unit_tests BOTH with #[cfg(test)] and ungated -> must NOT be excluded (fail-closed).
        tree["cmux-tui/crates/dep/src/lib.rs"] += "pub mod unit_tests;\n"
        ws = make_ws(tree)
        app_inputs = set(ws.inputs("cmux-tui/crates/app"))
        self.assertIn("cmux-tui/crates/dep/src/unit_tests.rs", app_inputs)
        self.assertIn("dep_src_test_only/data.txt", app_inputs)
        self.assertTrue(ws.reaches("cmux-tui/crates/app", ["cmux-tui/crates/dep/src/unit_tests.rs"]))



    def test_dep_cfg_test_path_attr_and_nested_fixed_point(self):
        tree = dict(self.BASE_TREE)
        tree["Packages/macOS/App/A.swift"] = "struct A {}\n"
        tree["webviews/src/app.ts"] = "export const x = 1;\n"
        tree["docs/guide.md"] = "# guide\n"
        tree["cmux-tui/crates/dep/src/lib.rs"] = (
            'pub fn d() -> i32 { 1 }\n'
            '#[cfg(test)]\n'
            '#[path = "lib_tests.rs"]\n'
            'mod tests;\n'
            '#[path = "rev_tests.rs"]\n'
            '#[cfg(test)]\n'
            'mod rev;\n'
        )
        tree["cmux-tui/crates/dep/src/lib_tests.rs"] = (
            '#[path = "nested_tests.rs"]\n'
            'mod nested;\n'
            'const _: &str = include_str!("../../../../Packages/macOS/App/A.swift");\n'
        )
        tree["cmux-tui/crates/dep/src/nested_tests.rs"] = (
            'const _: &str = include_str!("../../../../webviews/src/app.ts");\n'
        )
        tree["cmux-tui/crates/dep/src/rev_tests.rs"] = (
            'const _: &str = include_str!("../../../../docs/guide.md");\n'
        )
        ws = make_ws(tree)
        app = "cmux-tui/crates/app"
        dep = "cmux-tui/crates/dep"
        app_inputs = set(ws.inputs(app))
        dep_inputs = set(ws.inputs(dep))
        for excluded in (
            "cmux-tui/crates/dep/src/lib_tests.rs",
            "cmux-tui/crates/dep/src/nested_tests.rs",
            "cmux-tui/crates/dep/src/rev_tests.rs",
            "Packages/macOS/App/A.swift",
            "webviews/src/app.ts",
            "docs/guide.md",
        ):
            self.assertNotIn(excluded, app_inputs, excluded)
            self.assertIn(excluded, dep_inputs, excluded)
            self.assertFalse(ws.reaches(app, [excluded]), excluded)
            self.assertTrue(ws.reaches(dep, [excluded]), excluded)

    def test_dep_ungated_path_or_include_stays_included_fail_closed(self):
        tree = dict(self.BASE_TREE)
        tree["cmux-tui/crates/dep/src/lib.rs"] = (
            '#[cfg(test)] #[path = "shared.rs"] mod t1;\n'
            '#[path = "shared.rs"] mod live;\n'
            '#[cfg(test)] #[path = "inc.rs"] mod t2;\n'
            'include!("inc.rs");\n'
        )
        tree["cmux-tui/crates/dep/src/shared.rs"] = "pub fn s() {}\n"
        tree["cmux-tui/crates/dep/src/inc.rs"] = "pub fn i() {}\n"
        ws = make_ws(tree)
        app = "cmux-tui/crates/app"
        app_inputs = set(ws.inputs(app))
        self.assertIn("cmux-tui/crates/dep/src/shared.rs", app_inputs)
        self.assertIn("cmux-tui/crates/dep/src/inc.rs", app_inputs)
        self.assertTrue(ws.reaches(app, ["cmux-tui/crates/dep/src/shared.rs"]))
        self.assertTrue(ws.reaches(app, ["cmux-tui/crates/dep/src/inc.rs"]))

    def test_dep_binary_targets_excluded_when_lib_present(self):
        tree = dict(self.BASE_TREE)
        tree["Packages/macOS/App/A.swift"] = "struct A {}\n"
        tree["webviews/src/app.ts"] = "export const x = 1;\n"
        tree["cmux-tui/crates/dep/src/main.rs"] = (
            'fn main() { let _ = include_str!("../../../../Packages/macOS/App/A.swift"); }\n'
        )
        tree["cmux-tui/crates/dep/src/bin/tool.rs"] = (
            'fn main() { let _ = include_str!("../../../../../webviews/src/app.ts"); }\n'
        )
        ws = make_ws(tree)
        app = "cmux-tui/crates/app"
        dep = "cmux-tui/crates/dep"
        app_inputs = set(ws.inputs(app))
        dep_inputs = set(ws.inputs(dep))
        for p in (
            "cmux-tui/crates/dep/src/main.rs",
            "cmux-tui/crates/dep/src/bin/tool.rs",
            "Packages/macOS/App/A.swift",
            "webviews/src/app.ts",
        ):
            self.assertNotIn(p, app_inputs, p)
            self.assertIn(p, dep_inputs, p)
            self.assertFalse(ws.reaches(app, [p]), p)
        # Deleted bin file of a lib dep does not reach downstream either.
        self.assertFalse(ws.reaches(app, ["cmux-tui/crates/dep/src/bin/deleted.rs"]))

    def test_dep_bin_kept_when_no_lib_or_custom_lib_path(self):
        tree = dict(self.BASE_TREE)
        del tree["cmux-tui/crates/dep/src/lib.rs"]
        tree["cmux-tui/crates/dep/Cargo.toml"] = (
            '[package]\nname = "dep"\n[lib]\npath = "src/main.rs"\n'
        )
        tree["cmux-tui/crates/dep/src/main.rs"] = "pub fn entry() {}\n"
        ws = make_ws(tree)
        app = "cmux-tui/crates/app"
        self.assertIn("cmux-tui/crates/dep/src/main.rs", set(ws.inputs(app)))
        self.assertTrue(ws.reaches(app, ["cmux-tui/crates/dep/src/main.rs"]))

    def test_non_path_climb_literals_do_not_cross_product_siblings(self):
        tree = dict(self.BASE_TREE)
        tree["cmux-tui/Cargo.toml"] = (
            '[workspace]\nmembers = ["crates/app", "crates/dep", "crates/sibling"]\n'
            '[workspace.dependencies]\ndep = { path = "crates/dep" }\n'
            'directdev = { path = "crates/directdev" }\n'
        )
        tree["cmux-tui/crates/sibling/Cargo.toml"] = '[package]\nname = "sibling"\n'
        tree["cmux-tui/crates/sibling/src/lib.rs"] = "pub fn sib() {}\n"
        tree["cmux-tui/crates/dep/src/lib.rs"] = (
            'pub const NAME: &str = "sibling";\n'
            'pub fn ok(name: &str) -> bool {\n'
            '    !matches!(name, "." | ".." | ".git")\n'
            '        && name.strip_prefix("../").is_none()\n'
            '        && name != ".."\n'
            '        && name == ".."\n'
            '}\n'
        )
        ws = make_ws(tree)
        app = "cmux-tui/crates/app"
        self.assertNotIn("cmux-tui/crates/sibling/src/lib.rs", set(ws.inputs(app)))
        self.assertFalse(ws.reaches(app, ["cmux-tui/crates/sibling/src/lib.rs"]))

        # Real path climb still pulls the sibling crate!
        tree2 = dict(tree)
        tree2["cmux-tui/crates/dep/src/lib.rs"] = (
            'pub fn p() { let _ = std::path::Path::new("..").join("sibling"); }\n'
        )
        ws2 = make_ws(tree2)
        self.assertIn("cmux-tui/crates/sibling/src/lib.rs", set(ws2.inputs(app)))
        self.assertTrue(ws2.reaches(app, ["cmux-tui/crates/sibling/src/lib.rs"]))

    def test_preceding_attrs_matches_regex_without_backtracking_and_escapes_cache_survives_reaches(self):
        # Stacked attributes before non-mod items must match identically to ATTR_MOD_RE in linear time.
        stacked = "".join(f'#[allow(dead_code, clippy::all, reason = "r{i}")]\n' for i in range(40))
        src = (
            stacked
            + "pub struct S;\n"
            + '#[cfg(test)]\n#[path = "custom_t.rs"]\npub(crate) mod t;\n'
            + '#[cfg(test)]\n// comment breaks attribute run\nmod live_mod;\n'
            + 'mod plain;\n'
        )
        fast_matches = [
            (crate_results._preceding_attrs(src, m.start()), m.group(1))
            for m in crate_results.MOD_DECL_RE.finditer(src)
        ]
        self.assertEqual(
            fast_matches,
            [
                ('#[cfg(test)]\n#[path = "custom_t.rs"]\n', "t"),
                ("", "live_mod"),
                ("", "plain"),
            ],
        )

        # Normal reaches() (no deleted paths) preserves _escapes cache across crates;
        # deleted-path reaches() uses an isolated cache and restores normal _escapes afterward.
        ws = make_ws(self.BASE_TREE)
        app = "cmux-tui/crates/app"
        dep = "cmux-tui/crates/dep"
        self.assertFalse(ws.reaches(app, ["cmux-tui/crates/dep/tests/swift_parity.rs"]))
        cached_count = len(ws._escapes)
        self.assertGreater(cached_count, 0)
        self.assertFalse(ws.reaches(app, ["cmux-tui/crates/dep/tests/deleted_test.rs"]))
        self.assertEqual(len(ws._escapes), cached_count)
        self.assertTrue(ws.reaches(dep, ["cmux-tui/crates/dep/tests/deleted_test.rs"]))
        self.assertEqual(len(ws._escapes), cached_count)


if __name__ == "__main__":
    unittest.main()
