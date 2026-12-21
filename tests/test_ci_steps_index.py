#!/usr/bin/env python3
"""Unit tests for TrackedFilesIndex, single-pass _git_tree_snapshot, and shared tree_cache in ci_steps.py."""
from __future__ import annotations

import io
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
            subprocess.run(["git", "init", "-q"], cwd=root, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=root, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=root, check=True)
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
            subprocess.run(["git", "add", "."], cwd=root, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=root, check=True)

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


if __name__ == "__main__":
    unittest.main()
