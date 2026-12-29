"""Bit-exactness and performance-regression tests for cmux_next_route.py and cargo_test_verdict.py."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "ci"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import cargo_test_verdict as verdict  # noqa: E402
import cmux_next_route as router  # noqa: E402
import git_tree  # noqa: E402


def _git_env() -> dict[str, str]:
    env = dict(os.environ)
    for k in list(env):
        if k.startswith("GIT_"):
            env.pop(k, None)
    env.update(
        GIT_AUTHOR_NAME="test",
        GIT_AUTHOR_EMAIL="test@example.com",
        GIT_COMMITTER_NAME="test",
        GIT_COMMITTER_EMAIL="test@example.com",
        GIT_CONFIG_NOSYSTEM="1",
        GIT_CONFIG_GLOBAL="/dev/null",
        LC_ALL="C",
    )
    return env


def _init_repo(repo: Path, files: dict[str, str | bytes], symlinks: dict[str, str] | None = None) -> str:
    repo.mkdir(parents=True, exist_ok=True)
    for rel, content in files.items():
        dst = repo / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(content, bytes):
            dst.write_bytes(content)
        else:
            dst.write_text(content, encoding="utf-8")
    for rel, target in (symlinks or {}).items():
        dst = repo / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.symlink_to(target)
    env = _git_env()
    subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True, env=env, capture_output=True)
    subprocess.run(["git", "-C", str(repo), "add", "."], check=True, env=env, capture_output=True)
    subprocess.run(["git", "-C", str(repo), "commit", "-qm", "init"], check=True, env=env, capture_output=True)
    return subprocess.check_output(["git", "-C", str(repo), "rev-parse", "HEAD"], text=True, env=env).strip()


class CargoTestVerdictFastPathTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ctv-fast-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=False))

    def test_crate_inputs_and_tested_crate_inputs_sparse_symlinks_and_cache(self) -> None:
        repo = self.tmp / "repo"
        _init_repo(
            repo,
            {
                "cmux-tui/Cargo.toml": (
                    '[workspace]\nmembers = ["crates/app", "crates/core", "crates/opt"]\n'
                    '[workspace.dependencies]\n'
                    'core = { path = "crates/core" }\n'
                    'opt = { path = "crates/opt" }\n'
                ),
                "cmux-tui/crates/app/Cargo.toml": (
                    '[package]\nname = "app"\nversion = "0.1.0"\n'
                    '[features]\ndefault = []\nextra = ["dep:opt"]\n'
                    '[dependencies]\ncore = { workspace = true }\nopt = { workspace = true, optional = true }\n'
                ),
                "cmux-tui/crates/app/src/lib.rs": (
                    'pub const S: &str = include_str!("../../../../schemas/app.json");\n'
                    '#[path = "../../../shared/helper.rs"]\nmod helper;\n'
                ),
                "cmux-tui/crates/app/tests/it.rs": (
                    'const FIX: &str = "../../../fixtures/sample.txt";\n'
                ),
                "cmux-tui/crates/core/Cargo.toml": '[package]\nname = "core"\nversion = "0.1.0"\n',
                "cmux-tui/crates/core/build.rs": 'const GEN: &str = "../../../schemas/build.json";\n',
                "cmux-tui/crates/core/src/lib.rs": 'pub fn ok() -> usize { 1 }\n',
                "cmux-tui/crates/core/tests/unit.rs": 'const IGNORED: &str = "../../../fixtures/ignored.txt";\n',
                "cmux-tui/crates/opt/Cargo.toml": '[package]\nname = "opt"\nversion = "0.1.0"\n',
                "cmux-tui/crates/opt/src/lib.rs": (
                    'pub const O: &str = include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../../schemas/opt.json"));\n'
                ),
                "cmux-tui/shared/helper.rs": "pub fn h() {}\n",
                "schemas/app.json": "{}\n",
                "schemas/build.json": "{}\n",
                "schemas/opt.json": "{}\n",
                "fixtures/sample.txt": "ok\n",
                "fixtures/ignored.txt": "ignored\n",
            },
            symlinks={"cmux-tui/crates/app-link": "app"},
        )
        # Sparse-checkout away cmux-tui so working tree lacks it completely.
        subprocess.run(
            ["git", "-C", str(repo), "sparse-checkout", "set", "--no-cone", "/*", "!/*/", "/schemas/"],
            check=True,
            env=_git_env(),
            capture_output=True,
        )
        self.assertFalse((repo / "cmux-tui/Cargo.toml").exists())

        with git_tree.GitTree(repo) as tree:
            dirs, files = verdict.crate_inputs(repo, "cmux-tui/crates/app-link", tree)
            self.assertEqual(dirs, ["cmux-tui/crates/app", "cmux-tui/crates/core"])
            self.assertEqual(files, ["schemas/app.json"])
            # Second call reuses _Index caches cleanly.
            self.assertEqual(verdict.crate_inputs(repo, "cmux-tui/crates/app", tree), (dirs, files))

            # tested_crate_inputs without optional feature: core's tests/ excluded, build.rs "../" included,
            # app's runtime fixture included when references=True and omitted when references=False or binaries=True.
            with_refs = verdict.tested_crate_inputs(tree, "cmux-tui/crates/app", (), references=True, binaries=False)
            self.assertIn("cmux-tui/crates/app", with_refs)
            self.assertIn("cmux-tui/crates/core/src", with_refs)
            self.assertIn("cmux-tui/crates/core/build.rs", with_refs)
            self.assertNotIn("cmux-tui/crates/core/tests", with_refs)
            self.assertIn("schemas/app.json", with_refs)
            self.assertIn("schemas/build.json", with_refs)
            self.assertIn("cmux-tui/shared/helper.rs", with_refs)
            self.assertIn("fixtures/sample.txt", with_refs)
            self.assertNotIn("fixtures/ignored.txt", with_refs)
            self.assertNotIn("schemas/opt.json", with_refs)

            no_refs = verdict.tested_crate_inputs(tree, "cmux-tui/crates/app", (), references=False, binaries=False)
            self.assertNotIn("fixtures/sample.txt", no_refs)
            self.assertIn("schemas/build.json", no_refs)

            bins = verdict.tested_crate_inputs(tree, "cmux-tui/crates/app", ("extra",), references=False, binaries=True)
            self.assertNotIn("cmux-tui/crates/app/tests", bins)
            self.assertIn("cmux-tui/crates/app/src", bins)
            self.assertIn("cmux-tui/crates/opt/src", bins)
            self.assertIn("schemas/opt.json", bins)

    def test_binary_rs_file_still_raises_unreadable(self) -> None:
        repo = self.tmp / "binrepo"
        _init_repo(
            repo,
            {
                "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/a"]\n',
                "cmux-tui/crates/a/Cargo.toml": '[package]\nname = "a"\nversion = "0.1.0"\n',
                "cmux-tui/crates/a/src/lib.rs": b"fn main() {}\x00binary",
            },
        )
        with git_tree.GitTree(repo) as tree:
            with self.assertRaisesRegex(git_tree.Unreadable, "is binary"):
                verdict.crate_inputs(repo, "cmux-tui/crates/a", tree)
        with git_tree.GitTree(repo) as tree:
            with self.assertRaisesRegex(git_tree.Unreadable, "is binary"):
                verdict.tested_crate_inputs(tree, "cmux-tui/crates/a")

    def test_invalid_manifest_toml_wraps_error_in_tested_crate_inputs(self) -> None:
        repo = self.tmp / "badtoml"
        _init_repo(
            repo,
            {
                "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/a"]\n',
                "cmux-tui/crates/a/Cargo.toml": "[package\nbroken",
                "cmux-tui/crates/a/src/lib.rs": "",
            },
        )
        with git_tree.GitTree(repo) as tree:
            with self.assertRaisesRegex(ValueError, r"cmux-tui/crates/a/Cargo\.toml does not parse"):
                verdict.tested_crate_inputs(tree, "cmux-tui/crates/a")

    def test_rust_under_handles_root_and_dot(self) -> None:
        repo = self.tmp / "dotrepo"
        _init_repo(
            repo,
            {
                "cmux-tui/Cargo.toml": '[workspace]\n',
                "top.rs": "fn main() {}\n",
                "sub/a.rs": "fn a() {}\n",
            },
        )
        with git_tree.GitTree(repo) as tree:
            idx = verdict._index(tree)
            self.assertEqual(idx.rust_under(""), ["sub/a.rs", "top.rs"])
            self.assertEqual(idx.rust_under("."), ["sub/a.rs", "top.rs"])
            self.assertEqual(idx.rust_under("sub"), ["sub/a.rs"])

    def test_git_tree_full_clone_skips_rev_list_and_indexes_files_and_symlinks(self) -> None:
        repo = self.tmp / "gittree-fast"
        _init_repo(
            repo,
            {
                "cmux-tui/Cargo.toml": '[workspace]\n',
                "cmux-tui/crates/a/src/lib.rs": "pub fn a() {}\n",
                "docs/readme.md": "hi\n",
                "a-extra/file.rs": "pub fn e() {}\n",
            },
            symlinks={"cmux-tui/crates/a-link": "a"},
        )
        # Full clone has no promisor remote: missing() skips the 90k-OID rev-list scan.
        with git_tree.GitTree(repo) as tree:
            real_popen = git_tree.subprocess.Popen
            rev_list_calls: list[list[str]] = []

            def spy_popen(argv, *args, **kwargs):
                if "rev-list" in argv:
                    rev_list_calls.append(list(argv))
                return real_popen(argv, *args, **kwargs)

            with mock.patch.dict(os.environ, {"GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"}), \
                    mock.patch.object(git_tree.subprocess, "Popen", side_effect=spy_popen):
                self.assertEqual(tree.text("cmux-tui/crates/a/src/lib.rs"), "pub fn a() {}\n")
                self.assertEqual(tree.text("cmux-tui/crates/a-link/src/lib.rs"), "pub fn a() {}\n")
                self.assertEqual(tree.text("docs/readme.md"), "hi\n")
                self.assertIsNone(tree.resolve("docs/does-not-exist.md"))
                self.assertEqual(tree.files("cmux-tui", ".rs"), ["cmux-tui/crates/a/src/lib.rs"])
                self.assertEqual(
                    tree.files("", ".rs"),
                    ["a-extra/file.rs", "cmux-tui/crates/a/src/lib.rs"],
                )
            self.assertEqual(rev_list_calls, [])
            # Partial clone config must still take the rev-list path.
            subprocess.run(
                ["git", "-C", str(repo), "config", "remote.origin.promisor", "true"],
                check=True,
                env=_git_env(),
            )
            with git_tree.GitTree(repo) as partial_tree:
                self.assertTrue(partial_tree._has_promisor())
                self.assertEqual(partial_tree.missing(), set())


class CmuxNextRouteFastPathTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cnr-fast-"))
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.tmp)], check=False))
        router._READ.clear()
        router.source_literals.cache_clear()
        router.generated_output.cache_clear()

    def _make_minimal_cmux(self) -> Path:
        root = self.tmp / "cmux"
        pkg = root / "Packages/macOS/CmuxNext"
        (pkg / "Sources/Core").mkdir(parents=True)
        (pkg / "Sources/App").mkdir(parents=True)
        (pkg / "Tests/CoreTests/Nested").mkdir(parents=True)
        (pkg / "Tests/AppTests").mkdir(parents=True)
        (root / "scripts/cmux-next").mkdir(parents=True)
        (root / "plans/cmux-next").mkdir(parents=True)
        (pkg / "Sources/Core/Core.swift").write_text("struct Core {}\n", encoding="utf-8")
        (pkg / "Sources/App/App.swift").write_text("struct App {}\n", encoding="utf-8")
        (pkg / "Tests/CoreTests/CoreTests.swift").write_text(
            '// "plans/cmux-next/comment-only.md"\nlet used = "plans/cmux-next/named.md"\n',
            encoding="utf-8",
        )
        (pkg / "Tests/CoreTests/Nested/ExtraSuites.swift").write_text(
            "struct DeclaredOnlySuite {}\n",
            encoding="utf-8",
        )
        (pkg / "Tests/AppTests/AppTests.swift").write_text("struct AppTests {}\n", encoding="utf-8")
        (pkg / "ci-target-graph.json").write_text(
            json.dumps(
                {
                    "packages": {},
                    "targets": {
                        "Core": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/Core", "targets": [], "packages": [], "reads": []},
                        "App": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/App", "targets": ["Core"], "packages": [], "reads": []},
                        "CmuxNextDaemon": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/Daemon", "targets": [], "packages": [], "reads": []},
                        "CmuxNextMobile": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/Mobile", "targets": [], "packages": [], "reads": []},
                        "CoreTests": {
                            "kind": "test",
                            "path": "Packages/macOS/CmuxNext/Tests/CoreTests",
                            "targets": ["Core"],
                            "packages": [],
                            "reads": ["plans/cmux-next/", "schemas/exact.json"],
                        },
                        "AppTests": {
                            "kind": "test",
                            "path": "Packages/macOS/CmuxNext/Tests/AppTests",
                            "targets": ["App"],
                            "packages": [],
                            "reads": [],
                        },
                    },
                }
            ),
            encoding="utf-8",
        )
        (root / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree cmux-tui\n", encoding="utf-8")
        (root / "scripts/cmux-next/generated_outputs.py").write_text("def output_of(_path):\n    return None\n", encoding="utf-8")
        (root / "scripts/cmux-next/fast-tier.json").write_text(
            json.dumps(
                {
                    "entries": [
                        {"kind": "swift", "package": "Packages/macOS/CmuxNext", "filter": "CoreTests"},
                        {"kind": "swift", "package": "Packages/macOS/CmuxNext", "filter": "DeclaredOnlySuite"},
                    ]
                }
            ),
            encoding="utf-8",
        )
        return root

    def test_app_ffi_input_short_circuits_app_ffi_excluded(self) -> None:
        root = self.tmp / "ffi"
        root.mkdir()
        with mock.patch.object(router, "app_ffi_inputs", return_value=["cmux-tui/crates/cmux-app-ffi/"]), \
             mock.patch.object(router, "app_ffi_excluded", return_value=["cmux-tui/crates/cmux-app-ffi/tests"]) as exc:
            # Non-FFI path: never calls app_ffi_excluded
            self.assertFalse(router.app_ffi_input(root, "cmux-tui/crates/acpmux/src/lib.rs"))
            exc.assert_not_called()
            # FFI src path (no tests/benches/examples segment): True without calling app_ffi_excluded
            self.assertTrue(router.app_ffi_input(root, "cmux-tui/crates/cmux-app-ffi/src/lib.rs"))
            exc.assert_not_called()
            # FFI tests path: calls app_ffi_excluded and excludes it
            self.assertFalse(router.app_ffi_input(root, "cmux-tui/crates/cmux-app-ffi/tests/smoke.rs"))
            exc.assert_called_once()

    def test_fast_tier_scope_single_walk_and_lazy_in_path_route(self) -> None:
        root = self._make_minimal_cmux()
        graph = router.load_graph(root)
        scope = router.fast_tier_scope(root, graph)
        self.assertEqual(scope.targets, frozenset({"CoreTests"}))
        self.assertEqual(scope.packages, frozenset({"Packages/macOS/CmuxNext/"}))
        self.assertEqual(router.suite_targets(root, graph, "CoreTests"), {"CoreTests"})
        self.assertEqual(router.suite_targets(root, graph, "DeclaredOnlySuite"), {"CoreTests"})

        # When changed path hits no test `reads`, path_route never invokes fast_tier_scope.
        router._READ.clear()
        with mock.patch.object(router, "fast_tier_scope", side_effect=AssertionError("should stay lazy")):
            res = router.path_route(root, "pull_request", ["Packages/macOS/CmuxNext/Sources/Core/Core.swift"], set())
        self.assertTrue(res.swift)
        self.assertEqual(res.tests, {"CoreTests", "AppTests"})
        self.assertTrue(res.fast_package)

        # When changed path hits a test target's `reads`, fast_tier_scope IS evaluated and sets fast_reads.
        router._READ.clear()
        res_read = router.path_route(root, "pull_request", ["schemas/exact.json"], set())
        self.assertEqual(res_read.tests, {"CoreTests"})
        self.assertTrue(res_read.fast_reads)

    def test_source_literals_ignores_comments_and_handles_unread_doc(self) -> None:
        root = self._make_minimal_cmux()
        lits = router.source_literals(root / "Packages/macOS/CmuxNext/Tests/CoreTests")
        self.assertIsNotNone(lits)
        self.assertIn("plans/cmux-next/named.md", lits)
        self.assertNotIn("plans/cmux-next/comment-only.md", lits)
        self.assertIsNone(router.source_literals(root / "Packages/macOS/CmuxNext/Tests/DoesNotExist"))

        graph = router.load_graph(root)
        self.assertTrue(router.unread_doc(root, graph, "plans/cmux-next/comment-only.md", ["cmux-tui/"]))
        self.assertFalse(router.unread_doc(root, graph, "plans/cmux-next/named.md", ["cmux-tui/"]))

    def test_git_head_sha_fast_path_avoids_subprocess(self) -> None:
        repo = self.tmp / "headrepo"
        sha = _init_repo(repo, {"README.md": "hi\n"})
        with mock.patch.object(router.subprocess, "run", side_effect=AssertionError("should read .git/HEAD directly")):
            self.assertEqual(router._git_head_sha(repo), sha)



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_CI_SPEED_ROUTE_AND_VERDICT_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
