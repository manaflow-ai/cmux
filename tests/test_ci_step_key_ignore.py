#!/usr/bin/env python3
"""step_key reads a step's inputs through its `ignore` globs, as routed() does (CI v2 step 11).

Found by replaying 216 merged cmux PR heads: ios-kit's key moved for a SECURITY.md edit its route skips."""
from __future__ import annotations

import os
import sys
import tempfile
import textwrap
import tomllib
import io
import unittest
import unittest.mock
from dataclasses import replace
from pathlib import Path
from unittest import mock
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import ci_steps  # noqa: E402
import multiprocessing
import threading
import time


def table() -> ci_steps.Table:
    steps = textwrap.dedent('''
        [step.s]
        job = "linux"
        inputs = ["pkg/**"]
        ignore = ["pkg/*.md", "!pkg/keep.md"]
        run = "true"
    ''')
    return ci_steps.parse(tomllib.loads(f'[jobs]\nlinux = "l"\nadvisory = "a"\n{steps}'))


class StepGlobCacheTest(unittest.TestCase):
    def test_compilation_is_reused_without_changing_matching(self) -> None:
        pattern = ci_steps.glob_pattern
        pattern.cache_clear()
        self.addCleanup(pattern.cache_clear)
        globs = ["pkg/**", "**/*.rs", "pkg/*.md", "pkg/?", "pkg/**/a.py", "literal.[x]"]
        paths = ["pkg/NOTE.md", "pkg/keep.md", "pkg/deep/a.py", "pkg/a.py", "a.rs", "pkg/x", "literal.[x]"]
        expected = [[bool(pattern.__wrapped__(g).match(p)) for p in paths] for g in globs]
        for _ in range(5):
            self.assertEqual([[bool(pattern(g).match(p)) for p in paths] for g in globs], expected)
        info = pattern.cache_info()
        self.assertEqual(info.misses, len(globs))
        self.assertEqual(info.hits, 5 * len(globs) * len(paths) - len(globs))
        self.assertEqual(info.maxsize, 4096)
        self.assertIs(pattern("pkg/**"), pattern("pkg/**"))


class InputMatcherTest(unittest.TestCase):
    @staticmethod
    def reference(globs):
        patterns = [ci_steps.glob_pattern(g) for g in globs]
        return lambda path: any(p.match(path) for p in patterns)

    def test_literal_and_wildcard_matching_preserves_original_decisions(self) -> None:
        from itertools import combinations

        globs = ("literal.[x]", "a/b", "a/?", "**/target?.txt", "pkg/**",
                 "line\nbreak", "é.txt", "a\\b", "**/a.py")
        paths = ("", "literal.[x]", "literal.x", "a", "a/b", "a/b/c", "a/é",
                 "target1.txt", "nested/target2.txt", "target12.txt", "pkg/x/y",
                 "pkg", "line\nbreak", "line\nbreak\n", "é.txt", "a\\b",
                 "a.py", "deep/a.py", "a/b\n")
        for n in range(4):
            for subset in combinations(globs, n):
                expected = self.reference(subset)
                actual = ci_steps.input_matcher(iter(subset))
                self.assertEqual([actual(p) for p in paths], [expected(p) for p in paths],
                                 subset)

    def test_large_literal_map_compiles_only_the_wildcards(self) -> None:
        globs = [f"tests/generated/{i:04d}.py" for i in range(1200)]
        with mock.patch.object(ci_steps, "glob_pattern", wraps=ci_steps.glob_pattern) as compile_glob:
            match = ci_steps.input_matcher([*globs, "pkg/**", "test?.py"])
            self.assertTrue(match(globs[-1]))
            self.assertTrue(match("pkg/deep/file"))
            self.assertTrue(match("test1.py"))
            self.assertFalse(match("tests/generated/missing.py"))
        self.assertEqual(compile_glob.call_args_list, [mock.call("pkg/**"), mock.call("test?.py")])

    def test_route_and_real_and_shadow_keys_match_the_reference(self) -> None:
        t = table()
        step = replace(t.steps["s"], inputs=("literal.[x]", "pkg/**", "src/*.py"),
                       key="diff", key_inputs=("literal.[x]", "pkg/**"))
        files = [(p, "100644", str(i)) for i, p in enumerate(
            ("literal.[x]", "literal.x", "pkg/NOTE.md", "pkg/keep.md", "src/a.py",
             "src/deep/b.py", "other", "pkg/line\nbreak"))]
        paths = [p for p, _, _ in files]
        base = {p: "100644 old" for p in paths}

        def results():
            return ([ci_steps.routed(step, [p], pr_scope=narrow)
                     for narrow in (False, True) for p in paths],
                    ci_steps.step_key(step, t, files, "tree", paths, {}),
                    ci_steps.shadow_keys(step, t, files, "tree", paths, {}, {}, base))

        actual = results()
        with mock.patch.object(ci_steps, "input_matcher", side_effect=self.reference):
            self.assertEqual(actual, results())


class StepKeyIgnoreTest(unittest.TestCase):
    def test_a_path_the_step_ignores_leaves_its_key_alone(self) -> None:
        t = table()
        step = t.steps["s"]
        old = [("pkg/a.swift", "100644", "1"), ("pkg/NOTE.md", "100644", "1"), ("pkg/keep.md", "100644", "1")]
        note = [old[0], ("pkg/NOTE.md", "100644", "2"), old[2]]
        kept = [old[0], old[1], ("pkg/keep.md", "100644", "2")]

        def key(files, paths):
            return ci_steps.step_key(step, t, files, "t", paths, {})

        self.assertEqual(key(old, None), key(note, None))
        self.assertEqual(key(old, []), key(note, ["pkg/NOTE.md"]))
        self.assertNotEqual(key(old, None), key(kept, None))
        self.assertFalse(ci_steps.routed(step, ["pkg/NOTE.md"]))
        self.assertTrue(ci_steps.routed(step, ["pkg/keep.md"]))



class BuiltInputsTreeKeyTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    @staticmethod
    def _init_repo(files: dict[str, str]) -> Path:
        import subprocess
        import tempfile

        root = Path(tempfile.mkdtemp())
        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        git = ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(root)], check=True, env=git_env)
        for rel, content in files.items():
            p = root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        subprocess.run([*git, "add", "-A"], check=True, env=git_env)
        subprocess.run([*git, "commit", "-q", "-m", "init"], check=True, env=git_env)
        return root

    @staticmethod
    def _commit_all(root: Path, msg: str = "edit") -> None:
        import subprocess

        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        git = ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True, env=git_env)
        subprocess.run([*git, "commit", "-q", "-m", msg], check=True, env=git_env)

    def test_unrelated_source_edits_keep_tree_key_stable(self) -> None:
        import shutil

        guards_wf = next(g for g in ci_steps.BUILT_INPUTS_SPARSE if g.endswith("ci-guards.yml"))
        root = self._init_repo({
            "Packages/App/Sources/View.swift": "struct View {}\n",
            "webviews/src/app.ts": "export const x = 1;\n",
            "docs/guide.md": "# Guide\n",
            "tests/test_a.py": "DOC = ROOT / \"docs/guide.md\"\n",
            "tests/test_a.sh": "cat docs/guide.md\n",
            "tests/test-execution.d/a.toml": "[[test]]\npath = \"tests/test_a.py\"\nlane = \"linux-guard\"\n",
            "scripts/helper.sh": "echo ok\n",
            "scripts/ci/focused_tests.py": "# builder\n",
            guards_wf: "run: bash tests/test_a.sh\n",
        })
        self.addCleanup(shutil.rmtree, root, True)

        py_before = ci_steps._tree_key(root, "ci/test-reads.txt")
        sh_before = ci_steps._tree_key(root, "ci/shell-guard-reads.txt")
        self.assertIsNotNone(py_before)
        self.assertIsNotNone(sh_before)

        # Unstaged edits to unrelated Swift/TS/doc files leave both keys unchanged.
        (root / "Packages/App/Sources/View.swift").write_text("struct View { let a = 1 }\n")
        (root / "webviews/src/app.ts").write_text("export const x = 2;\n")
        (root / "docs/guide.md").write_text("# Updated guide\n")
        self.assertEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_before)
        self.assertEqual(ci_steps._tree_key(root, "ci/shell-guard-reads.txt"), sh_before)

        # Committed edits to those unrelated files also leave both keys unchanged.
        self._commit_all(root, "unrelated edits")
        self.assertEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_before)
        self.assertEqual(ci_steps._tree_key(root, "ci/shell-guard-reads.txt"), sh_before)

        # Adding a new tracked file changes path inventory, so both keys invalidate (fail-closed).
        (root / "docs/new.md").write_text("# New\n")
        self._commit_all(root, "add tracked path")
        py_after_add = ci_steps._tree_key(root, "ci/test-reads.txt")
        sh_after_add = ci_steps._tree_key(root, "ci/shell-guard-reads.txt")
        self.assertNotEqual(py_after_add, py_before)
        self.assertNotEqual(sh_after_add, sh_before)

        # Editing a shell helper invalidates shell-guard-reads only, not test-reads.
        (root / "scripts/helper.sh").write_text("echo changed\n")
        self.assertEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_after_add)
        self.assertNotEqual(ci_steps._tree_key(root, "ci/shell-guard-reads.txt"), sh_after_add)
        self._commit_all(root, "edit shell helper")
        self.assertEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_after_add)
        self.assertNotEqual(ci_steps._tree_key(root, "ci/shell-guard-reads.txt"), sh_after_add)

        # Editing a Python test or test registry fragment invalidates test-reads.
        py_base = ci_steps._tree_key(root, "ci/test-reads.txt")
        (root / "tests/test_a.py").write_text("DOC = ROOT / \"docs/new.md\"\n")
        self.assertNotEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_base)
        self._commit_all(root, "edit test")
        py_after_test = ci_steps._tree_key(root, "ci/test-reads.txt")
        self.assertNotEqual(py_after_test, py_base)

        (root / "tests/test-execution.d/a.toml").write_text(
            "[[test]]\npath = \"tests/test_a.py\"\nlane = \"mac\"\n"
        )
        self.assertNotEqual(ci_steps._tree_key(root, "ci/test-reads.txt"), py_after_test)

        # Editing ci-guards.yml invalidates shell-guard-reads.
        sh_base = ci_steps._tree_key(root, "ci/shell-guard-reads.txt")
        (root / guards_wf).write_text("run: bash tests/test_b.sh\n")
        self.assertNotEqual(ci_steps._tree_key(root, "ci/shell-guard-reads.txt"), sh_base)

    def test_scoped_git_status_parallel_dirty_prefetch_bit_exact_and_parallel_step_keys(self) -> None:
        import hashlib
        import shutil

        # Verify pathspecs collapse cleanly to minimal builder roots (avoiding 91k-file whole-repo git status).
        guards_wf = next(g for g in ci_steps.BUILT_INPUTS_SPARSE if g.endswith("ci-guards.yml"))
        specs = ci_steps._built_inputs_dirty_pathspecs()
        self.assertEqual(specs, (guards_wf, "scripts", "tests"))

        # Build a repo with 24 dirty files under tests/ and scripts/ to exercise the >=16 parallel dirty prefetch path.
        init_files = {
            "Packages/App/Foo.swift": "struct Foo {}\n",
            "scripts/ci/focused_tests.py": "# v1\n",
            "scripts/ci/shell_guards_reading_changes.py": "# v1\n",
            guards_wf: "name: guards\n",
        }
        for i in range(20):
            init_files[f"tests/test_m{i:02d}.py"] = f"X = {i}\n"
            init_files[f"tests/test_s{i:02d}.sh"] = f"echo {i}\n"
        root = self._init_repo(init_files)
        self.addCleanup(shutil.rmtree, root, True)

        # Dirty all 20 .py and 20 .sh files plus an unrelated Swift file.
        (root / "Packages/App/Foo.swift").write_text("struct Foo { let y = 1 }\n", encoding="utf-8")
        for i in range(20):
            (root / f"tests/test_m{i:02d}.py").write_text(f"X = {i + 100}\n", encoding="utf-8")
            (root / f"tests/test_s{i:02d}.sh").write_text(f"echo {i + 100}\n", encoding="utf-8")
        # Also remove one dirty file to verify OSError -> b"-" parity.
        (root / "tests/test_m19.py").unlink()

        snap = ci_steps._git_tree_snapshot(root)
        self.assertIsNotNone(snap)
        assert snap is not None
        index_entries, dirty_paths = snap
        # Unrelated dirty Swift file is excluded by scoped git status pathspecs.
        self.assertNotIn("Packages/App/Foo.swift", {p for _, p in dirty_paths})

        # Compute reference bit-exact SHA-256 directly without fast_prefixes or parallel prefetch.
        for name in ("ci/test-reads.txt", "ci/shell-guard-reads.txt"):
            matcher = ci_steps._built_inputs_content_matcher(name)
            ref = hashlib.sha256(f"v2\0{name}\0".encode())
            for meta, pb, p in index_entries:
                if matcher(p):
                    ref.update(b"M\0" + meta + b"\t" + pb + b"\0")
                else:
                    ref.update(b"P\0" + pb + b"\0")
            for pb, p in dirty_paths:
                if not matcher(p):
                    continue
                ref.update(b"\0D\0" + pb + b"\0")
                try:
                    ref.update((root / p).read_bytes())
                except OSError:
                    ref.update(b"-")
            dcache: dict[str, object] = {}
            got = ci_steps._tree_key(root, name, _snapshot=snap, _dirty_cache=dcache)
            self.assertEqual(got, ref.hexdigest(), f"bit-exact mismatch for {name}")
            self.assertGreaterEqual(len(dcache), 20)

        # Verify reuse_passes parallel step_key computation (>=4 candidates) matches serial step_key bit-for-bit.
        steps = [
            ci_steps.Step(
                name=f"step-{i}",
                job="linux",
                run=f"echo {i}",
                inputs=(f"tests/test_m{i:02d}.py", "scripts/ci/focused_tests.py"),
            )
            for i in range(6)
        ]
        table = ci_steps.Table(
            jobs={"linux": "Linux"},
            setup={},
            tools={},
            steps={s.name: s for s in steps},
            raw_inputs={s.name: s.inputs for s in steps},
        )
        files = ci_steps.tracked_files(root)
        tree = ci_steps.head_tree(root)
        assert files is not None and tree is not None
        index = ci_steps.TrackedFilesIndex(files)
        expected = {
            s.name: ci_steps.step_key(s, table, files, tree, ["tests/test_m00.py"], {}, {}, _index=index)
            for s in steps
        }

        class _MissStore:
            shadow = False
            nodiff_reuse = False
            clean_reuse = False

            def lookup_many(self, items):
                return {name: None for name, _k, _a in items}

        _reused, got_keys, _audit = ci_steps.reuse_passes(
            table, steps, ["tests/test_m00.py"], _MissStore(), {}, root
        )
        self.assertEqual(got_keys, expected)

    def test_cli_only_land_gates_loads_once_writes_names_and_handles_empty(self) -> None:
        import contextlib
        import io
        import shutil
        import tempfile

        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        table_path = tmp / "steps.toml"
        table_path.write_text(
            '[jobs]\nlinux = "Linux"\n\n'
            '[step.gate-a]\njob = "linux"\nrun = "echo gate-a-ok"\ninputs = ["a.txt"]\nland_gate = true\n\n'
            '[step.non-gate]\njob = "linux"\nrun = "echo non-gate"\ninputs = ["a.txt"]\n',
            encoding="utf-8",
        )
        paths_hit = tmp / "changed-hit.txt"
        paths_hit.write_text("a.txt\n", encoding="utf-8")
        paths_miss = tmp / "changed-miss.txt"
        paths_miss.write_text("unrelated.txt\n", encoding="utf-8")
        names_out = tmp / "names.txt"

        buf = io.StringIO()
        with mock.patch.dict(os.environ, {"CI_STEP_RESULTS": "off"}, clear=False), contextlib.redirect_stdout(buf):
            rc = ci_steps.main([
                "--table", str(table_path), "run", "--job", "linux",
                "--paths-file", str(paths_hit),
                "--only-land-gates", "--land-gates-names-out", str(names_out),
            ])
        self.assertEqual(rc, 0, buf.getvalue())
        self.assertIn("routed land_gate steps: gate-a", buf.getvalue())
        self.assertEqual(names_out.read_text(encoding="utf-8").strip(), "gate-a")

        buf_empty = io.StringIO()
        with mock.patch.dict(os.environ, {"CI_STEP_RESULTS": "off"}, clear=False), contextlib.redirect_stdout(buf_empty):
            rc_empty = ci_steps.main([
                "--table", str(table_path), "run", "--job", "linux",
                "--paths-file", str(paths_miss),
                "--only-land-gates", "--land-gates-names-out", str(names_out),
            ])
        self.assertEqual(rc_empty, 0, buf_empty.getvalue())
        self.assertIn("routed land_gate steps: none", buf_empty.getvalue())
        self.assertEqual(names_out.read_text(encoding="utf-8").strip(), "")


class StepResultsOidcCacheAndPostTest(unittest.TestCase):
    def _start_server(self, *, reject_first_token: bool = False):
        import http.server
        import json
        import threading

        state = {"mints": 0, "lookups": 0, "posts": [], "auth_seen": [], "lock": threading.Lock()}

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                if self.path.startswith("/token"):
                    with state["lock"]:
                        state["mints"] += 1
                        n = state["mints"]
                        tok = f"tok-{n}"
                    body = json.dumps({"value": tok}).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(body)
                    return
                auth = self.headers.get("Authorization", "")
                with state["lock"]:
                    state["auth_seen"].append(auth)
                    state["lookups"] += 1
                if reject_first_token and auth == "Bearer tok-1":
                    self.send_response(401)
                    self.end_headers()
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                payload = json.loads(self.rfile.read(length))
                auth = self.headers.get("Authorization", "")
                with state["lock"]:
                    state["auth_seen"].append(auth)
                    state["posts"].append(payload["step"])
                self.send_response(200)
                self.end_headers()

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        base = f"http://127.0.0.1:{server.server_address[1]}"
        return base, state

    def test_oidc_token_is_cached_within_ttl_and_refreshed_after_ttl(self) -> None:
        base, state = self._start_server()
        now = [1000.0]
        with mock.patch.object(ci_steps.time, "monotonic", side_effect=lambda: now[0]):
            store = ci_steps.StepResults(base, True, {"repo": "o/r"}, oidc=(f"{base}/token", "req"))
            for i in range(5):
                self.assertIsNone(store.lookup(f"k{i}", f"step-{i}"))
            self.assertEqual(state["mints"], 1, "one OIDC mint across all lookups within TTL")
            self.assertTrue(all(a == "Bearer tok-1" for a in state["auth_seen"]))

            ci_steps._post_many(store, [(f"k{i}", f"step-{i}", "pass", 1.0, False) for i in range(6)])
            self.assertEqual(state["mints"], 2, "one fresh OIDC mint shared across all concurrent writes")
            self.assertEqual(store.stored, 6)
            self.assertEqual(sorted(state["posts"]), [f"step-{i}" for i in range(6)])
            self.assertTrue(all(a == "Bearer tok-2" for a in state["auth_seen"][5:]))

            # Advance clock past OIDC_TOKEN_TTL: next call mints a fresh token.
            now[0] += ci_steps.OIDC_TOKEN_TTL + 1.0
            store.post("k-after", "step-after", "pass", 1.0)
            self.assertEqual(state["mints"], 3)
            self.assertEqual(state["auth_seen"][-1], "Bearer tok-3")
            self.assertEqual(store.stored, 7)

    def test_401_invalidates_cached_oidc_token_and_retries(self) -> None:
        base, state = self._start_server(reject_first_token=True)
        store = ci_steps.StepResults(base, True, {"repo": "o/r"}, oidc=(f"{base}/token", "req"))
        self.assertIsNone(store.lookup("k1", "s1"))
        self.assertEqual(state["mints"], 2)
        self.assertEqual(store.error, "")

    def test_post_many_preserves_write_down_short_circuit(self) -> None:
        store = ci_steps.StepResults("http://127.0.0.1:1", True, {"repo": "o/r"}, timeout=0.2)
        store.write_down = True
        with mock.patch.object(ci_steps.urllib.request, "urlopen", side_effect=AssertionError("must skip")):
            ci_steps._post_many(store, [("k1", "s1", "pass", 1.0, False), ("k2", "s2", "pass", 1.0, False)])
        self.assertEqual(store.stored, 0)


class FocusedTestsSingleParseTest(unittest.TestCase):
    def test_raw_reads_parses_once_and_matches_full_asserted_only(self) -> None:
        import ast
        import focused_tests

        sources = [
            (
                "import pathlib\n"
                "DOC = ROOT / \"docs\" / \"guide.md\"\n"
                "def test_x(self):\n"
                "    self.assertIn(\"plans/sub/\", out)\n"
            ),
            (
                "def test_enum(self):\n"
                "    list((ROOT / \"docs/dir\").glob(\"*\"))\n"
                "    self.assertIn(\"plans/only-asserted/\", out)\n"
            ),
        ]
        for source in sources:
            with mock.patch.object(focused_tests.ast, "parse", wraps=ast.parse) as parse_mock:
                declared, expected, enumerates = focused_tests._raw_reads(source)
            self.assertEqual(parse_mock.call_count, 1)
            self.assertEqual(declared, focused_tests.declared_reads(source))
            if enumerates and declared:
                self.assertEqual(expected, focused_tests.asserted_only(source) & declared)
            else:
                self.assertEqual(expected, set())


class PrRouterTableMemoTest(unittest.TestCase):
    def test_routing_table_memoizes_and_invalidates_on_edit(self) -> None:
        import os
        import shutil
        import tempfile
        import pr_router

        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "ci").mkdir()
        steps_toml = tmp / "ci/steps.toml"
        steps_toml.write_text(
            "[jobs]\nlinux = \"l\"\n\n[step.alpha]\njob = \"linux\"\ninputs = [\"a/**\"]\nrun = \"true\"\n",
            encoding="utf-8",
        )
        pr_router._TABLE_CACHE.clear()
        with mock.patch.object(ci_steps, "parse", wraps=ci_steps.parse) as parse_mock:
            first = pr_router.RoutingTable(steps_toml).load()
            second = pr_router.RoutingTable(steps_toml).load()
            self.assertIs(first, second)
            self.assertEqual(parse_mock.call_count, 1)

            # Mutate steps.toml (bump size and mtime): must reload fresh table.
            steps_toml.write_text(
                "[jobs]\nlinux = \"l\"\n\n[step.alpha]\njob = \"linux\"\ninputs = [\"a/**\"]\nrun = \"true\"\n"
                "\n[step.beta]\njob = \"linux\"\ninputs = [\"b/**\"]\nrun = \"true\"\n",
                encoding="utf-8",
            )
            st = steps_toml.stat()
            os.utime(steps_toml, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000))
            third = pr_router.RoutingTable(steps_toml).load()
            self.assertIn("beta", third.steps)
            self.assertEqual(parse_mock.call_count, 2)

        # Mocked ci_steps.load bypasses memoization.
        sentinel = object()
        with mock.patch.object(ci_steps, "load", return_value=sentinel) as load_mock:
            self.assertIs(pr_router.RoutingTable(steps_toml).load(), sentinel)
            self.assertEqual(load_mock.call_count, 1)

class PrismActionCacheTest(unittest.TestCase):
    """Plain-HTTPS prism-blobs /ac/<scope>/<digest64> + POST /ac/has integration in ci_steps."""

    def _start_server(self):
        import http.server
        import json
        import threading

        objects: dict[str, bytes] = {}
        seen: list[tuple[str, str, str, str]] = []
        rw_token = "team-rw-token"
        ro_token = "cloud-vm-ro-token"
        tenant_tokens = {"acme-token": "acme"}

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                pass

            def _auth(self):
                auth = self.headers.get("Authorization", "")
                if not auth.startswith("Bearer "):
                    return None
                tok = auth[7:]
                if tok == rw_token:
                    return ("", False)
                if tok == ro_token:
                    return ("", True)
                if tok in tenant_tokens:
                    return (f"x/{tenant_tokens[tok]}/", False)
                return None

            def do_POST(self):
                ident = self._auth()
                seen.append(("POST", self.path, self.headers.get("Authorization", ""), self.headers.get("User-Agent", "")))
                if ident is None:
                    self.send_response(401)
                    self.end_headers()
                    return
                ns, _ro = ident
                if self.path != "/ac/has":
                    self.send_response(404)
                    self.end_headers()
                    return
                n = int(self.headers.get("Content-Length", "0"))
                lines = self.rfile.read(n).decode("utf-8").splitlines()
                hits = [l.strip() for l in lines if l.strip() and f"{ns}ac/{l.strip()}" in objects]
                out = "\n".join(hits).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def do_GET(self):
                ident = self._auth()
                seen.append(("GET", self.path, self.headers.get("Authorization", ""), self.headers.get("User-Agent", "")))
                if ident is None:
                    self.send_response(401)
                    self.end_headers()
                    return
                ns, _ro = ident
                data = objects.get(f"{ns}{self.path.lstrip('/')}")
                if data is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_PUT(self):
                ident = self._auth()
                seen.append(("PUT", self.path, self.headers.get("Authorization", ""), self.headers.get("User-Agent", "")))
                if ident is None:
                    self.send_response(401)
                    self.end_headers()
                    return
                ns, ro = ident
                n = int(self.headers.get("Content-Length", "0"))
                data = self.rfile.read(n)
                if ro or ns != "":
                    self.send_response(403)
                    self.end_headers()
                    return
                objects[f"{ns}{self.path.lstrip('/')}"] = data
                self.send_response(201)
                self.end_headers()

            def do_DELETE(self):
                ident = self._auth()
                seen.append(("DELETE", self.path, self.headers.get("Authorization", ""), self.headers.get("User-Agent", "")))
                if ident is None:
                    self.send_response(401)
                    self.end_headers()
                    return
                ns, ro = ident
                if ro or ns != "":
                    self.send_response(403)
                    self.end_headers()
                    return
                objects.pop(f"{ns}{self.path.lstrip('/')}", None)
                self.send_response(204)
                self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        t.start()
        self.addCleanup(srv.shutdown)
        self.addCleanup(srv.server_close)
        return f"http://127.0.0.1:{srv.server_address[1]}", objects, seen

    def test_scope_format_and_tenant_isolation(self) -> None:
        self.assertEqual(ci_steps.prism_ac_scope("web-typecheck"), "step.web-typecheck")
        self.assertEqual(ci_steps.prism_ac_scope("web-typecheck", tenant="acme"), "x.acme.step.web-typecheck")
        self.assertEqual(ci_steps.prism_ac_scope("web-typecheck", tenant="x/ACME"), "x.acme.step.web-typecheck")
        long_scope = ci_steps.prism_ac_scope("very-long-step-name-" * 5, tenant="external-tenant")
        self.assertLessEqual(len(long_scope), 64)
        self.assertRegex(long_scope, ci_steps.PRISM_AC_SCOPE_RE)

    def test_batch_has_get_put_readonly_403_eviction_and_tenant_isolation(self) -> None:
        url, objects, seen = self._start_server()
        k1 = "a" * 64
        k2 = "b" * 64

        # 1. Trusted writer posts k1 pass and ignores @shadow-* writes.
        rw = ci_steps.PrismActionCache(url, "team-rw-token", write=True, meta={"run_url": "https://run/1", "runner": "r1"})
        rw.post(k1, "web-typecheck", "pass", 12.3)
        rw.post(k1, "web-typecheck@shadow-nodiff", "pass", 12.3)
        self.assertEqual(rw.stored, 1)
        self.assertIn(f"ac/step.web-typecheck/{k1}", objects)

        # 2. Cloud VM with PRISM_READ_TOKEN gets standalone PrismActionCache from StepResults.from_env!
        cloud_store = ci_steps.StepResults.from_env({
            "CI_PRISM_AC_URL": url,
            "PRISM_READ_TOKEN": "cloud-vm-ro-token",
            "PRISM_DAEMON_SOCKET": "",
        })
        self.assertIsInstance(cloud_store, ci_steps.PrismActionCache)
        self.assertTrue(cloud_store.read_only)
        self.assertFalse(cloud_store.write)

        # 3. lookup_many uses ONE POST /ac/has and fetches ONLY k1 (zero GET for k2!).
        seen.clear()
        found = cloud_store.lookup_many([("web-typecheck", k1, False), ("rust-clippy", k2, False)])
        self.assertIsNotNone(found["web-typecheck"])
        self.assertEqual(found["web-typecheck"]["run_url"], "https://run/1")
        self.assertIsNone(found["rust-clippy"])
        methods = [m for m, *_ in seen]
        self.assertEqual(methods, ["POST", "GET"])
        self.assertTrue(all(ua == ci_steps.USER_AGENT for *_r, ua in seen))

        # 4. Read-only 403 on PUT degrades gracefully (latches read_only=True, no error set).
        forced_rw_with_ro_token = ci_steps.PrismActionCache(url, "cloud-vm-ro-token", write=True, read_only=False)
        forced_rw_with_ro_token.post(k2, "rust-clippy", "pass", 5.0)
        self.assertTrue(forced_rw_with_ro_token.read_only)
        self.assertEqual(forced_rw_with_ro_token.error, "")
        self.assertNotIn(f"ac/step.rust-clippy/{k2}", objects)

        # 5. External tenant cannot read Manaflow org entries (both server-side and client-side isolation).
        ext = ci_steps.StepResults.from_env({
            "CI_PRISM_AC_URL": url,
            "CI_PRISM_AC_TOKEN": "acme-token",
            "CI_PRISM_AC_TENANT": "acme",
            "PRISM_DAEMON_SOCKET": "",
        })
        self.assertIsInstance(ext, ci_steps.PrismActionCache)
        self.assertIsNone(ext.lookup(k1, "web-typecheck"))
        self.assertEqual(ext.has_many([(k1, "web-typecheck")]), set())

        # 6. Dual-tier StepResults falls back to prism_ac when controller is down and evicts via DELETE on audit fail!
        dual = ci_steps.StepResults("http://127.0.0.1:1", True, {"run_url": "u"}, timeout=0.2, prism_ac=rw)
        dual.down = True  # Simulate unreachable controller (e.g. off-tailnet or outage).
        fallback_hits = dual.lookup_many([("web-typecheck", k1, False)])
        self.assertIsNotNone(fallback_hits["web-typecheck"])
        dual.write_down = True  # Controller write down; prism_ac still receives fail-closed eviction!
        dual.post(k1, "web-typecheck", "fail", 3.0, audit=True)
        self.assertNotIn(f"ac/step.web-typecheck/{k1}", objects)
        self.assertIsNone(cloud_store.lookup(k1, "web-typecheck"))




class WebviewsTypecheckCleanHeadReuseTest(unittest.TestCase):
    """fast_gate_webviews_checks.py --only typecheck promotes clean head passes to diff-free tree keys
    while refusing webviews-checks (--skip typecheck) and never caching base-excused or optional-only passes."""

    def _table(self, run: str, name: str = "webviews-typecheck") -> ci_steps.Table:
        step = ci_steps.Step(
            name=name,
            job="linux",
            run=run,
            inputs=("webviews/**", "scripts/ci/fast_gate_webviews_checks.py"),
        )
        return ci_steps.Table(steps={name: step}, setup={}, tools={}, jobs=("linux",))

    def test_typecheck_only_is_clean_candidate_but_skip_typecheck_is_refused(self):
        tc = ci_steps.Step(
            name="webviews-typecheck",
            job="linux",
            run=(
                'if [[ "${GITHUB_EVENT_NAME:-}" == pull_request ]]; then\n'
                '  python3 -I ../scripts/ci/fast_gate_webviews_checks.py --no-install --repo .. '
                '--base "$(git rev-parse HEAD^1)" --only typecheck\n'
                "else\n  bun run typecheck\nfi\n"
            ),
        )
        checks_step = ci_steps.Step(
            name="webviews-checks",
            job="linux",
            run='python3 -I scripts/ci/fast_gate_webviews_checks.py --base "$(git rev-parse HEAD^1)" --skip typecheck',
        )
        multi = ci_steps.Step(
            name="webviews-multi",
            job="linux",
            run='python3 -I scripts/ci/fast_gate_webviews_checks.py --base "$(git rev-parse HEAD^1)" --only typecheck --only check:design-tokens',
        )
        self.assertTrue(ci_steps._uses_webviews_typecheck_gate(tc))
        self.assertTrue(ci_steps._clean_head_tree_candidate(tc))
        self.assertFalse(ci_steps._uses_webviews_typecheck_gate(checks_step))
        self.assertFalse(ci_steps._clean_head_tree_candidate(checks_step))
        self.assertFalse(ci_steps._uses_webviews_typecheck_gate(multi))
        self.assertFalse(ci_steps._clean_head_tree_candidate(multi))

    def test_clean_head_pass_reuses_across_different_pr_diffs(self):
        run = (
            "# fast_gate_webviews_checks.py --no-install --repo .. --only typecheck\n"
            "echo 'webviews checks: all passed'\n"
        )
        table = self._table(run)
        files = [("webviews/src/App.tsx", "100644", "a" * 40), ("docs/a.md", "100644", "b" * 40)]

        class MemStore:
            write = True
            write_down = False
            shadow = False
            nodiff_reuse = True
            clean_reuse = True
            error = ""
            url = "https://mem.test"
            stored = 0

            def __init__(self):
                self.entries = {}
                self.posts = []

            def lookup(self, key, step, audit=False):
                return self.entries.get((step, key))

            def post(self, key, step, status, seconds, audit=False):
                self.posts.append((step, key, status, audit))
                if status == "pass":
                    self.entries[(step, key)] = {"run_url": "https://run/1", "runner": "r1", "seconds": seconds}
                    self.stored += 1
                elif status == "fail":
                    self.entries.pop((step, key), None)

        store = MemStore()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with unittest.mock.patch.dict(os.environ, {"CI_STEP_AUDIT_PERCENT": "0"}), \
                    unittest.mock.patch.object(ci_steps, "tracked_files", return_value=files), \
                    unittest.mock.patch.object(ci_steps, "head_tree", return_value="t" * 40), \
                    unittest.mock.patch.object(ci_steps, "job_blocks", return_value={}):
                # First PR touches webviews/src/App.tsx -> miss, runs, clean pass stored under diff-free tree key.
                rc1 = ci_steps.run_job(table, "linux", ["webviews/src/App.tsx"], root=root, store=store, out=io.StringIO())
                self.assertEqual(rc1, 0)
                self.assertEqual(len(store.posts), 1)
                self.assertEqual(store.posts[0][2], "pass")
                # Second PR has the same tree but a DIFFERENT changed-paths list -> instant cache HIT!
                out2 = io.StringIO()
                rc2 = ci_steps.run_job(table, "linux", ["webviews/src/App.tsx", "docs/a.md"], root=root, store=store, out=out2)
                self.assertEqual(rc2, 0)
                self.assertEqual(len(store.posts), 1)
                self.assertIn("Reused:", out2.getvalue())

    def test_excused_webviews_typecheck_never_writes_and_evicts_on_audit(self):
        # Test both EXCUSED_FILE_ENV marker AND defense-in-depth stdout marker fallback.
        for label, run in (
            (
                "excused-file",
                "# fast_gate_webviews_checks.py --no-install --repo .. --only typecheck\n"
                'printf "typecheck:base-excused\n" >> "$CI_NEW_RED_ONLY_EXCUSED_FILE"\n'
                "exit 0\n",
            ),
            (
                "stdout-fallback",
                "# fast_gate_webviews_checks.py --no-install --repo .. --only typecheck\n"
                "echo 'webviews checks: typecheck fails on the base 1234567890ab too and this adds nothing to it'\n"
                "exit 0\n",
            ),
        ):
            with self.subTest(label=label):
                table = self._table(run)
                files = [("webviews/src/App.tsx", "100644", "a" * 40)]

                class AuditStore:
                    write = True
                    write_down = False
                    shadow = False
                    nodiff_reuse = True
                    clean_reuse = True
                    error = ""
                    url = "https://mem.test"
                    stored = 0

                    def __init__(self, preset_hit=False):
                        self.preset_hit = preset_hit
                        self.posts = []

                    def lookup(self, key, step, audit=False):
                        return {"run_url": "https://run/old"} if self.preset_hit else None

                    def post(self, key, step, status, seconds, audit=False):
                        self.posts.append((step, key, status, audit))

                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp)
                    with unittest.mock.patch.object(ci_steps, "tracked_files", return_value=files), \
                            unittest.mock.patch.object(ci_steps, "head_tree", return_value="t" * 40), \
                            unittest.mock.patch.object(ci_steps, "job_blocks", return_value={}):
                        # Normal run (miss -> excused exit 0): MUST NOT write a pass!
                        s_miss = AuditStore(preset_hit=False)
                        with unittest.mock.patch.dict(os.environ, {"CI_STEP_AUDIT_PERCENT": "0"}):
                            rc = ci_steps.run_job(table, "linux", ["webviews/src/App.tsx"], root=root, store=s_miss, out=io.StringIO())
                        self.assertEqual(rc, 0)
                        self.assertEqual(s_miss.posts, [])

                        # Audited run (hit -> excused exit 0): MUST evict stored clean pass!
                        s_audit = AuditStore(preset_hit=True)
                        with unittest.mock.patch.object(ci_steps, "audited", return_value=True):
                            rc_a = ci_steps.run_job(table, "linux", ["webviews/src/App.tsx"], root=root, store=s_audit, out=io.StringIO())
                        self.assertEqual(rc_a, 0)
                        self.assertEqual(len(s_audit.posts), 1)
                        self.assertEqual(s_audit.posts[0][2], "fail")
                        self.assertTrue(s_audit.posts[0][3])




class WebSubareasCleanHeadReuseTest(unittest.TestCase):
    """Pure-tree `web_subareas.py has <area> || exit 0` steps promote genuine routed passes to diff-free tree keys,
    refuse react-apps-check-fleet.sh, never cache `not routed` skips, and never falsely evict on audited skips."""

    def test_gate_detection_accepts_pure_tree_subareas_and_refuses_react_apps_fleet(self):
        pure = ci_steps.Step(
            name="chat-flow-shift-budget",
            job="web-browser",
            run="python3 -I scripts/ci/web_subareas.py has chat_flow || exit 0\nbun test test/chat-flow.test.ts\n",
        )
        react_fleet = ci_steps.Step(
            name="react-apps-check",
            job="web-browser",
            run="python3 -I scripts/ci/web_subareas.py has react_apps || exit 0\nbash scripts/ci/react-apps-check-fleet.sh\n",
        )
        self.assertTrue(ci_steps._uses_web_subareas_gate(pure))
        self.assertTrue(ci_steps._clean_head_tree_candidate(pure))
        self.assertFalse(ci_steps._uses_web_subareas_gate(react_fleet))
        self.assertFalse(ci_steps._clean_head_tree_candidate(react_fleet))

    def test_not_routed_skip_never_caches_nor_evicts_while_routed_pass_reuses_across_diffs(self):
        # Use a single step.run driven by TEST_SUBAREA_MODE so all 5 cases share the exact same step_key.
        shared_run = (
            "# python3 -I scripts/ci/web_subareas.py has chat_flow || exit 0\n"
            'if [ "${TEST_SUBAREA_MODE:-pass}" = skip ]; then\n'
            "  echo 'web subarea chat_flow: not routed by 2 changed paths'\n"
            "  exit 0\n"
            "fi\n"
            "echo 'web subarea chat_flow: routed by 1 changed paths'\n"
            '[ "${TEST_SUBAREA_MODE:-pass}" = fail ] && exit 1\n'
            "exit 0\n"
        )
        files = [("webviews/src/chat.tsx", "100644", "a" * 40), ("docs/readme.md", "100644", "b" * 40)]
        step = ci_steps.Step(
            name="chat-flow-shift-budget",
            job="web-browser",
            run=shared_run,
            inputs=("webviews/**",),
        )
        tbl = ci_steps.Table(steps={step.name: step}, setup={}, tools={}, jobs=("web-browser",))

        class MemStore:
            write = True
            write_down = False
            shadow = False
            nodiff_reuse = True
            clean_reuse = True
            error = ""
            url = "https://mem.test"
            stored = 0

            def __init__(self):
                self.entries = {}
                self.posts = []

            def lookup(self, key, step, audit=False):
                return self.entries.get((step, key))

            def post(self, key, step, status, seconds, audit=False):
                self.posts.append((step, key, status, audit))
                if status == "pass":
                    self.entries[(step, key)] = {"run_url": "https://run/1", "runner": "r1", "seconds": seconds}
                    self.stored += 1
                elif status == "fail":
                    self.entries.pop((step, key), None)

        store = MemStore()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with unittest.mock.patch.object(ci_steps, "tracked_files", return_value=files), \
                    unittest.mock.patch.object(ci_steps, "head_tree", return_value="t" * 40), \
                    unittest.mock.patch.object(ci_steps, "job_blocks", return_value={}):
                # 1. Unrouted skip MUST NOT write a fake pass!
                with unittest.mock.patch.dict(os.environ, {"CI_STEP_AUDIT_PERCENT": "0", "TEST_SUBAREA_MODE": "skip"}):
                    rc = ci_steps.run_job(tbl, "web-browser", ["webviews/src/chat.tsx"], root=root, store=store, out=io.StringIO())
                self.assertEqual(rc, 0)
                self.assertEqual(store.posts, [])

                # 2. Genuine routed pass writes under the diff-free tree key!
                with unittest.mock.patch.dict(os.environ, {"CI_STEP_AUDIT_PERCENT": "0", "TEST_SUBAREA_MODE": "pass"}):
                    rc2 = ci_steps.run_job(tbl, "web-browser", ["webviews/src/chat.tsx"], root=root, store=store, out=io.StringIO())
                self.assertEqual(rc2, 0)
                self.assertEqual(len(store.posts), 1)
                self.assertEqual(store.posts[0][2], "pass")

                # 3. Different PR diff on the same tree gets instant cache HIT!
                out3 = io.StringIO()
                with unittest.mock.patch.dict(os.environ, {"CI_STEP_AUDIT_PERCENT": "0", "TEST_SUBAREA_MODE": "pass"}):
                    rc3 = ci_steps.run_job(tbl, "web-browser", ["webviews/src/chat.tsx", "docs/readme.md"], root=root, store=store, out=out3)
                self.assertEqual(rc3, 0)
                self.assertIn("Reused:", out3.getvalue())
                self.assertEqual(len(store.posts), 1)

                # 4. Audited unrouted skip does NOT falsely evict the genuine stored pass!
                with unittest.mock.patch.dict(os.environ, {"TEST_SUBAREA_MODE": "skip"}), \
                        unittest.mock.patch.object(ci_steps, "audited", return_value=True):
                    rc4 = ci_steps.run_job(tbl, "web-browser", ["webviews/src/chat.tsx"], root=root, store=store, out=io.StringIO())
                self.assertEqual(rc4, 0)
                self.assertEqual(len(store.posts), 1)
                self.assertEqual(len(store.entries), 1)

                # 5. Audited routed FAILURE DOES evict the stored key!
                with unittest.mock.patch.dict(os.environ, {"TEST_SUBAREA_MODE": "fail"}), \
                        unittest.mock.patch.object(ci_steps, "audited", return_value=True):
                    rc5 = ci_steps.run_job(tbl, "web-browser", ["webviews/src/chat.tsx"], root=root, store=store, out=io.StringIO())
                self.assertEqual(rc5, 1)
                self.assertEqual(store.posts[-1][2], "fail")
                self.assertTrue(store.posts[-1][3])
                self.assertEqual(store.entries, {})



class BatchedStepPrefetchTest(unittest.TestCase):
    """Wave 10: single-round-trip batched prefetching in ci_steps.py (controller /batch + PrismActionCache /ac/has),
    deferred built_inputs safety, audit eviction preservation, and fail-closed error handling."""

    def _start_batch_controller(self, entries: dict[str, dict], *, support_batch: bool = True):
        import http.server
        import json
        import threading
        import urllib.parse

        calls: list[tuple[str, str]] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length else b""
                calls.append(("POST", self.path))
                if self.path == "/v1/ci/step-results/batch":
                    if not support_batch:
                        self.send_response(404)
                        self.end_headers()
                        return
                    req = json.loads(raw.decode("utf-8"))
                    out = {}
                    for item in req.get("items") or []:
                        step = item["step"]
                        rec = entries.get(step)
                        out[step] = rec if rec and rec.get("key") == item["key"] else None
                    body = json.dumps({"results": out}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")

            def do_GET(self):
                calls.append(("GET", self.path))
                qs = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
                step = (qs.get("step") or [""])[0]
                key = (qs.get("key") or [""])[0]
                rec = entries.get(step)
                if rec and rec.get("key") == key:
                    body = json.dumps(rec).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return f"http://127.0.0.1:{server.server_address[1]}", calls

    def test_controller_batch_resolves_multiple_steps_in_one_round_trip_and_falls_back_on_404(self) -> None:
        k1, k2, k3 = "a" * 64, "b" * 64, "c" * 64
        entries = {
            "s1": {"key": k1, "step": "s1", "run_url": "https://run/1", "seconds": 12.0},
            "s3": {"key": k3, "step": "s3", "run_url": "https://run/3", "seconds": 30.0},
        }
        base, calls = self._start_batch_controller(entries, support_batch=True)
        store = ci_steps.StepResults(base, True, {"repo": "o/r"}, batch=True)
        found = store.lookup_many([("s1", k1, False), ("s2", k2, False), ("s3", k3, False)])
        self.assertEqual(found["s1"]["run_url"], "https://run/1")
        self.assertIsNone(found["s2"])
        self.assertEqual(found["s3"]["run_url"], "https://run/3")
        self.assertEqual(calls, [("POST", "/v1/ci/step-results/batch")])

        # When controller does not yet expose /batch (404), latch _batch_supported=False and fall back to GETs.
        base404, calls404 = self._start_batch_controller(entries, support_batch=False)
        store404 = ci_steps.StepResults(base404, True, {"repo": "o/r"}, batch=True)
        found404 = store404.lookup_many([("s1", k1, False), ("s2", k2, False)])
        self.assertEqual(found404["s1"]["run_url"], "https://run/1")
        self.assertIsNone(found404["s2"])
        self.assertFalse(store404._batch_supported)
        self.assertEqual([m for m, _p in calls404].count("POST"), 1)
        self.assertEqual([m for m, _p in calls404].count("GET"), 2)


    def test_controller_batch_503_short_circuits_without_get_storm_and_falls_back_to_prism_ac(self) -> None:
        import http.server
        import threading

        k1, k2 = "d" * 64, "e" * 64
        calls: list[tuple[str, str]] = []

        class Failing503Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length") or "0")
                if length:
                    self.rfile.read(length)
                calls.append(("POST", self.path))
                self.send_response(503)
                self.end_headers()

            def do_GET(self):
                calls.append(("GET", self.path))
                self.send_response(503)
                self.end_headers()

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Failing503Handler)
        thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.02}, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        base = f"http://127.0.0.1:{server.server_address[1]}"

        class StubPrismAC:
            daemon_socket = None
            down = False
            def lookup_many(self, items):
                return {name: ({"key": key, "step": name, "run_url": "prism://hit"} if key == k1 else None)
                        for name, key, _a in items}

        store = ci_steps.StepResults(base, True, {"repo": "o/r"}, prism_ac=StubPrismAC(), batch=True)
        found = store.lookup_many([("s1", k1, False), ("s2", k2, False)])
        self.assertTrue(store.down, "503 after retries must latch lookup down to stop GET storms")
        self.assertFalse(store.write_down, "lookup 503 must not disable end-of-job writes")
        self.assertEqual([m for m, _p in calls].count("GET"), 0, f"must not fall back to individual GETs on 503: {calls}")
        self.assertEqual([m for m, _p in calls].count("POST"), ci_steps.RETRY_CALLS)
        self.assertEqual(found["s1"]["run_url"], "prism://hit")
        self.assertIsNone(found["s2"])

    def test_step_results_probes_local_prismd_l1_before_controller_and_backfills(self) -> None:
        k1, k2 = "1" * 64, "2" * 64
        entries = {"s2": {"key": k2, "step": "s2", "run_url": "https://run/from-controller", "seconds": 5.0}}
        base, calls = self._start_batch_controller(entries, support_batch=True)

        class FakeL1PrismAC:
            down = False
            def __init__(self):
                self.l1 = {(k1, "s1"): {"key": k1, "step": "s1", "run_url": "prismd://local-l1"}}
                self.puts: list[tuple[str, str]] = []
            def _live_daemon_socket(self):
                return "/tmp/fake-prismd.sock"
            def _daemon_has_many(self, _sock, pairs):
                return {pair for pair in pairs if pair in self.l1}
            def _daemon_get(self, _sock, key, step):
                return self.l1.get((key, step))
            def _daemon_put(self, _sock, key, step, _raw):
                self.puts.append((key, step))
                return True
            def lookup_many(self, items):
                return {name: None for name, _k, _a in items}

        l1 = FakeL1PrismAC()
        store = ci_steps.StepResults(base, True, {"repo": "o/r"}, prism_ac=l1, batch=True)
        found = store.lookup_many([("s1", k1, False), ("s2", k2, False)])
        self.assertEqual(found["s1"]["run_url"], "prismd://local-l1")
        self.assertEqual(found["s2"]["run_url"], "https://run/from-controller")
        # Only s2 missed L1, so controller received a single GET (not s1), and s2 was backfilled to L1!
        self.assertEqual(len(calls), 1, calls)
        self.assertEqual(calls[0][0], "GET")
        self.assertIn((k2, "s2"), l1.puts)

    def test_reuse_passes_batches_upfront_logs_summary_and_defers_unbuilt_inputs(self) -> None:
        import io
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            s_ready = ci_steps.Step(name="ready-step", job="linux", run="echo ready", inputs=("a.txt",), reads_diff=False)
            # Attach dynamic built_inputs (not materialized yet) without altering Step dataclass schema.
            s_deferred = SimpleNamespace(**{
                **{f: getattr(ci_steps.Step(name="deferred-step", job="linux", run="exit 99", inputs=("a.txt",), reads_diff=False), f)
                   for f in ci_steps.Step.__dataclass_fields__},
                "built_inputs": ("dist/out.bin",),
            })
            setup_cmd = f"mkdir -p '{root}/dist' && printf compiled > '{root}/dist/out.bin'"
            table = ci_steps.Table(
                jobs={"linux": "Linux"},
                steps={"ready-step": s_ready, "deferred-step": s_deferred},
                setup={"linux": setup_cmd},
            )
            files = [("a.txt", "100644", "1" * 40)]

            class CountingStore:
                error = ""
                url = "http://mock"
                shadow = False
                nodiff_reuse = True
                clean_reuse = True
                stored = 0
                write = True
                write_down = False

                def __init__(self):
                    self.batch_calls = []
                    self.single_calls = []

                def lookup_many(self, items):
                    self.batch_calls.append(list(items))
                    return {name: {"key": key, "run_url": f"https://run/{name}", "runner": "r1", "seconds": 5.0}
                            for name, key, _a in items}

                def lookup(self, key, step, audit=False):
                    self.single_calls.append((step, key, audit))
                    return {"key": key, "run_url": f"https://run/{step}", "runner": "r1", "seconds": 4.0}

                def post(self, *_a, **_kw):
                    pass

            store = CountingStore()
            out = io.StringIO()
            with mock.patch.object(ci_steps, "route", return_value={"linux": ["ready-step", "deferred-step"]}),                     mock.patch.object(ci_steps, "tracked_files", return_value=files),                     mock.patch.object(ci_steps, "head_tree", return_value="t" * 40),                     mock.patch.object(ci_steps, "job_blocks", return_value={}),                     mock.patch.object(ci_steps, "audited", return_value=False):
                rc = ci_steps.run_job(table, "linux", ["a.txt"], out=out, store=store, root=root)
            self.assertEqual(rc, 0)
            # Upfront batch prefetch probed ONLY ready-step (deferred-step had unbuilt dist/out.bin).
            self.assertEqual(len(store.batch_calls), 1)
            self.assertEqual([n for n, _k, _a in store.batch_calls[0]], ["ready-step"])
            # After setup materialized dist/out.bin, deferred-step was looked up post-build and reused (never ran exit 99).
            self.assertEqual([s for s, _k, _a in store.single_calls], ["deferred-step"])
            text = out.getvalue()
            self.assertIn("step-results prefetch: 1/1 hits in ", text)
            self.assertIn("1 deferred (built_inputs)", text)
            self.assertEqual(text.count("Reused:"), 2)

    def test_prefetch_error_fails_closed_and_audited_step_still_executes_and_evicts(self) -> None:
        import io

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            s_ok = ci_steps.Step(name="ok-step", job="linux", run="echo ran-ok", inputs=("a.txt",), reads_diff=False)
            s_fail = ci_steps.Step(name="audit-fail", job="linux", run="exit 1", inputs=("a.txt",), reads_diff=False)
            table = ci_steps.Table(jobs={"linux": "Linux"}, steps={"ok-step": s_ok, "audit-fail": s_fail}, setup={})
            files = [("a.txt", "100644", "1" * 40)]

            # 1. Exploding lookup_many fails closed to running steps without crashing.
            class BrokenBatchStore:
                error = ""
                shadow = False
                nodiff_reuse = True
                clean_reuse = True

                def lookup_many(self, _items):
                    raise TimeoutError("simulated prefetch timeout")

            out_err = io.StringIO()
            with mock.patch.object(ci_steps, "tracked_files", return_value=files),                     mock.patch.object(ci_steps, "head_tree", return_value="t" * 40),                     mock.patch.object(ci_steps, "job_blocks", return_value={}),                     mock.patch.object(ci_steps, "audited", return_value=False):
                reused, keys, audit = ci_steps.reuse_passes(
                    table, [s_ok], ["a.txt"], BrokenBatchStore(), {}, root, out=out_err
                )
            self.assertEqual(reused, [])
            self.assertEqual(audit, set())
            self.assertIn("ok-step", keys)
            self.assertIn("prefetch failed (TimeoutError", out_err.getvalue())

            # 2. Audited hit from batch prefetch still runs and posts fail eviction!
            class AuditBatchStore:
                error = ""
                url = "http://mock"
                shadow = False
                nodiff_reuse = True
                clean_reuse = True
                stored = 0
                write = True
                write_down = False

                def __init__(self):
                    self.posts = []

                def lookup_many(self, items):
                    return {name: {"key": key, "run_url": "https://run/old", "runner": "r1", "seconds": 9.0}
                            for name, key, _a in items}

                def post(self, key, step, outcome, seconds, audit=False):
                    self.posts.append((step, outcome, audit))

            astore = AuditBatchStore()
            out_audit = io.StringIO()
            with mock.patch.object(ci_steps, "route", return_value={"linux": ["audit-fail"]}),                     mock.patch.object(ci_steps, "tracked_files", return_value=files),                     mock.patch.object(ci_steps, "head_tree", return_value="t" * 40),                     mock.patch.object(ci_steps, "job_blocks", return_value={}),                     mock.patch.object(ci_steps, "audited", return_value=True):
                rc = ci_steps.run_job(table, "linux", ["a.txt"], out=out_audit, store=astore, root=root)
            self.assertEqual(rc, 1)
            self.assertEqual(astore.posts, [("audit-fail", "fail", True)])
            self.assertIn("failed its audit", out_audit.getvalue())

    def test_from_env_enables_controller_batch_by_default_for_oidc_and_tailnet_with_opt_out(self) -> None:
        oidc_store = ci_steps.StepResults.from_env({
            "GITHUB_ACTIONS": "true",
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_RUN_ID": "123",
            "ACTIONS_ID_TOKEN_REQUEST_URL": "https://oidc.example/token",
            "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "req-tok",
        })
        self.assertIsInstance(oidc_store, ci_steps.StepResults)
        self.assertTrue(oidc_store._batch_supported)

        tailnet_store = ci_steps.StepResults.from_env({
            "CI_STEP_RESULTS": "on",
            "CI_STEP_RESULTS_URL": "http://127.0.0.1:18765",
        })
        self.assertIsInstance(tailnet_store, ci_steps.StepResults)
        self.assertTrue(tailnet_store._batch_supported)

        opted_out = ci_steps.StepResults.from_env({
            "CI_STEP_RESULTS": "on",
            "CI_STEP_RESULTS_URL": "http://127.0.0.1:18765",
            "CI_STEP_RESULTS_BATCH": "0",
        })
        self.assertIsInstance(opted_out, ci_steps.StepResults)
        self.assertFalse(opted_out._batch_supported)

        # Direct constructor without env flag stays False for backwards compatibility with legacy mock servers.
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("CI_STEP_RESULTS_BATCH", None)
            direct = ci_steps.StepResults("http://127.0.0.1:1", True, {})
            self.assertFalse(direct._batch_supported)



class KeepAliveAndPrismDaemonL1Test(unittest.TestCase):
    def test_step_results_reuses_http11_keepalive_connections_across_lookups_and_posts(self) -> None:
        import http.server
        import json as _json
        import threading as _threading

        state = {"accepts": 0, "gets": 0, "posts": 0, "lock": _threading.Lock()}

        class KeepAliveServer(http.server.ThreadingHTTPServer):
            def get_request(self):
                conn, addr = super().get_request()
                with state["lock"]:
                    state["accepts"] += 1
                return conn, addr

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_GET(self):
                with state["lock"]:
                    state["gets"] += 1
                body = b'{"error":"miss"}'
                self.send_response(404)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self):
                clen = int(self.headers.get("Content-Length", "0"))
                if clen:
                    self.rfile.read(clen)
                with state["lock"]:
                    state["posts"] += 1
                body = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        server = KeepAliveServer(("127.0.0.1", 0), Handler)
        thr = _threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thr.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)
        base = f"http://127.0.0.1:{server.server_address[1]}"

        store = ci_steps.StepResults(base, True, {"repo": "o/r"}, batch=False)
        self.addCleanup(store._pool.close)
        for i in range(6):
            self.assertIsNone(store.lookup(f"k{i}", f"step-{i}"))
        for i in range(6):
            store.post(f"k{i}", f"step-{i}", "pass", 1.0)
        self.assertEqual(state["gets"], 6)
        self.assertEqual(state["posts"], 6)
        self.assertEqual(state["accepts"], 1, "12 sequential StepResults calls must reuse 1 TCP socket")
        self.assertEqual(store._pool.stats(), {"opened": 1, "reused": 11})

    def test_prism_action_cache_l1_prismd_batch_has_get_put_delete_and_timeout_fail_open(self) -> None:
        import http.server
        import json as _json
        import socket as _socket
        import threading as _threading
        import time as _time

        # 1. Mock local prismd AF_UNIX server.
        with tempfile.TemporaryDirectory(prefix="ci-prismd-", dir="/tmp") as td:
            sock_path = Path(td) / "prismd.sock"
            l1_store: dict[str, bytes] = {}
            l1_reqs: list[tuple[str, str, dict[str, str]]] = []
            delay = [0.0]
            stop = _threading.Event()
            srv_sock = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
            srv_sock.bind(str(sock_path))
            srv_sock.listen(16)
            srv_sock.settimeout(0.1)

            def handle_uds(conn: _socket.socket) -> None:
                try:
                    conn.settimeout(2.0)
                    raw = b""
                    while b"\r\n\r\n" not in raw and len(raw) < 262144:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        raw += chunk
                    head, sep, body = raw.partition(b"\r\n\r\n")
                    if not sep:
                        return
                    lines = head.split(b"\r\n")
                    method, path = lines[0].decode("latin1").split(" ", 2)[:2]
                    hdrs = {}
                    for ln in lines[1:]:
                        if b":" in ln:
                            k, v = ln.split(b":", 1)
                            hdrs[k.decode("latin1").strip().lower()] = v.decode("latin1").strip()
                    clen = int(hdrs.get("content-length", "0"))
                    while len(body) < clen:
                        chunk = conn.recv(4096)
                        if not chunk:
                            break
                        body += chunk
                    body = body[:clen]
                    l1_reqs.append((method, path, hdrs))
                    if delay[0] > 0:
                        _time.sleep(delay[0])
                    if method == "POST" and path == "/v1/ac/has":
                        req_keys = _json.loads(body.decode("utf-8"))["keys"]
                        present = [k for k in req_keys if f"/v1/ac/{k}" in l1_store]
                        resp_body = _json.dumps({"present": present}).encode("utf-8")
                        resp = (
                            f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                            f"Content-Length: {len(resp_body)}\r\nConnection: close\r\n\r\n"
                        ).encode("ascii") + resp_body
                    elif method == "GET":
                        if path in l1_store:
                            resp_body = l1_store[path]
                            resp = (
                                f"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                                f"Content-Length: {len(resp_body)}\r\nConnection: close\r\n\r\n"
                            ).encode("ascii") + resp_body
                        else:
                            resp = b"HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}"
                    elif method == "PUT":
                        l1_store[path] = body
                        resp = b"HTTP/1.1 201 Created\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}"
                    elif method == "DELETE":
                        l1_store.pop(path, None)
                        resp = b"HTTP/1.1 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    else:
                        resp = b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    conn.sendall(resp)
                except OSError:
                    pass
                finally:
                    try:
                        conn.close()
                    except OSError:
                        pass

            def uds_loop() -> None:
                while not stop.is_set():
                    try:
                        c, _ = srv_sock.accept()
                    except _socket.timeout:
                        continue
                    except OSError:
                        break
                    _threading.Thread(target=handle_uds, args=(c,), daemon=True).start()

            uds_thr = _threading.Thread(target=uds_loop, daemon=True)
            uds_thr.start()

            # 2. Mock remote prism-blobs HTTP/1.1 server.
            remote_store: dict[str, bytes] = {}
            remote_reqs: list[tuple[str, str]] = []

            class RemoteHandler(http.server.BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, fmt, *args):
                    return
                def do_POST(self):
                    clen = int(self.headers.get("Content-Length", "0"))
                    body = self.rfile.read(clen).decode("utf-8")
                    remote_reqs.append(("POST", self.path))
                    present = [ln for ln in body.splitlines() if f"/ac/{ln}" in remote_store]
                    out = ("\n".join(present) + ("\n" if present else "")).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(out)))
                    self.end_headers()
                    self.wfile.write(out)
                def do_GET(self):
                    remote_reqs.append(("GET", self.path))
                    if self.path in remote_store:
                        out = remote_store[self.path]
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(out)))
                        self.end_headers()
                        self.wfile.write(out)
                    else:
                        self.send_response(404)
                        self.send_header("Content-Length", "0")
                        self.end_headers()
                def do_PUT(self):
                    clen = int(self.headers.get("Content-Length", "0"))
                    remote_store[self.path] = self.rfile.read(clen)
                    remote_reqs.append(("PUT", self.path))
                    self.send_response(201)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                def do_DELETE(self):
                    remote_store.pop(self.path, None)
                    remote_reqs.append(("DELETE", self.path))
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

            rserver = http.server.ThreadingHTTPServer(("127.0.0.1", 0), RemoteHandler)
            rthr = _threading.Thread(target=rserver.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
            rthr.start()
            try:
                rurl = f"http://127.0.0.1:{rserver.server_address[1]}"
                ac = ci_steps.PrismActionCache.from_env(
                    {
                        "CI_PRISM_AC_URL": rurl,
                        "CI_PRISM_AC_TOKEN": "tok",
                        "PRISM_DAEMON_SOCKET": str(sock_path),
                    },
                    meta={"run_url": "https://run/1", "runner": "r1"},
                )
                self.assertIsNotNone(ac)
                assert ac is not None
                self.addCleanup(ac._pool.close)

                k1, k2 = "a" * 64, "b" * 64
                # Write k1 -> populates BOTH local prismd L1 (with X-Prism-TTL-Seconds) AND remote!
                ac.post(k1, "step-one", "pass", 2.0)
                self.assertTrue(any(m == "PUT" and h.get("x-prism-ttl-seconds") == str(ci_steps.PRISM_AC_TTL_S) for m, _, h in l1_reqs))
                self.assertEqual(len(l1_store), 1)

                # lookup_many for k1 alone hits local prismd L1 with ZERO remote HTTP calls!
                remote_reqs.clear()
                hits = ac.lookup_many([("step-one", k1, False)])
                self.assertIsNotNone(hits["step-one"])
                self.assertEqual(remote_reqs, [], "L1 prismd hit must avoid remote HTTPS completely")

                # Remote-only entry k2 misses L1, hits remote, and backfills L1!
                s2 = ci_steps.prism_ac_scope("step-two")
                remote_store[f"/ac/{s2}/{k2}"] = _json.dumps({
                    "v": 1, "key": k2, "step": "step-two", "outcome": "pass", "seconds": 1.0, "recorded_at": _time.time(),
                }).encode("utf-8")
                hits2 = ac.lookup_many([("step-two", k2, False)])
                self.assertIsNotNone(hits2["step-two"])
                self.assertIn(f"/v1/ac/{s2}/{k2}", l1_store, "remote hit should backfill L1 prismd")

                # Audited mismatch fail evicts BOTH local L1 and remote!
                ac.post(k1, "step-one", "fail", 2.0, audit=True)
                s1 = ci_steps.prism_ac_scope("step-one")
                self.assertNotIn(f"/v1/ac/{s1}/{k1}", l1_store)
                self.assertNotIn(f"/ac/{s1}/{k1}", remote_store)

                # Slow/hung prismd fails open within timeout and still succeeds via remote HTTPS!
                delay[0] = 0.6
                ac.daemon_timeout = 0.1
                t0 = _time.monotonic()
                hit_slow = ac.lookup(k2, "step-two")
                elapsed = _time.monotonic() - t0
                self.assertIsNotNone(hit_slow)
                self.assertLess(elapsed, 0.5)
                self.assertFalse(ac.down)
            finally:
                stop.set()
                try:
                    srv_sock.close()
                except OSError:
                    pass
                uds_thr.join(timeout=2.0)
                rserver.shutdown()
                rserver.server_close()



class StepResultsUrlNormalizationTest(unittest.TestCase):
    def test_step_results_does_not_double_append_route_suffix(self) -> None:
        base_store = ci_steps.StepResults("http://127.0.0.1:18765", True, {})
        self.assertEqual(base_store.url, "http://127.0.0.1:18765/v1/ci/step-results")

        # Owned workers pass CI_STEP_RESULTS_URL=<controller>/v1/ci/step-results (step_results_env.go).
        full_store = ci_steps.StepResults("http://127.0.0.1:18765/v1/ci/step-results", True, {})
        self.assertEqual(full_store.url, "http://127.0.0.1:18765/v1/ci/step-results")

        trailing_store = ci_steps.StepResults("http://127.0.0.1:18765/v1/ci/step-results/", True, {})
        self.assertEqual(trailing_store.url, "http://127.0.0.1:18765/v1/ci/step-results")

        oidc_store = ci_steps.StepResults(
            "https://gh-events.cmux.com/github/step-results/",
            True,
            {},
            oidc=("https://oidc.example/token", "req-tok"),
        )
        self.assertEqual(oidc_store.url, "https://gh-events.cmux.com/github/step-results")

        from_env_full = ci_steps.StepResults.from_env({
            "CI_STEP_RESULTS": "on",
            "CI_STEP_RESULTS_URL": "http://127.0.0.1:18765/v1/ci/step-results",
            "PRISM_DAEMON_SOCKET": "",
        })
        self.assertIsInstance(from_env_full, ci_steps.StepResults)
        self.assertEqual(from_env_full.url, "http://127.0.0.1:18765/v1/ci/step-results")


class LocalOnlyPrismDaemonActionCacheTest(unittest.TestCase):
    """Wave 21: local-only prismd L1 AC discovery, Rule #0 Yield-If-Set, and controller backfill normalization."""

    def _start_fake_prismd(self, sock_path: Path):
        import json as _json
        import socket as _socket
        import threading as _threading

        l1_store: dict[str, bytes] = {}
        l1_reqs: list[tuple[str, str, dict[str, str]]] = []
        req_lock = _threading.Lock()
        stop = _threading.Event()
        srv_sock = _socket.socket(_socket.AF_UNIX, _socket.SOCK_STREAM)
        srv_sock.bind(str(sock_path))
        srv_sock.listen(16)
        srv_sock.settimeout(0.05)

        def handle_uds(conn) -> None:
            try:
                conn.settimeout(1.0)
                buf = b""
                while b"\r\n\r\n" not in buf:
                    chunk = conn.recv(4096)
                    if not chunk:
                        return
                    buf += chunk
                head, rest = buf.split(b"\r\n\r\n", 1)
                hlines = head.decode("latin1").split("\r\n")
                method, path, _ = hlines[0].split(" ", 2)
                hdrs: dict[str, str] = {}
                for hl in hlines[1:]:
                    if ":" in hl:
                        k, v = hl.split(":", 1)
                        hdrs[k.strip().lower()] = v.strip()
                clen = int(hdrs.get("content-length", "0"))
                while len(rest) < clen:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    rest += chunk
                body = rest[:clen]
                with req_lock:
                    l1_reqs.append((method, path, hdrs))
                    if method == "POST" and path == "/v1/ac/has":
                        req_keys = _json.loads(body.decode("utf-8")).get("keys", [])
                        present = [k for k in req_keys if f"/v1/ac/{k}" in l1_store]
                        out = _json.dumps({"present": present}).encode("utf-8")
                        resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(out)}\r\nConnection: close\r\n\r\n".encode() + out
                    elif method == "GET":
                        val = l1_store.get(path)
                        if val is not None:
                            resp = f"HTTP/1.1 200 OK\r\nContent-Length: {len(val)}\r\nConnection: close\r\n\r\n".encode() + val
                        else:
                            resp = b"HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                    elif method == "PUT":
                        l1_store[path] = body
                        resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    elif method == "DELETE":
                        l1_store.pop(path, None)
                        resp = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
                    else:
                        resp = b"HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.sendall(resp)
            except OSError:
                pass
            finally:
                try:
                    conn.close()
                except OSError:
                    pass

        def loop() -> None:
            while not stop.is_set():
                try:
                    c, _ = srv_sock.accept()
                except _socket.timeout:
                    continue
                except OSError:
                    break
                _threading.Thread(target=handle_uds, args=(c,), daemon=True).start()

        thr = _threading.Thread(target=loop, daemon=True)
        thr.start()

        def close() -> None:
            stop.set()
            try:
                srv_sock.close()
            except OSError:
                pass
            thr.join(timeout=2.0)

        self.addCleanup(close)
        return l1_store, l1_reqs

    def test_standalone_local_prismd_rule0_opt_outs_and_eviction(self) -> None:
        with tempfile.TemporaryDirectory(prefix="p21-") as td:
            sock_path = Path(td) / "prismd.sock"
            l1_store, l1_reqs = self._start_fake_prismd(sock_path)

            # Bare env off Actions without explicit socket stays None (no silent host socket leak).
            self.assertIsNone(ci_steps.StepResults.from_env({}))

            # Rule #0 Yield-If-Set: explicit PRISM_DAEMON_SOCKET="" never falls through to CMUX_PRISMD_SOCKET.
            self.assertIsNone(ci_steps._resolve_prismd_socket({
                "PRISM_DAEMON_SOCKET": "",
                "CMUX_PRISMD_SOCKET": str(sock_path),
            }))
            disabled_dual = ci_steps.StepResults.from_env({
                "CI_STEP_RESULTS": "on",
                "CI_STEP_RESULTS_URL": "http://127.0.0.1:18765",
                "PRISM_DAEMON_SOCKET": "",
                "CMUX_PRISMD_SOCKET": str(sock_path),
            })
            self.assertIsInstance(disabled_dual, ci_steps.StepResults)
            self.assertIsNone(disabled_dual.prism_ac)

            # Explicit disable env vars suppress local prismd even when socket is set and live.
            self.assertIsNone(ci_steps.StepResults.from_env({
                "PRISM_DAEMON_SOCKET": str(sock_path),
                "CMUX_PRISMD_DISABLE": "1",
            }))
            self.assertIsNone(ci_steps.StepResults.from_env({
                "PRISM_DAEMON_SOCKET": str(sock_path),
                "CMUX_PRISM_DAEMON": "off",
            }))

            # Local dev / standalone run with PRISM_DAEMON_SOCKET or CMUX_PRISMD_SOCKET (no CI_PRISM_AC_URL).
            local_ac = ci_steps.StepResults.from_env({
                "PRISM_DAEMON_SOCKET": str(sock_path),
                "CI_STEP_RESULTS_RUN_URL": "local://dev",
            })
            self.assertIsInstance(local_ac, ci_steps.PrismActionCache)
            assert isinstance(local_ac, ci_steps.PrismActionCache)
            self.assertEqual(local_ac.url, "")
            self.assertTrue(local_ac.write)
            self.assertEqual(local_ac.daemon_socket, str(sock_path))

            cmux_sock_ac = ci_steps.StepResults.from_env({"CMUX_PRISMD_SOCKET": str(sock_path)})
            self.assertIsInstance(cmux_sock_ac, ci_steps.PrismActionCache)

            # Cold miss -> PUT -> 1-RTT POST /v1/ac/has + GET hit -> audited DELETE eviction.
            k1 = "c" * 64
            k2 = "d" * 64
            self.assertEqual(local_ac.lookup_many([("land-gate-a", k1, False)]), {"land-gate-a": None})
            local_ac.post(k1, "land-gate-a", "pass", 3.5)
            self.assertEqual(local_ac.stored, 1)
            scope1 = ci_steps.prism_ac_scope("land-gate-a")
            self.assertIn(f"/v1/ac/{scope1}/{k1}", l1_store)

            l1_reqs.clear()
            hits = local_ac.lookup_many([("land-gate-a", k1, False), ("land-gate-b", k2, False)])
            self.assertIsNotNone(hits["land-gate-a"])
            self.assertEqual(hits["land-gate-a"]["run_url"], "local://dev")
            self.assertIsNone(hits["land-gate-b"])
            self.assertEqual([(m, p) for m, p, _ in l1_reqs], [
                ("POST", "/v1/ac/has"),
                ("GET", f"/v1/ac/{scope1}/{k1}"),
            ])

            # Read-only standalone mode reads L1 hits but never writes or deletes.
            ro_ac = ci_steps.StepResults.from_env({
                "PRISM_DAEMON_SOCKET": str(sock_path),
                "CI_STEP_RESULTS_WRITE": "0",
            })
            self.assertIsInstance(ro_ac, ci_steps.PrismActionCache)
            assert isinstance(ro_ac, ci_steps.PrismActionCache)
            self.assertTrue(ro_ac.read_only)
            self.assertIsNotNone(ro_ac.lookup(k1, "land-gate-a"))
            ro_ac.post(k1, "land-gate-a", "fail", 1.0, audit=True)
            self.assertIn(f"/v1/ac/{scope1}/{k1}", l1_store)

            # Writable audited failure evicts locally.
            local_ac.post(k1, "land-gate-a", "fail", 1.0, audit=True)
            self.assertNotIn(f"/v1/ac/{scope1}/{k1}", l1_store)
            self.assertIsNone(local_ac.lookup(k1, "land-gate-a"))

    def test_dual_tier_step_results_attaches_local_prismd_without_remote_url_and_backfills_normalized(self) -> None:
        import http.server
        import json as _json
        import threading as _threading

        k_hit = "e" * 64
        k_miss = "f" * 64
        ctrl_reqs: list[tuple[str, str]] = []

        class CtrlHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                return

            def do_POST(self):
                clen = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(clen) if clen else b""
                ctrl_reqs.append(("POST", self.path))
                if self.path.endswith("/batch"):
                    items = _json.loads(body.decode("utf-8")).get("items", [])
                    results = {}
                    for it in items:
                        if it["key"] == k_hit:
                            # Controller payload intentionally omits `step` and `outcome` to test normalization.
                            results[it["step"]] = {
                                "key": k_hit,
                                "run_url": "https://run/ctrl-1",
                                "runner": "runner-1",
                                "seconds": 14.0,
                            }
                    out = _json.dumps({"results": results}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(out)))
                    self.end_headers()
                    self.wfile.write(out)
                    return
                out = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def do_GET(self):
                ctrl_reqs.append(("GET", self.path))
                self.send_response(404)
                self.send_header("Content-Length", "0")
                self.end_headers()

        srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), CtrlHandler)
        thr = _threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        thr.start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)

        with tempfile.TemporaryDirectory(prefix="p21d-") as td:
            sock_path = Path(td) / "prismd.sock"
            l1_store, l1_reqs = self._start_fake_prismd(sock_path)
            ctrl_url = f"http://127.0.0.1:{srv.server_address[1]}"

            # Owned fleet worker path (land-gates / crate_results): CI_STEP_RESULTS=on, NO CI_PRISM_AC_URL.
            store = ci_steps.StepResults.from_env({
                "CI_STEP_RESULTS": "on",
                "CI_STEP_RESULTS_URL": ctrl_url,
                "CMUX_PRISMD_SOCKET": str(sock_path),
            })
            self.assertIsInstance(store, ci_steps.StepResults)
            assert isinstance(store, ci_steps.StepResults)
            self.assertIsNotNone(store.prism_ac)
            assert store.prism_ac is not None
            self.assertEqual(store.prism_ac.url, "")
            self.assertEqual(store.prism_ac.daemon_socket, str(sock_path))

            # 1. Cold L1 -> controller /batch hit for k_hit, miss for k_miss -> backfills normalized k_hit to L1
            #    and does NOT double-probe L1 /v1/ac/has for k_miss.
            found1 = store.lookup_many([("webviews-checks", k_hit, False), ("other-step", k_miss, False)])
            self.assertIsNotNone(found1["webviews-checks"])
            self.assertIsNone(found1["other-step"])
            has_calls = [p for m, p, _ in l1_reqs if m == "POST" and p == "/v1/ac/has"]
            self.assertEqual(len(has_calls), 1, "local-only prism_ac must not double-probe /v1/ac/has on miss")
            scope_hit = ci_steps.prism_ac_scope("webviews-checks")
            self.assertIn(f"/v1/ac/{scope_hit}/{k_hit}", l1_store)

            # 2. Warm second lookup hits normalized backfilled L1 with ZERO controller HTTP calls!
            ctrl_reqs.clear()
            l1_reqs.clear()
            found2 = store.lookup_many([("webviews-checks", k_hit, False)])
            self.assertIsNotNone(found2["webviews-checks"])
            self.assertEqual(found2["webviews-checks"]["run_url"], "https://run/ctrl-1")
            self.assertEqual(ctrl_reqs, [], "L1 hit must avoid controller round-trip completely")
            self.assertEqual([(m, p) for m, p, _ in l1_reqs], [
                ("POST", "/v1/ac/has"),
                ("GET", f"/v1/ac/{scope_hit}/{k_hit}"),
            ])

            # 3. Even when controller is down, warm L1 hit still succeeds.
            store.down = True
            found3 = store.lookup_many([("webviews-checks", k_hit, False)])
            self.assertIsNotNone(found3["webviews-checks"])




def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_STEP_KEY_IGNORE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
