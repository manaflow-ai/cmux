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
    @staticmethod
    def _init_repo(files: dict[str, str]) -> Path:
        import subprocess
        import tempfile

        root = Path(tempfile.mkdtemp())
        git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        for rel, content in files.items():
            p = root / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content, encoding="utf-8")
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "init"], check=True)
        return root

    @staticmethod
    def _commit_all(root: Path, msg: str = "edit") -> None:
        import subprocess

        git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "-m", msg], check=True)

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
        t = threading.Thread(target=srv.serve_forever, daemon=True)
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

if __name__ == "__main__":
    unittest.main()
