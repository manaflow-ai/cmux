#!/usr/bin/env python3
"""Unit tests for TrackedFilesIndex, single-pass _git_tree_snapshot, and shared tree_cache in ci_steps.py."""
from __future__ import annotations

import io
import os
import subprocess
import sys
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ci_steps  # noqa: E402


def _make_sample_files() -> list[tuple[str, str, str]]:
    """Deliberately unsorted file list covering every glob category, unicode, and pipeline paths."""
    return [
        ("webviews/src/App.tsx", "100644", "a001"),
        ("webviews/src/types.d.ts", "100644", "a002"),
        ("webviews/node_modules/pkg/index.ts", "100644", "a003"),
        ("webviews/src/App.test.tsx", "100644", "a004"),
        ("Packages/macOS/CmuxNext/Sources/Main.swift", "100644", "a005"),
        ("Packages/macOS/CmuxNext/app-ffi-pin.json", "100644", "a006"),
        ("cmux-tui/crates/core/src/lib.rs", "100644", "a007"),
        ("cmux-tui/crates/ffi/src/lib.rs", "100644", "a008"),
        ("scripts/ci/ci_steps.py", "100755", "pipe01"),
        ("scripts/ci/result_key.py", "100644", "pipe02"),
        (".github/workflows/pr-pipeline.yml", "100644", "pipe03"),
        ("docs/CLAUDE.md", "100644", "a009"),
        ("CLAUDE.md", "100644", "a010"),
        ("skills/foo/SKILL.md", "100644", "a011"),
        ("foo1.py", "100644", "a012"),
        ("fooA.py", "100644", "a013"),
        ("cmux-next-ios/verify/skip.swift", "100644", "a014"),
        ("cmux-next-ios/CmuxMobileKit/Sub/Resources/keep.md", "100644", "a015"),
        ("cmux-next-ios/README.md", "100644", "a016"),
        ("caf\u00e9/notes.md", "100644", "a017"),
        ("surr/\udc80.txt", "100644", "a018"),
    ]


class TrackedFilesIndexEquivalenceTest(unittest.TestCase):
    def _assert_all_keys_match(
        self,
        files: list[tuple[str, str, str]],
        steps: list[ci_steps.Step],
        paths: list[str] | None,
    ) -> None:
        table = ci_steps.Table(
            jobs={"linux": "Linux checks"},
            steps={s.name: s for s in steps},
            setup={"linux": "echo setup"},
            tools={"rust": "echo rust"},
        )
        env = {"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"}
        blocks = {"linux": "blockhash123"}
        base_states = {p: "100644 oldbaseoid" for p in (paths or [])}
        index = ci_steps.build_files_index(files)

        self.assertEqual(
            ci_steps.pipeline_files(files, "linux", blocks),
            ci_steps.pipeline_files(files, "linux", blocks, _index=index),
        )
        self.assertEqual(
            ci_steps.pipeline_files(files, "linux", None),
            ci_steps.pipeline_files(files, "linux", None, _index=index),
        )

        for step in steps:
            for p_arg in (paths, None):
                k_slow = ci_steps.step_key(step, table, files, "tree0", p_arg, env, blocks)
                k_fast = ci_steps.step_key(step, table, files, "tree0", p_arg, env, blocks, _index=index)
                self.assertEqual(k_slow, k_fast, f"step_key mismatch for {step.name} (paths={p_arg})")

            sh_slow = ci_steps.shadow_keys(step, table, files, "tree0", paths, env, blocks, base_states)
            sh_fast = ci_steps.shadow_keys(step, table, files, "tree0", paths, env, blocks, base_states, _index=index)
            self.assertEqual(sh_slow, sh_fast, f"shadow_keys mismatch for {step.name}")

    def test_bit_exact_across_all_glob_forms_and_ignores(self) -> None:
        files = _make_sample_files()
        steps = [
            ci_steps.Step(
                name="exact-literals",
                job="linux",
                run="echo 1",
                inputs=("CLAUDE.md", "Packages/macOS/CmuxNext/app-ffi-pin.json", "missing.txt"),
                reads_diff=False,
            ),
            ci_steps.Step(
                name="pure-prefixes-overlapping",
                job="linux",
                run="echo 2",
                inputs=("webviews/**", "webviews/src/**", "cmux-tui/crates/**"),
                ignore=("**/node_modules/**", "**/*.test.*"),
                reads_diff=False,
            ),
            ci_steps.Step(
                name="prefix-suffix-and-ext",
                job="linux",
                run="echo 3",
                inputs=("Packages/macOS/**/*.swift", "webviews/**/*.d.ts", "**/*.rs", "**/*.d.ts"),
            ),
            ci_steps.Step(
                name="basename-and-unanchored",
                job="linux",
                run="echo 4",
                inputs=("**/CLAUDE.md", "skills/**/SKILL.md", "foo?.py", "**/*.md"),
                ignore=("cmux-next-ios/verify/**", "**/*.md", "!cmux-next-ios/CmuxMobileKit/**/Resources/**"),
            ),
            ci_steps.Step(
                name="match-all-plain",
                job="linux",
                run="echo 5",
                inputs=("**", "CLAUDE.md"),
                reads_diff=False,
            ),
            ci_steps.Step(
                name="match-all-with-ignore",
                job="linux",
                run="echo 6",
                inputs=("**",),
                ignore=("**/node_modules/**",),
            ),
            ci_steps.Step(
                name="diff-keyed-step",
                job="linux",
                run="echo 7",
                inputs=("webviews/**", "scripts/ci/ci_steps.py"),
                key="diff",
                key_inputs=("scripts/ci/ci_steps.py",),
                reads_diff=True,
            ),
            ci_steps.Step(
                name="clean-head-candidate",
                job="linux",
                run="bash scripts/ci/new_red_only.sh -- echo ok",
                inputs=("cmux-tui/crates/*/src/**/*.rs",),
                reads_diff=True,
            ),
            ci_steps.Step(
                name="whole-tree-no-inputs",
                job="linux",
                run="echo 8",
                inputs=(),
                reads_diff=False,
            ),
        ]
        paths = ["webviews/src/App.tsx", "scripts/ci/ci_steps.py", "cmux-tui/crates/core/src/lib.rs"]
        self._assert_all_keys_match(files, steps, paths)

    def test_bit_exact_with_newlines_and_duplicate_paths(self) -> None:
        files_nl = _make_sample_files() + [("weird/line\nbreak.py", "100644", "nl01")]
        step = ci_steps.Step(
            name="nl-check",
            job="linux",
            run="echo nl",
            inputs=("**", "weird/**", "**/*.py"),
            reads_diff=False,
        )
        self._assert_all_keys_match(files_nl, [step], ["weird/line\nbreak.py"])

        files_dup = _make_sample_files() + [("CLAUDE.md", "100644", "dup02")]
        step_dup = ci_steps.Step(
            name="dup-check",
            job="linux",
            run="echo dup",
            inputs=("CLAUDE.md", "**/CLAUDE.md"),
            reads_diff=False,
        )
        self._assert_all_keys_match(files_dup, [step_dup], ["CLAUDE.md"])

    def test_shadow_lookups_skips_nodiff_and_clean_when_requested(self) -> None:
        files = _make_sample_files()
        step_nd = ci_steps.Step(name="nd", job="linux", run="echo nd", inputs=("webviews/**",), reads_diff=False)
        step_cl = ci_steps.Step(
            name="cl",
            job="linux",
            run="bash scripts/ci/new_red_only.sh -- echo cl",
            inputs=("cmux-tui/**",),
            reads_diff=True,
        )
        table = ci_steps.Table(jobs={"linux": "Linux"}, steps={"nd": step_nd, "cl": step_cl}, setup={})
        env = {"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"}
        index = ci_steps.build_files_index(files)

        with mock.patch.object(ci_steps, "step_key", wraps=ci_steps.step_key) as spy:
            res_nd = ci_steps.shadow_keys(step_nd, table, files, "t", ["webviews/src/App.tsx"], env, {}, {},
                                          skip_nodiff=True, _index=index)
            res_cl = ci_steps.shadow_keys(step_cl, table, files, "t", ["cmux-tui/crates/core/src/lib.rs"], env, {}, {},
                                          skip_clean=True, _index=index)
        self.assertEqual(res_nd, {})
        self.assertEqual(res_cl, {})
        self.assertEqual(spy.call_count, 0, "skipped shadow kinds must not invoke step_key")

    def test_thread_safe_concurrent_match_json_bytes(self) -> None:
        files = _make_sample_files()
        index = ci_steps.build_files_index(files)
        queries = [
            (("webviews/**",), ("**/node_modules/**",)),
            (("**/*.swift", "**/CLAUDE.md"), ()),
            (("**",), ()),
            (("cmux-tui/crates/*/src/**/*.rs",), ()),
        ]
        expected = [index.match_json_bytes(inp, ign) for inp, ign in queries]

        fresh = ci_steps.build_files_index(files)
        with ThreadPoolExecutor(max_workers=8) as pool:
            futs = [pool.submit(fresh.match_json_bytes, *queries[i % len(queries)]) for i in range(32)]
            got = [f.result() for f in futs]
        for i, val in enumerate(got):
            self.assertEqual(val, expected[i % len(queries)])


class SinglePassTreeSnapshotAndDeferredCacheTest(unittest.TestCase):
    def test_git_tree_snapshot_runs_once_per_parse_and_matches_tree_key(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-snap-") as td:
            root = Path(td).resolve()
            git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q"], cwd=root, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.email", "test@example.com"], cwd=root, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "config", "user.name", "Test"], cwd=root, env=git_env, check=True)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "tests").mkdir()
            (root / "scripts/ci/python_tests_reading_changes.py").write_text(
                "def derived_inputs(root): return [\'tests/test_a.py\']\n", encoding="utf-8"
            )
            (root / "scripts/ci/shell_guards_reading_changes.py").write_text(
                "def derived_inputs(root): return [\'scripts/ci/guard.sh\']\n", encoding="utf-8"
            )
            (root / "tests/test_a.py").write_text("assert True\n", encoding="utf-8")
            (root / "scripts/ci/guard.sh").write_text("#!/bin/sh\ntrue\n", encoding="utf-8")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "."], cwd=root, env=git_env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "commit", "-q", "-m", "init"], cwd=root, env=git_env, check=True)

            # Verify snapshotted _tree_key is bit-exact with un-snapshotted _tree_key
            snap = ci_steps._git_tree_snapshot(root)
            self.assertIsNotNone(snap)
            for bname in ci_steps.BUILT_INPUTS:
                self.assertEqual(
                    ci_steps._tree_key(root, bname),
                    ci_steps._tree_key(root, bname, _snapshot=snap),
                )

            # Verify parse() invokes _git_tree_snapshot only ONCE across BOTH BUILT_INPUTS builders
            doc = {
                "jobs": {"linux": "Linux"},
                "step": {
                    "py-step": {"job": "linux", "run": "echo py", "inputs_from": "ci/test-reads.txt"},
                    "sh-step": {"job": "linux", "run": "echo sh", "inputs_from": "ci/shell-guard-reads.txt"},
                },
            }
            orig_cache = dict(ci_steps._built_inputs)
            try:
                ci_steps._built_inputs.clear()
                with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", root / ".cache"),                      mock.patch.object(ci_steps, "_git_tree_snapshot", wraps=ci_steps._git_tree_snapshot) as snap_spy:
                    table = ci_steps.parse(doc, root=root)
                self.assertEqual(snap_spy.call_count, 1, "parse() must snapshot git once for all BUILT_INPUTS")
                self.assertIn("tests/test_a.py", table.steps["py-step"].inputs)
                self.assertIn("scripts/ci/guard.sh", table.steps["sh-step"].inputs)
            finally:
                ci_steps._built_inputs.clear()
                ci_steps._built_inputs.update(orig_cache)

    def test_run_job_reuses_tracked_files_for_deferred_built_inputs(self) -> None:
        class FakeStore:
            shadow = False
            nodiff_reuse = False
            clean_reuse = False
            error = ""
            stored = 0
            url = "http://fake"

            def __init__(self) -> None:
                self.lookups: list[str] = []

            def lookup_many(self, items: list[tuple[str, str, bool]]) -> dict[str, dict | None]:
                for name, _k, _a in items:
                    self.lookups.append(name)
                return {name: None for name, _k, _a in items}

            def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
                self.lookups.append(step)
                return None

            def post(self, *args, **kwargs) -> None:
                pass

        with tempfile.TemporaryDirectory(prefix="cmux-def-") as td:
            root = Path(td).resolve()
            (root / "target").mkdir()
            (root / "target/built.bin").write_bytes(b"v1")
            ready_step = ci_steps.Step(name="ready", job="linux", run="true", inputs=("a.txt",))
            deferred_step = ci_steps.Step(
                name="deferred",
                job="linux",
                run="true",
                inputs=("a.txt",),
            )
            object.__setattr__(deferred_step, "built_inputs", ("target/built.bin",))
            table = ci_steps.Table(
                jobs={"linux": "Linux"},
                steps={"ready": ready_step, "deferred": deferred_step},
                setup={"linux": "true"},
            )
            store = FakeStore()
            out = io.StringIO()

            # Simulate target/built.bin missing during initial reuse_passes, then created during setup!
            orig_has_unbuilt = ci_steps._has_unbuilt_inputs
            calls = {"deferred_unbuilt_checks": 0}

            def fake_has_unbuilt(step: ci_steps.Step, r: Path) -> bool:
                if step.name == "deferred" and calls["deferred_unbuilt_checks"] == 0:
                    calls["deferred_unbuilt_checks"] += 1
                    return True
                return orig_has_unbuilt(step, r)

            with mock.patch.object(ci_steps, "_has_unbuilt_inputs", side_effect=fake_has_unbuilt),                  mock.patch.object(ci_steps, "tracked_files", return_value=[("a.txt", "100644", "abc")]) as tf_spy,                  mock.patch.object(ci_steps, "head_tree", return_value="tree123"):
                rc = ci_steps.run_job(table, "linux", ["a.txt"], store=store, root=root, out=out)

            self.assertEqual(rc, 0)
            self.assertEqual(tf_spy.call_count, 1, "check_deferred_reuse must reuse reuse_passes tracked_files")
            self.assertIn("ready", store.lookups)
            self.assertIn("deferred", store.lookups)



class ParallelBaseWorktreeRemovalTest(unittest.TestCase):
    """_remove_base_worktrees deletes shared base worktrees in parallel and prunes git metadata."""

    def test_removes_nested_files_symlinks_and_prunes_git_worktree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            cache = Path(tmp) / "cache"
            root.mkdir()
            cache.mkdir()
            env = {
                "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
                "GIT_AUTHOR_NAME": "t",
                "GIT_AUTHOR_EMAIL": "t@t",
                "GIT_COMMITTER_NAME": "t",
                "GIT_COMMITTER_EMAIL": "t@t",
                "GIT_CONFIG_GLOBAL": os.devnull,
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q"], cwd=root, env=env, check=True)
            (root / "a" / "b").mkdir(parents=True)
            (root / "a" / "b" / "file.txt").write_text("hello\n", encoding="utf-8")
            (root / "top.txt").write_text("top\n", encoding="utf-8")
            (root / "link.txt").symlink_to("top.txt")
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "add", "-A"], cwd=root, env=env, check=True)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "commit", "-q", "-m", "init"], cwd=root, env=env, check=True)
            base_sha = subprocess.run(
                ["git", "rev-parse", "HEAD"], cwd=root, env=env, check=True, capture_output=True, text=True
            ).stdout.strip()
            wt_dir = cache / f"{base_sha}.tree"
            subprocess.run(
                ["git", "-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", str(wt_dir), base_sha],
                cwd=root, env=env, check=True, capture_output=True,
            )
            self.assertTrue((wt_dir / "a" / "b" / "file.txt").is_file())
            self.assertTrue((wt_dir / "link.txt").is_symlink())

            with unittest.mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}):
                ci_steps._remove_base_worktrees(root, cache)

            self.assertFalse(wt_dir.exists())
            listed = subprocess.run(
                ["git", "worktree", "list", "--porcelain"],
                cwd=root, env=env, check=True, capture_output=True, text=True,
            ).stdout
            self.assertNotIn(str(wt_dir), listed)
            self.assertEqual(list((root / ".git" / "worktrees").glob("*")) if (root / ".git" / "worktrees").exists() else [], [])



class SyscallAndByteLevelOptimizationTest(unittest.TestCase):
    def test_parse_ls_tree_z_fast_path_matches_generic_split_for_all_git_modes(self) -> None:
        raw = "\0".join([
            "100644 blob " + "a" * 40 + "\tsrc/main.py",
            "100755 blob " + "b" * 40 + "\tscripts/ci/run.sh",
            "120000 blob " + "c" * 40 + "\tlinks/latest",
            "160000 commit " + "d" * 40 + "\tsubmodules/ghostty",
            "100644 blob " + "e" * 40 + "\tcaf\u00e9/\udc80.txt",
            "",
        ])
        got = ci_steps._parse_ls_tree_z(raw)
        expected = []
        for entry in raw.split("\0"):
            if not entry:
                continue
            meta, _, p = entry.partition("\t")
            mode, _kind, oid = meta.split(" ", 2)
            expected.append((p, mode, oid))
        self.assertEqual(got, expected)

    def test_match_json_bytes_bit_exact_with_quotes_backslashes_unicode_and_scale_benchmark(self) -> None:
        import json as _json
        import time as _time

        tricky = [
            ('dir/quote"file.txt', "100644", "1" * 40),
            ("dir/back\\slash.txt", "100644", "2" * 40),
            ("dir/tab\tctrl\x01.txt", "100644", "3" * 40),
            ("caf\u00e9/notes.md", "100644", "4" * 40),
            ("surr/\udc80.txt", "100644", "5" * 40),
            ("plain/file.py", "100755", "6" * 40),
        ]
        idx_tricky = ci_steps.build_files_index(tricky)
        expected_bytes = _json.dumps([[p, m, o] for p, m, o in tricky], separators=(",", ":")).encode(
            "utf-8", "surrogateescape"
        )
        self.assertEqual(idx_tricky.match_json_bytes(("**",)), expected_bytes)

        # Deterministic 5,000-file benchmark: verify bit-exact keys AND per-entry JSON reuse across 20 steps.
        big_files = [(f"pkg_{i % 25}/src/mod_{i:05d}.py", "100644", f"{i:040x}") for i in range(5000)]
        steps = [
            ci_steps.Step(
                name=f"step-{k}",
                job="linux",
                run=f"echo {k}",
                inputs=(f"pkg_{k}/**", f"pkg_{(k + 1) % 25}/**"),
                reads_diff=False,
            )
            for k in range(20)
        ]
        table = ci_steps.Table(jobs={"linux": "Linux"}, steps={s.name: s for s in steps}, setup={})
        env = {"RUNNER_OS": "Linux", "RUNNER_ARCH": "X64"}

        t_slow0 = _time.monotonic()
        slow_keys = [ci_steps.step_key(s, table, big_files, "tree0", None, env) for s in steps]
        t_slow = _time.monotonic() - t_slow0

        t_fast0 = _time.monotonic()
        index = ci_steps.build_files_index(big_files)
        fast_keys = [ci_steps.step_key(s, table, big_files, "tree0", None, env, _index=index) for s in steps]
        t_fast = _time.monotonic() - t_fast0

        self.assertEqual(fast_keys, slow_keys, "indexed step_key must be 100% bit-exact with linear scan")
        self.assertLess(t_fast, t_slow, f"indexed keying ({t_fast:.3f}s) must beat linear scan ({t_slow:.3f}s)")

    def test_built_inputs_streaming_digest_cache_hashes_shared_file_once_and_invalidates_on_edit(self) -> None:
        import hashlib as _hashlib

        with tempfile.TemporaryDirectory(prefix="cmux-bhash-") as td:
            root = Path(td)
            shared_art = root / "dist" / "bundle.bin"
            shared_art.parent.mkdir(parents=True)
            data_v1 = b"x" * 200_000
            shared_art.write_bytes(data_v1)

            s1 = ci_steps.Step(name="s1", job="linux", run="echo 1")
            s2 = ci_steps.Step(name="s2", job="linux", run="echo 2")
            object.__setattr__(s1, "built_inputs", ("dist/bundle.bin",))
            object.__setattr__(s2, "built_inputs", ("dist/bundle.bin",))
            cache: dict[tuple[str, int, int, int], str] = {}

            with mock.patch.object(ci_steps, "_sha256_file", wraps=ci_steps._sha256_file) as spy:
                d1 = ci_steps._built_inputs_digest(s1, root, _digest_cache=cache)
                d2 = ci_steps._built_inputs_digest(s2, root, _digest_cache=cache)
                self.assertEqual(spy.call_count, 1, "shared built_input must be hashed only once across steps")
                self.assertEqual(d1, [["dist/bundle.bin", _hashlib.sha256(data_v1).hexdigest()]])
                self.assertEqual(d2, d1)

                # Mutating the file (new size/mtime) MUST invalidate the stat-keyed cache entry!
                data_v2 = b"y" * 200_123
                shared_art.write_bytes(data_v2)
                d3 = ci_steps._built_inputs_digest(s2, root, _digest_cache=cache)
                self.assertEqual(spy.call_count, 2, "modified built_input must re-hash")
                self.assertEqual(d3, [["dist/bundle.bin", _hashlib.sha256(data_v2).hexdigest()]])

    def test_covered_python_tests_reads_slow_checks_once_and_run_job_reuses_cached_result(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-cov-") as td:
            root = Path(td)
            (root / "scripts" / "ci").mkdir(parents=True)
            slow = root / "scripts" / "ci" / "cmux-next-slow-checks.txt"
            slow.write_text(
                "[grp-a]\npython3 tests/test_alpha.py\n[grp-b]\npython3 tests/test_beta.py\n",
                encoding="utf-8",
            )
            steps = [
                ci_steps.Step(name="a", job="linux", run="g=grp-a scripts/ci/cmux-next-slow-checks.txt"),
                ci_steps.Step(name="b", job="linux", run="g=grp-b scripts/ci/cmux-next-slow-checks.txt"),
                ci_steps.Step(name="python-tests-reading-changes-1", job="linux", run="true"),
            ]
            orig_read = Path.read_text
            reads = [0]

            def counting_read(self_path: Path, *args, **kwargs):
                if self_path.name == "cmux-next-slow-checks.txt":
                    reads[0] += 1
                return orig_read(self_path, *args, **kwargs)

            with mock.patch.object(Path, "read_text", counting_read):
                got = ci_steps.covered_python_tests(steps, root)
            self.assertEqual(got, {"tests/test_alpha.py", "tests/test_beta.py"})
            self.assertEqual(reads[0], 1, "cmux-next-slow-checks.txt must be opened once per covered_python_tests call")

            # Verify run_job() does not call covered_python_tests twice when reuse_passes already computed it.
            class MissStore:
                write = False
                shadow = False
                nodiff_reuse = False
                clean_reuse = False
                error = ""
                stored = 0
                down = False
                write_down = False
                def lookup_many(self, items):
                    return {name: None for name, _k, _a in items}

            table = ci_steps.Table(jobs={"linux": "Linux"}, steps={s.name: s for s in steps}, setup={})
            with mock.patch.object(ci_steps, "covered_python_tests", wraps=ci_steps.covered_python_tests) as cov_spy, \
                 mock.patch.object(ci_steps, "tracked_files", return_value=[("a.txt", "100644", "abc")]), \
                 mock.patch.object(ci_steps, "head_tree", return_value="tree0"), \
                 mock.patch.object(ci_steps, "run_step", side_effect=lambda st, *a, **kw: ci_steps.Result(st, 0, 0.0, "")):
                rc = ci_steps.run_job(table, "linux", ["a.txt"], store=MissStore(), root=root, out=io.StringIO())
            self.assertEqual(rc, 0)
            self.assertEqual(cov_spy.call_count, 1, "run_job must reuse covered_python_tests from reuse_passes")

    def test_tree_key_streaming_matches_reference_formula(self) -> None:
        import hashlib as _hashlib

        with tempfile.TemporaryDirectory(prefix="cmux-tkey-") as td:
            root = Path(td)
            (root / "tests").mkdir()
            (root / "tests/test_dirty.py").write_bytes(b"def test_ok(): pass\n" * 5000)
            index_entries = [
                (b"100644 " + b"a" * 40 + b" 0", b"tests/test_dirty.py", "tests/test_dirty.py"),
                (b"100644 " + b"b" * 40 + b" 0", b"README.md", "README.md"),
            ]
            dirty_paths = [(b"tests/test_dirty.py", "tests/test_dirty.py")]
            got = ci_steps._tree_key(root, "ci/test-reads.txt", _snapshot=(index_entries, dirty_paths))

            ref = _hashlib.sha256(b"v2\0ci/test-reads.txt\0")
            ref.update(b"M\0" + index_entries[0][0] + b"\t" + index_entries[0][1] + b"\0")
            ref.update(b"P\0" + index_entries[1][1] + b"\0")
            ref.update(b"\0D\0" + dirty_paths[0][0] + b"\0" + (root / "tests/test_dirty.py").read_bytes())
            self.assertEqual(got, ref.hexdigest())



class PythonReadingChangesShardKeyTests(unittest.TestCase):
    """Per-shard step keys for python-tests-reading-changes-1..N hash only each shard's selected
    tests and their specific reads/imports/helpers, with zero false hits."""

    def _make_repo(self, root: Path) -> tuple[ci_steps.Table, list[tuple[str, str, str]]]:
        (root / "docs").mkdir(parents=True)
        (root / "tests").mkdir(parents=True)
        (root / "scripts/ci").mkdir(parents=True)
        (root / "docs/alpha.md").write_text("alpha v1\n", encoding="utf-8")
        (root / "docs/beta.md").write_text("beta v1\n", encoding="utf-8")
        (root / "docs/unrelated.md").write_text("unrelated v1\n", encoding="utf-8")
        (root / "tests/helper_alpha.py").write_text("VALUE = 1\n", encoding="utf-8")
        (root / "tests/guard_delta.py").write_text("def changed(): return []\n", encoding="utf-8")
        (root / "tests/test_alpha.py").write_text(
            "from pathlib import Path\n"
            "import helper_alpha\n"
            'DATA = (Path(__file__).resolve().parents[1] / "docs/alpha.md").read_text()\n',
            encoding="utf-8",
        )
        (root / "tests/test_beta.py").write_text(
            "from pathlib import Path\n"
            'DATA = (Path(__file__).resolve().parents[1] / "docs/beta.md").read_text()\n',
            encoding="utf-8",
        )
        (root / "tests/test_delta_guard.py").write_text(
            "from pathlib import Path\n"
            "import guard_delta\n"
            'DATA = (Path(__file__).resolve().parents[1] / "docs/unrelated.md").read_text()\n',
            encoding="utf-8",
        )
        (root / "tests/test-execution.toml").write_text(
            '[[test]]\npath = "tests/test_alpha.py"\nlane = "linux-guard"\n'
            '[[test]]\npath = "tests/test_beta.py"\nlane = "linux-guard"\n'
            '[[test]]\npath = "tests/test_delta_guard.py"\nlane = "linux-guard"\n',
            encoding="utf-8",
        )
        (root / "scripts/ci/python_tests_reading_changes.py").write_text("# runner v1\n", encoding="utf-8")
        (root / "scripts/ci/new_red_only.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
        files = [
            ("docs/alpha.md", "100644", "a1"),
            ("docs/beta.md", "100644", "b1"),
            ("docs/unrelated.md", "100644", "u1"),
            ("scripts/ci/new_red_only.sh", "100755", "nr1"),
            ("scripts/ci/python_tests_reading_changes.py", "100755", "ptrc1"),
            ("tests/guard_delta.py", "100644", "gd1"),
            ("tests/helper_alpha.py", "100644", "ha1"),
            ("tests/test-execution.toml", "100644", "reg1"),
            ("tests/test_alpha.py", "100644", "ta1"),
            ("tests/test_beta.py", "100644", "tb1"),
            ("tests/test_delta_guard.py", "100644", "td1"),
        ]
        own = ("scripts/ci/new_red_only.sh", "scripts/ci/python_tests_reading_changes.py")
        derived = ("docs/alpha.md", "docs/beta.md", "docs/unrelated.md")
        s1 = ci_steps.Step(
            name="python-tests-reading-changes-1",
            job="linux",
            run="bash scripts/ci/new_red_only.sh python-tests-reading-changes-1 -- python3 scripts/ci/python_tests_reading_changes.py --shard 1/2",
            inputs=own + derived,
            inputs_from="ci/test-reads.txt",
        )
        s2 = ci_steps.Step(
            name="python-tests-reading-changes-2",
            job="linux",
            run="bash scripts/ci/new_red_only.sh python-tests-reading-changes-2 -- python3 scripts/ci/python_tests_reading_changes.py --shard 2/2",
            inputs=own + derived,
            inputs_from="ci/test-reads.txt",
        )
        table = ci_steps.Table(
            jobs={"linux": "Linux"},
            steps={s1.name: s1, s2.name: s2},
            setup={},
            raw_inputs={s1.name: own, s2.name: own},
        )
        return table, files

    def _keys(self, root: Path, table: ci_steps.Table, files: list[tuple[str, str, str]],
              paths: list[str], covered: list[str] | None = None,
              env: dict[str, str] | None = None) -> dict[str, str]:
        env_map = dict(env or {})
        candidates = list(table.steps.values())
        scopes = ci_steps._python_reading_changes_shard_scopes(
            root, candidates, paths, covered or [], env_map, files
        )
        index = ci_steps.TrackedFilesIndex(files)
        out: dict[str, str] = {}
        for step in candidates:
            sc = scopes.get(step.name)
            k_idx = ci_steps.step_key(step, table, files, "tree0", paths, env_map, {},
                                      covered=covered, shard_scope=sc, _index=index)
            k_lin = ci_steps.step_key(step, table, files, "tree0", paths, env_map, {},
                                      covered=covered, shard_scope=sc, _index=None)
            self.assertEqual(k_idx, k_lin, f"index vs linear parity mismatch for {step.name}")
            out[step.name] = k_idx
        return out

    def test_empty_and_active_shards_ignore_unrelated_reads_and_covered_but_invalidate_real_deps(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-ptrc-key-") as td:
            root = Path(td)
            table, files = self._make_repo(root)

            base_keys = self._keys(root, table, files, ["docs/alpha.md"])

            files_beta_edit = [(p, m, "b2" if p == "docs/beta.md" else o) for p, m, o in files]
            self.assertEqual(self._keys(root, table, files_beta_edit, ["docs/alpha.md"]), base_keys)

            self.assertEqual(
                self._keys(root, table, files, ["docs/alpha.md"], covered=["tests/test_beta.py"]),
                base_keys,
            )

            files_alpha_edit = [(p, m, "a2" if p == "docs/alpha.md" else o) for p, m, o in files]
            after_alpha = self._keys(root, table, files_alpha_edit, ["docs/alpha.md"])
            self.assertNotEqual(after_alpha["python-tests-reading-changes-1"], base_keys["python-tests-reading-changes-1"])
            self.assertEqual(after_alpha["python-tests-reading-changes-2"], base_keys["python-tests-reading-changes-2"])

            files_helper_edit = [(p, m, "ha2" if p == "tests/helper_alpha.py" else o) for p, m, o in files]
            after_helper = self._keys(root, table, files_helper_edit, ["docs/alpha.md"])
            self.assertNotEqual(after_helper["python-tests-reading-changes-1"], base_keys["python-tests-reading-changes-1"])
            self.assertEqual(after_helper["python-tests-reading-changes-2"], base_keys["python-tests-reading-changes-2"])

            files_test_edit = [(p, m, "ta2" if p == "tests/test_alpha.py" else o) for p, m, o in files]
            after_test = self._keys(root, table, files_test_edit, ["docs/alpha.md"])
            self.assertNotEqual(after_test["python-tests-reading-changes-1"], base_keys["python-tests-reading-changes-1"])
            self.assertEqual(after_test["python-tests-reading-changes-2"], base_keys["python-tests-reading-changes-2"])

            files_runner_edit = [(p, m, "ptrc2" if p == "scripts/ci/python_tests_reading_changes.py" else o) for p, m, o in files]
            after_runner = self._keys(root, table, files_runner_edit, ["docs/alpha.md"])
            self.assertNotEqual(after_runner["python-tests-reading-changes-1"], base_keys["python-tests-reading-changes-1"])
            self.assertNotEqual(after_runner["python-tests-reading-changes-2"], base_keys["python-tests-reading-changes-2"])

            after_cov_alpha = self._keys(root, table, files, ["docs/alpha.md"], covered=["tests/test_alpha.py"])
            self.assertNotEqual(after_cov_alpha["python-tests-reading-changes-1"], base_keys["python-tests-reading-changes-1"])

    def test_guard_delta_selected_test_keys_on_changed_paths(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-ptrc-delta-") as td:
            root = Path(td)
            table, files = self._make_repo(root)
            k1 = self._keys(root, table, files, ["docs/unrelated.md"])
            k2 = self._keys(root, table, files, ["docs/unrelated.md", "README.md"])
            self.assertNotEqual(k1["python-tests-reading-changes-1"], k2["python-tests-reading-changes-1"])
            self.assertEqual(k1["python-tests-reading-changes-2"], k2["python-tests-reading-changes-2"])

    def test_fail_closed_on_recheck_head_out_and_push_over_cap(self) -> None:
        import python_tests_reading_changes as ptrc

        with tempfile.TemporaryDirectory(prefix="cmux-ptrc-fc-") as td:
            root = Path(td)
            table, files = self._make_repo(root)
            candidates = list(table.steps.values())
            self.assertEqual(
                ci_steps._python_reading_changes_shard_scopes(
                    root, candidates, ["docs/alpha.md"], [], {ptrc.RECHECK_ENV: "/tmp/r"}, files
                ),
                {},
            )
            self.assertEqual(
                ci_steps._python_reading_changes_shard_scopes(
                    root, candidates, ["docs/alpha.md"], [], {ptrc.HEAD_OUT_ENV: "/tmp/h"}, files
                ),
                {},
            )
            with mock.patch.object(ptrc, "CAP", 0):
                self.assertEqual(
                    ci_steps._python_reading_changes_shard_scopes(
                        root, candidates, ["docs/alpha.md"], [], {"GITHUB_EVENT_NAME": "push"}, files
                    ),
                    {},
                )


class ShellGuardsReadingChangesStepKeyTests(unittest.TestCase):
    """Narrowed step key for shell-guards-reading-changes hashes only the selected guards and
    their specific read files/helpers/submodules, with zero false hits."""

    def _make_repo(self, root: Path) -> tuple[ci_steps.Table, list[tuple[str, str, str]]]:
        (root / ".github/workflows").mkdir(parents=True)
        (root / "tests").mkdir(parents=True)
        (root / "scripts/ci").mkdir(parents=True)
        (root / "docs").mkdir(parents=True)
        (root / ".github/workflows/ci-guards.yml").write_text(
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_guard_alpha.sh\n"
            "      - run: bash tests/test_guard_beta.sh\n"
            "      - run: bash tests/test_guard_diff.sh\n",
            encoding="utf-8",
        )
        (root / "scripts/helper_alpha.sh").write_text("cat docs/alpha.md\n", encoding="utf-8")
        (root / "tests/test_guard_alpha.sh").write_text(
            "#!/usr/bin/env bash\n# reads-submodule: ghostty\nsource scripts/helper_alpha.sh\n",
            encoding="utf-8",
        )
        (root / "tests/test_guard_beta.sh").write_text(
            "#!/usr/bin/env bash\ncat docs/beta.md\n",
            encoding="utf-8",
        )
        (root / "tests/test_guard_diff.sh").write_text(
            "#!/usr/bin/env bash\ncat docs/diff_target.md\necho $CI_PATHS_FILE\n",
            encoding="utf-8",
        )
        (root / "docs/alpha.md").write_text("alpha\n", encoding="utf-8")
        (root / "docs/beta.md").write_text("beta\n", encoding="utf-8")
        (root / "docs/diff_target.md").write_text("diff\n", encoding="utf-8")
        (root / ".gitmodules").write_text("[submodule \"ghostty\"]\n  path = ghostty\n", encoding="utf-8")
        (root / "scripts/ci/shell_guards_reading_changes.py").write_text("# runner\n", encoding="utf-8")
        (root / "scripts/ci/new_red_only.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
        files = [
            (".github/workflows/ci-guards.yml", "100644", "wf1"),
            (".gitmodules", "100644", "gm1"),
            ("docs/alpha.md", "100644", "a1"),
            ("docs/beta.md", "100644", "b1"),
            ("docs/diff_target.md", "100644", "d1"),
            ("ghostty", "160000", "sub1"),
            ("scripts/ci/new_red_only.sh", "100755", "nr1"),
            ("scripts/ci/shell_guards_reading_changes.py", "100755", "sg1"),
            ("scripts/helper_alpha.sh", "100755", "ha1"),
            ("tests/test_guard_alpha.sh", "100755", "ga1"),
            ("tests/test_guard_beta.sh", "100755", "gb1"),
            ("tests/test_guard_diff.sh", "100755", "gd1"),
        ]
        own = ("scripts/ci/new_red_only.sh", "scripts/ci/shell_guards_reading_changes.py")
        derived = (
            "docs/alpha.md", "docs/beta.md", "docs/diff_target.md",
            "scripts/helper_alpha.sh", "tests/test_guard_alpha.sh",
            "tests/test_guard_beta.sh", "tests/test_guard_diff.sh",
        )
        step = ci_steps.Step(
            name="shell-guards-reading-changes",
            job="linux",
            run="bash scripts/ci/new_red_only.sh shell-guards-reading-changes -- python3 scripts/ci/shell_guards_reading_changes.py",
            inputs=own + derived,
            inputs_from="ci/shell-guard-reads.txt",
        )
        table = ci_steps.Table(
            jobs={"linux": "Linux"},
            steps={step.name: step},
            setup={},
            raw_inputs={step.name: own},
        )
        return table, files

    def _key(self, root: Path, table: ci_steps.Table, files: list[tuple[str, str, str]], paths: list[str]) -> str:
        step = table.steps["shell-guards-reading-changes"]
        scope = ci_steps._shell_guards_reading_changes_scope(root, paths, files)
        index = ci_steps.TrackedFilesIndex(files)
        k_idx = ci_steps.step_key(step, table, files, "tree0", paths, {}, {}, guard_scope=scope, _index=index)
        k_lin = ci_steps.step_key(step, table, files, "tree0", paths, {}, {}, guard_scope=scope, _index=None)
        self.assertEqual(k_idx, k_lin)
        return k_idx

    def test_zero_and_active_guard_hits_and_real_dependency_invalidations(self) -> None:
        with tempfile.TemporaryDirectory(prefix="cmux-sgrc-key-") as td:
            root = Path(td)
            table, files = self._make_repo(root)

            # 0 guards selected: unrelated edits in ci/shell-guard-reads.txt keep exact same key!
            k_zero_1 = self._key(root, table, files, ["README.md"])
            files_beta_edit = [(p, m, "b2" if p == "docs/beta.md" else o) for p, m, o in files]
            k_zero_2 = self._key(root, table, files_beta_edit, ["OTHER.md"])
            self.assertEqual(k_zero_1, k_zero_2)

            # Editing runner script invalidates even 0-guard key!
            files_runner_edit = [(p, m, "sg2" if p == "scripts/ci/shell_guards_reading_changes.py" else o) for p, m, o in files]
            self.assertNotEqual(k_zero_1, self._key(root, table, files_runner_edit, ["README.md"]))

            # Active guard (test_guard_alpha.sh via docs/alpha.md):
            k_alpha = self._key(root, table, files, ["docs/alpha.md"])
            self.assertNotEqual(k_alpha, k_zero_1)

            # Unrelated docs/beta.md edit does NOT bust alpha guard key!
            self.assertEqual(k_alpha, self._key(root, table, files_beta_edit, ["docs/alpha.md"]))

            # Editing docs/alpha.md, scripts/helper_alpha.sh, test_guard_alpha.sh, or ghostty submodule MUST bust!
            for target, new_oid in (
                ("docs/alpha.md", "a2"),
                ("scripts/helper_alpha.sh", "ha2"),
                ("tests/test_guard_alpha.sh", "ga2"),
                ("ghostty", "sub2"),
            ):
                mutated = [(p, m, new_oid if p == target else o) for p, m, o in files]
                self.assertNotEqual(k_alpha, self._key(root, table, mutated, ["docs/alpha.md"]), f"{target} must invalidate")

            # Diff-sensitive guard (test_guard_diff.sh reads $CI_PATHS_FILE) MUST invalidate when paths change!
            k_diff1 = self._key(root, table, files, ["docs/diff_target.md"])
            k_diff2 = self._key(root, table, files, ["docs/diff_target.md", "README.md"])
            self.assertNotEqual(k_diff1, k_diff2)



def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_CI_STEPS_INDEX_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
