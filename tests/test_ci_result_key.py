#!/usr/bin/env python3
"""The one result key (scripts/ci/result_key.py, cmuxterm-hq RFD 0217 part 2).

ci_steps.step_key and compile_rust_inputs_key.py key with it, so one encoding covers the `ci/run` steps and the
fast-gates compile. Moving step_key onto it keeps every stored key; the compile's declared inputs (its step in
ci/steps.d) are the job files compile_rust_inputs_key.py listed in code before.
"""
from __future__ import annotations

import hashlib
import json
import subprocess
import sys
import tempfile
import types
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))


# By name, never by path: other tests and scripts import these modules by name, and a path load would make a second
# module object of the same file (tests/test_script_module_loads.py).
import result_key  # noqa: E402
import ci_steps  # noqa: E402
import compile_rust_inputs_key as compile_key  # noqa: E402
git_tree = compile_key.git_tree

# compile_rust_inputs_key.py's JOB_FILES before its inputs moved into the step table (#70885).
JOB_FILES_BEFORE = (
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/scripts/cmux-tui-clippy-changed.py",
    ".github/scripts/cmux-tui-fmt-changed.py",
    "scripts/cmux-next/rust_panic_ratchet.py",
    "scripts/ci/compile_rust_inputs_key.py",
    "scripts/ci/cargo_test_verdict.py",
    "scripts/ci/affected-jobs.json",
    ".github/actions/tree-result",
    "scripts/ci/tree_result.py",
)


class DigestTest(unittest.TestCase):
    def test_the_encoding_is_step_keys_own(self):
        # ci_steps.step_key hashed exactly this before it moved here: the store's keys stay valid.
        doc = {"v": 1, "step": {"name": "x", "inputs": ("a/**",)}, "files": [["a/b", "100644", "f" * 40]],
               "changed": None, "machine": {"RUNNER_OS": "Linux"}}
        raw = json.dumps(doc, sort_keys=True, separators=(",", ":"), default=list)
        self.assertEqual(result_key.digest(doc), hashlib.sha256(raw.encode("utf-8", "surrogateescape")).hexdigest())

    def test_literal_paths(self):
        self.assertEqual(result_key.literal_paths(["a/b.py", "dir/**", "d/"]), ["a/b.py", "dir", "d"])
        for bad in ("a/*.py", "**", "a/[x]"):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                result_key.literal_paths([bad])

    def test_every_part_of_the_key_moves_it(self):
        files = [["a", "100644", "1" * 40]]
        base = result_key.result_key("s", files, version="1")
        for other in (result_key.result_key("t", files, version="1"),
                      result_key.result_key("s", [["a", "100644", "2" * 40]], version="1"),
                      result_key.result_key("s", files, version="2"),
                      result_key.result_key("s", files, version="1", extra={"packages": ["p"]}),
                      result_key.result_key("s", files, version="1", machine={"RUNNER_ARCH": "ARM64"})):
            self.assertNotEqual(other, base)


class TreeFilesTest(unittest.TestCase):
    def test_a_symlink_is_its_targets_content_and_a_missing_path_is_absent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git = lambda *a: subprocess.run(["git", "-C", tmp, *a], check=True, capture_output=True)  # noqa: E731
            git("init", "-q", "-b", "main")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "t")
            (root / "target.txt").write_text("one\n")
            (root / "link").symlink_to("target.txt")
            git("add", "-A")
            git("commit", "-q", "-m", "x")
            with git_tree.GitTree(root) as tree:
                before = result_key.tree_files(tree, ["link", "gone"])
            self.assertEqual(before[0][0], "gone")
            self.assertEqual(before[0][1], "absent")
            self.assertEqual(before[1][1], "100644")
            (root / "target.txt").write_text("two\n")
            git("commit", "-q", "-am", "y")
            with git_tree.GitTree(root) as tree:
                self.assertNotEqual(result_key.tree_files(tree, ["link", "gone"]), before)


class DeclaredStepTest(unittest.TestCase):
    def test_the_compile_step_declares_the_job_files_it_listed_in_code(self):
        declared = set(compile_key.job_files())
        self.assertLessEqual(set(JOB_FILES_BEFORE), declared)
        self.assertEqual(declared - set(JOB_FILES_BEFORE), {"scripts/ci/result_key.py"})

    def test_the_compile_step_is_its_workflows_and_names_a_real_job(self):
        step = ci_steps.load().steps.get(compile_key.STEP)
        # Until cmux's table declares the step, the key reads the fallback list (compile_key.JOB_FILES).
        paths = result_key.literal_paths(compile_key.JOB_FILES if step is None else step.inputs)
        workflow = ".github/workflows/cmux-next-fast-gates.yml" if step is None else step.workflow
        self.assertEqual(workflow, ".github/workflows/cmux-next-fast-gates.yml")
        self.assertIn(workflow, paths)
        self.assertIn("compile-rust:", (ROOT / workflow).read_text(encoding="utf-8"))
        for path in paths:
            self.assertTrue((ROOT / path).exists(), path)

    def test_a_table_without_the_step_keys_over_the_listed_files(self):
        with mock.patch.object(compile_key.ci_steps, "load", return_value=types.SimpleNamespace(steps={})):
            self.assertEqual(compile_key.job_files(), result_key.literal_paths(compile_key.JOB_FILES))

    def test_a_step_declared_without_its_workflow_is_no_key(self):
        bare = types.SimpleNamespace(workflow="", inputs=("a.py",))
        with mock.patch.object(compile_key.ci_steps, "load",
                               return_value=types.SimpleNamespace(steps={compile_key.STEP: bare})):
            with self.assertRaises(ValueError):
                compile_key.job_files()

    def test_a_table_that_does_not_load_is_no_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "steps.toml"
            bad.write_text("[jobs]\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                compile_key.job_files(bad)

    def test_package_dirs_warms_verdict_manifest_index_and_deduplicates_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            git = lambda *a: subprocess.run(  # noqa: E731
                ["git", "-C", tmp, "-c", "maintenance.auto=false", "-c", "gc.auto=0", *a],
                check=True, capture_output=True,
            )
            git("init", "-q", "-b", "main")
            git("config", "user.email", "t@example.com")
            git("config", "user.name", "t")
            (root / "cmux-tui/crates/alpha/src").mkdir(parents=True)
            (root / "cmux-tui/crates/beta/src").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text('[workspace]\nmembers = ["crates/alpha", "crates/beta"]\n')
            (root / "cmux-tui/crates/alpha/Cargo.toml").write_text(
                '[package]\nname = "alpha"\nversion = "0.1.0"\n[dependencies]\nbeta = { path = "../beta" }\n'
            )
            (root / "cmux-tui/crates/alpha/src/lib.rs").write_text("pub fn a() {}\n")
            (root / "cmux-tui/crates/beta/Cargo.toml").write_text('[package]\nname = "beta"\nversion = "0.1.0"\n')
            (root / "cmux-tui/crates/beta/src/lib.rs").write_text("pub fn b() {}\n")
            git("add", "-A")
            git("commit", "-q", "-m", "init")
            with git_tree.GitTree(root) as tree:
                dirs = compile_key.package_dirs(tree)
                self.assertEqual(dirs, {"alpha": "cmux-tui/crates/alpha", "beta": "cmux-tui/crates/beta"})
                idx = compile_key.cargo_test_verdict._index(tree)
                self.assertIn("cmux-tui/crates/alpha", idx.manifests)
                self.assertIn("cmux-tui/crates/beta", idx.manifests)
                k1 = compile_key.key(tree, ["alpha"], [], declared=[])
                k2 = compile_key.key(tree, ["alpha", "alpha"], [], declared=[])
                self.assertEqual(k1, k2)


class MovedCallersTest(unittest.TestCase):
    """Per-crate keys and the app input digest key through result_key too (RFD 0217 part 2)."""

    def test_a_crate_key_keeps_its_stored_value(self):
        import crate_results

        class Ws:
            files = {"cmux-tui/crates/a/src/lib.rs": ("100644", "1" * 40), "cmux-tui/Cargo.lock": ("100644", "2" * 40)}

            def inputs(self, _folder):
                return sorted(self.files)

        context = {"step": {"name": "x"}, "machine": {}}
        doc = {"v": crate_results.CRATE_KEY_VERSION, "crate": "a", "targets": {"flags": ["--lib"], "tests": ["t"]},
               "context": context, "files": [[p, *Ws.files[p]] for p in sorted(Ws.files)]}
        before = hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":"), default=list)
                                .encode("utf-8", "surrogateescape")).hexdigest()
        self.assertEqual(crate_results.crate_key(Ws(), "cmux-tui/crates/a", "a", ["--lib"], ["t"], context), before)
        self.assertIn("scripts/ci/result_key.py", crate_results.SHARED)

    def test_the_app_input_digest_is_the_app_build_steps_result_key(self):
        import app_input_digest as app
        entries = {"Sources/a.swift": ("100644", "blob", "3" * 40), "docs/x.md": ("100644", "blob", "4" * 40),
                   "ghostty": ("160000", "commit", "5" * 40)}
        original = app.tree_entries
        try:
            app.tree_entries = lambda _rev: entries
            got = app.digest_for("HEAD", fixed_ci=set())
        finally:
            app.tree_entries = original
        want = result_key.result_key("app-build", [["Sources/a.swift", "100644", "3" * 40],
                                                   ["ghostty", "160000", "5" * 40]], version=app.SCHEMA)
        self.assertEqual(got, want)  # docs/ is denied: not an input
        # Passing pre-fetched entries produces the exact same digest without calling tree_entries again.
        self.assertEqual(app.digest_for("HEAD", fixed_ci=set(), entries=entries), want)
        # Fast listed() helper matches exact root-depth semantics.
        self.assertTrue(app.listed("workers/cmux-vm/cli/main.rs", {"workers/cmux-vm/cli"}, "workers"))
        self.assertFalse(app.listed("Packages/macOS/Foo/Tests/A.swift", {"Packages"}, "Packages/macOS/Foo/Tests"))
        self.assertFalse(app.listed("docs/a.md", set(), "docs"))


class SizeColumnTest(unittest.TestCase):
    """The `size` column (RFD 0217 part 4) is filled in from the autocloud step-sizing path: filling it in must reuse
    every stored green, so it is not in the key; a malformed size is refused when the table loads."""

    def test_size_is_not_in_the_key(self):
        from dataclasses import replace

        table = ci_steps.load()
        step = next(s for s in table.steps.values() if not s.workflow)
        files = [("a", "100644", "0" * 40)]
        keys = {ci_steps.step_key(replace(step, size=size), table, files, "t", None, {}) for size in ("", "8c32g")}
        self.assertEqual(len(keys), 1)
        self.assertIn("size", result_key.UNKEYED_FIELDS)

    def test_the_step_table_leaves_out_the_same_fields(self):
        # ci_steps.step_key and the keys built on result_key (crate_results, app_input_digest) agree on what a step's
        # key leaves out; the step table also leaves out pr_scope and remote (where a step runs, not what it does).
        self.assertEqual(set(ci_steps.UNKEYED_FIELDS), set(result_key.UNKEYED_FIELDS) | {"pr_scope", "remote"})

    def test_a_bad_size_is_refused(self):
        path = ROOT / "ci/steps.toml"
        doc = ci_steps.merge_entries(ci_steps.tomllib.loads(path.read_text(encoding="utf-8")),
                                     ci_steps.entry_texts(path))
        name = next(iter(doc["step"]))
        doc["step"][name]["size"] = "big"
        with self.assertRaises(ci_steps.TableError):
            ci_steps.parse(doc)




class CrateResultsLookupBatchTest(unittest.TestCase):
    """crate_results.plan() uses store.lookup_many() in one batch when available (enabling PrismActionCache
    POST /ac/has batching) and falls back cleanly to store.lookup() for legacy stores."""

    def _run_plan(self, store, audit_map=None):
        import crate_results
        import io
        from unittest import mock

        class FakeWs:
            files = {
                "cmux-tui/crates/alpha/src/lib.rs": ("100644", "1" * 40),
                "cmux-tui/crates/beta/src/lib.rs": ("100644", "2" * 40),
                "cmux-tui/Cargo.lock": ("100644", "3" * 40),
            }

            def inputs(self, folder):
                return sorted(p for p in self.files if p.startswith(folder) or p.endswith("Cargo.lock"))

        planned = [
            ("alpha", "cmux-tui/crates/alpha", ["--lib"], []),
            ("beta", "cmux-tui/crates/beta", ["--lib"], []),
        ]
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.json"
            out = io.StringIO()
            with mock.patch.object(crate_results, "tree_files", return_value=FakeWs.files), \
                    mock.patch.object(crate_results, "Workspace", return_value=FakeWs()), \
                    mock.patch.object(crate_results, "crates", return_value=planned), \
                    mock.patch.object(crate_results, "unreached", return_value=set()), \
                    mock.patch.object(crate_results, "step_doc", return_value={"step": {"name": "x"}, "machine": {}}), \
                    mock.patch.object(crate_results.ci_steps, "audited", side_effect=lambda k, _e: bool((audit_map or {}).get(k))):
                miss = crate_results.plan(state, ["-p", "alpha", "-p", "beta", "--lib"], {}, store=store, out=out)
            saved = json.loads(state.read_text(encoding="utf-8"))
        return miss, saved, out.getvalue()

    def test_plan_batches_via_lookup_many_when_supported(self):
        class BatchStore:
            error = ""

            def __init__(self):
                self.batches = []
                self.single_calls = 0

            def lookup(self, *_a):
                self.single_calls += 1
                raise AssertionError("plan() must prefer lookup_many over serial lookup")

            def lookup_many(self, items):
                self.batches.append(list(items))
                return {
                    "crate.alpha": {"run_url": "https://run/alpha"},
                    "crate.beta": None,
                }

        store = BatchStore()
        miss, saved, text = self._run_plan(store)
        self.assertEqual(store.single_calls, 0)
        self.assertEqual(len(store.batches), 1)
        self.assertEqual([name for name, _k, _a in store.batches[0]], ["crate.alpha", "crate.beta"])
        self.assertEqual(miss, ["-p", "beta", "--lib"])
        self.assertEqual(sorted(saved["keys"]), ["beta"])
        self.assertIn("1 of 2 reached crates reused, 1 run", text)

    def test_plan_falls_back_to_serial_lookup_for_legacy_store(self):
        class SerialStore:
            error = ""

            def __init__(self):
                self.calls = []

            def lookup(self, key, step, audit=False):
                self.calls.append((step, key, audit))
                return {"run_url": "https://run/beta"} if step == "crate.beta" else None

        store = SerialStore()
        miss, saved, _ = self._run_plan(store)
        self.assertEqual([step for step, _k, _a in store.calls], ["crate.alpha", "crate.beta"])
        self.assertEqual(miss, ["-p", "alpha", "--lib"])
        self.assertEqual(sorted(saved["keys"]), ["alpha"])



class CrateResultsPartialPostTest(unittest.TestCase):
    """crate_results.post() parallelizes writes and, on partial/failed --no-fail-fast runs with --log,
    stores passes ONLY for crates whose every expected target unambiguously passed while evicting audited failures."""

    def _make_store(self):
        import threading

        class RecordingStore:
            error = ""
            write = True
            write_down = False

            def __init__(self):
                self._lock = threading.Lock()
                self.posts = []

            def post(self, key, step, outcome, seconds, audit=False):
                with self._lock:
                    self.posts.append((step, key, outcome, audit))

        return RecordingStore()

    def test_expected_targets_handles_custom_lib_bins_and_required_features(self):
        import crate_results

        files = {
            "cmux-tui/Cargo.toml": ("100644", "1" * 40),
            "cmux-tui/crates/acpmux/Cargo.toml": ("100644", "2" * 40),
            "cmux-tui/crates/acpmux/src/lib.rs": ("100644", "3" * 40),
            "cmux-tui/crates/acpmux/src/main.rs": ("100644", "4" * 40),
            "cmux-tui/crates/acpmux/src/bin/pause_replay.rs": ("100644", "5" * 40),
            "cmux-tui/bindings/rust/Cargo.toml": ("100644", "6" * 40),
            "cmux-tui/bindings/rust/src/lib.rs": ("100644", "7" * 40),
            "cmux-tui/crates/cmux-tui-lib/Cargo.toml": ("100644", "8" * 40),
            "cmux-tui/crates/cmux-tui/Cargo.toml": ("100644", "9" * 40),
            "cmux-tui/crates/cmux-tui/src/main.rs": ("100644", "a" * 40),
            "cmux-tui/crates/cmux-tui/src/bin/cmux-tui.rs": ("100644", "b" * 40),
        }
        blobs = {
            "cmux-tui/Cargo.toml": b'[workspace]\nmembers = ["crates/acpmux", "bindings/rust", "crates/cmux-tui-lib", "crates/cmux-tui"]\n',
            "cmux-tui/crates/acpmux/Cargo.toml": (
                b'[package]\nname = "acpmux"\n'
                b'[[bin]]\nname = "acpmux"\npath = "src/main.rs"\n'
                b'[[bin]]\nname = "pause-replay"\npath = "src/bin/pause_replay.rs"\nrequired-features = ["pause-replay"]\n'
            ),
            "cmux-tui/bindings/rust/Cargo.toml": b'[package]\nname = "cmux-sdk"\n[lib]\nname = "cmux"\n',
            "cmux-tui/crates/cmux-tui-lib/Cargo.toml": (
                b'[package]\nname = "cmux-tui-lib"\nautobins = false\n'
                b'[lib]\nname = "cmux_tui"\npath = "../cmux-tui/src/main.rs"\n'
                b'[[bin]]\nname = "cmux-tui-hotpatch"\npath = "../cmux-tui/src/main.rs"\nrequired-features = ["hotpatch"]\n'
            ),
            "cmux-tui/crates/cmux-tui/Cargo.toml": (
                b'[package]\nname = "cmux-tui"\n'
                b'[[bin]]\nname = "cmux-tui"\npath = "src/bin/cmux-tui.rs"\n'
            ),
        }
        ws = crate_results.Workspace(files, lambda p: blobs.get(p))
        acpmux_targets = ws.expected_targets("cmux-tui/crates/acpmux", "acpmux", ["--lib", "--bins"], [])
        self.assertEqual([(t["kind"], t["stem"], "src/main.rs" in t["srcs"]) for t in acpmux_targets], [
            ("unittests", "acpmux", False),
            ("unittests", "acpmux", True),
        ])
        sdk_targets = ws.expected_targets("cmux-tui/bindings/rust", "cmux-sdk", ["--lib", "--bins"], [])
        self.assertEqual(sdk_targets, [
            {"kind": "unittests", "stem": "cmux", "srcs": ["bindings/rust/src/lib.rs", "src/lib.rs"]},
        ])
        lib_targets = ws.expected_targets("cmux-tui/crates/cmux-tui-lib", "cmux-tui-lib", ["--lib", "--bins"], [])
        bin_targets = ws.expected_targets("cmux-tui/crates/cmux-tui", "cmux-tui", ["--bins"], ["it"])
        # cmux-tui-lib lib and cmux-tui bin share stem cmux_tui but have distinct source paths.
        self.assertTrue(set(lib_targets[0]["srcs"]).isdisjoint(set(bin_targets[0]["srcs"])))
        self.assertEqual(bin_targets[1], {"kind": "test", "stem": "it"})

    def test_partial_log_posts_unambiguous_passes_and_evicts_audited_failures(self):
        import crate_results
        import io

        store = self._make_store()
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.json"
            log = Path(tmp) / "cargo.log"
            state.write_text(json.dumps({
                "started": 1.0,
                "audits": ["acpmux", "cmux-sdk"],
                "keys": {"acpmux": "a" * 64, "cmux-sdk": "b" * 64, "cmux-config": "c" * 64},
                "targets": {
                    "acpmux": [
                        {"kind": "unittests", "stem": "acpmux", "srcs": ["src/lib.rs", "crates/acpmux/src/lib.rs"]},
                        {"kind": "unittests", "stem": "acpmux", "srcs": ["src/main.rs", "crates/acpmux/src/main.rs"]},
                    ],
                    "cmux-sdk": [
                        {"kind": "unittests", "stem": "cmux", "srcs": ["src/lib.rs", "bindings/rust/src/lib.rs"]},
                    ],
                    "cmux-config": [
                        {"kind": "unittests", "stem": "cmux_config", "srcs": ["src/lib.rs", "crates/cmux-config/src/lib.rs"]},
                        {"kind": "test", "stem": "published_keys"},
                    ],
                },
            }), encoding="utf-8")
            log.write_text(
                "     Running unittests src/lib.rs (target/debug/deps/cmux-0123456789abcdef)\n"
                "test result: ok. 4 passed; 0 failed; 0 ignored; 0 measured; 12 filtered out\n"
                "     Running unittests src/lib.rs (target/debug/deps/acpmux-0123456789abcdef)\n"
                "test result: FAILED. 3 passed; 1 failed; 0 ignored; 0 measured; 5 filtered out\n"
                "     Running unittests src/main.rs (target/debug/deps/acpmux-0123456789abcdef)\n"
                "test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n"
                "     Running unittests src/lib.rs (target/debug/deps/cmux_config-0123456789abcdef)\n"
                "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n"
                "     Running tests/published_keys.rs (target/debug/deps/published_keys-0123456789abcdef)\n"
                "test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n",
                encoding="utf-8",
            )
            out = io.StringIO()
            rc = crate_results.post(state, {}, store=store, out=out, log=log, status=101)
        self.assertEqual(rc, 0)
        by_step = {step: (key, outcome, audit) for step, key, outcome, audit in store.posts}
        self.assertEqual(by_step, {
            "crate.cmux-sdk": ("b" * 64, "pass", True),
            "crate.cmux-config": ("c" * 64, "pass", False),
            "crate.acpmux": ("a" * 64, "fail", True),
        })
        self.assertIn("stored a pass for 2 crate(s), evicted 1 audited failure(s)", out.getvalue())

    def test_partial_log_fails_closed_on_ambiguous_shared_test_missing_target_or_compile_error(self):
        import crate_results
        import io

        store = self._make_store()
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.json"
            log = Path(tmp) / "cargo.log"
            state.write_text(json.dumps({
                "started": 1.0,
                "audits": ["broken-compile"],
                "keys": {
                    "cmux-tui": "1" * 64,
                    "cmux-server-core": "2" * 64,
                    "incomplete-crate": "3" * 64,
                    "broken-compile": "4" * 64,
                    "crashed-crate": "5" * 64,
                },
                "targets": {
                    "cmux-tui": [{"kind": "test", "stem": "it"}],
                    "cmux-server-core": [{"kind": "test", "stem": "it"}],
                    "incomplete-crate": [
                        {"kind": "unittests", "stem": "incomplete_crate", "srcs": ["src/lib.rs"]},
                        {"kind": "test", "stem": "extra_it"},
                    ],
                    "broken-compile": [
                        {"kind": "unittests", "stem": "broken_compile", "srcs": ["src/lib.rs"]},
                    ],
                    "crashed-crate": [
                        {"kind": "unittests", "stem": "crashed_crate", "srcs": ["src/lib.rs"]},
                    ],
                },
            }), encoding="utf-8")
            log.write_text(
                "error: could not compile `broken-compile` (lib test) due to 1 previous error\n"
                "     Running tests/it/main.rs (target/debug/deps/it-0123456789abcdef)\n"
                "test result: ok. 5 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n"
                "     Running unittests src/lib.rs (target/debug/deps/incomplete_crate-0123456789abcdef)\n"
                "test result: ok. 1 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n"
                "     Running unittests src/lib.rs (target/debug/deps/crashed_crate-0123456789abcdef)\n"
                "error: test failed, to rerun pass `-p crashed-crate --lib`\n",
                encoding="utf-8",
            )
            out = io.StringIO()
            rc = crate_results.post(state, {}, store=store, out=out, log=log, status=101)
        self.assertEqual(rc, 0)
        # Neither ambiguous `it` crate, nor incomplete-crate (missing extra_it), nor crashed-crate may be posted;
        # audited broken-compile IS evicted.
        self.assertEqual(store.posts, [("crate.broken-compile", "4" * 64, "fail", True)])

    def test_status_zero_posts_all_crates_including_shared_test_names(self):
        import crate_results
        import io

        store = self._make_store()
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.json"
            log = Path(tmp) / "cargo.log"
            state.write_text(json.dumps({
                "started": 1.0,
                "audits": [],
                "keys": {"cmux-tui": "1" * 64, "cmux-server-core": "2" * 64},
                "targets": {
                    "cmux-tui": [{"kind": "test", "stem": "it"}],
                    "cmux-server-core": [{"kind": "test", "stem": "it"}],
                },
            }), encoding="utf-8")
            log.write_text("test result: ok. 5 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out\n", encoding="utf-8")
            out = io.StringIO()
            rc = crate_results.post(state, {}, store=store, out=out, log=log, status=0)
        self.assertEqual(rc, 0)
        self.assertEqual(sorted(step for step, _k, outcome, _a in store.posts if outcome == "pass"),
                         ["crate.cmux-server-core", "crate.cmux-tui"])

    def test_partial_log_refuses_to_post_when_zero_tests_passed_overall(self):
        import crate_results
        import io

        store = self._make_store()
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "state.json"
            log = Path(tmp) / "cargo.log"
            state.write_text(json.dumps({
                "started": 1.0,
                "audits": [],
                "keys": {"cmux-sdk": "b" * 64},
                "targets": {
                    "cmux-sdk": [
                        {"kind": "unittests", "stem": "cmux", "srcs": ["src/lib.rs"]},
                    ],
                },
            }), encoding="utf-8")
            log.write_text(
                "     Running unittests src/lib.rs (target/debug/deps/cmux-0123456789abcdef)\n"
                "test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 12 filtered out\n",
                encoding="utf-8",
            )
            out = io.StringIO()
            rc = crate_results.post(state, {}, store=store, out=out, log=log, status=1)
        self.assertEqual(rc, 0)
        self.assertEqual(store.posts, [])

if __name__ == "__main__":
    unittest.main()
