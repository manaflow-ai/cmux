#!/usr/bin/env python3
"""The detector for "a PR edits a file a shell guard reads, and the guard does not run" (shell_guards_reading_changes.py)."""
import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import shell_guards_reading_changes as step  # noqa: E402
import multiprocessing
import os
import threading
import time


def _workflows_checking_out(name: str) -> list[str]:
    """The workflows whose checkouts still name the committed map `name`."""
    return sorted(p.name for p in (ROOT / ".github" / "workflows").glob("*.yml") if name in p.read_text())


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


WORKFLOW = "jobs:\n  g:\n    steps:\n      - run: bash tests/test_a.sh\n      - run: ./tests/test_b.sh\n"


class BaseRetryTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.enterContext(mock.patch.dict(step.os.environ, {
            "NEW_RED_ONLY_BASE_TIER": "1", "GITHUB_EVENT_NAME": "push",
            "GITHUB_WORKFLOW": "cmux-next base linux", "RUNNER_TEMP": tmp.name,
            "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_RUN_ID": "42",
            "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "linux", "GITHUB_SHA": "a" * 40,
            "SHELL_GUARD_JOBS": "1",
        }))
        self.files = ["docs/x.md"]
        self.names = ["tests/test_a.sh", "tests/test_b.sh", "tests/test_c.sh"]
        self.enterContext(mock.patch.object(step, "changed_paths", return_value=self.files))
        self.enterContext(mock.patch.object(step, "reads", return_value={n: set(self.files) for n in self.names}))
        self.enterContext(mock.patch.object(step, "needed_submodules", return_value=[]))
        self.run_guard = self.enterContext(mock.patch.object(step, "run_bounded"))

    def check_pass(self, exits, expected):
        self.run_guard.reset_mock()
        self.run_guard.side_effect = [subprocess.CompletedProcess([], c) for c in exits]
        # Capture step.main()'s synthetic "FAILED tests/test_b.sh (exit 1)" lines so a passing
        # test never leaks failure-shaped stdout into new_red_only.sh's diff.
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(step.main([]), int(any(exits)))
        self.assertEqual([call.args[0][1] for call in self.run_guard.call_args_list], expected)

    def test_persistent_red_rechecks_all_previous_failures(self):
        self.check_pass([0, 1, 2], self.names)
        self.check_pass([1, 0], self.names[1:])

    def test_recovery_requires_full_ordered_run_even_with_a_new_failure(self):
        self.check_pass([0, 1, 0], self.names)
        self.check_pass([0, 0, 0, 1], self.names[1:2] + self.names)
        self.check_pass([0, 0, 0, 0], self.names[1:2] + self.names)

    def test_scope_and_invalid_hints(self):
        self.check_pass([0, 1, 0], self.names)
        for key, value in (("GITHUB_EVENT_NAME", "pull_request"), ("GITHUB_RUN_ATTEMPT", "2"),
                           ("NEW_RED_ONLY_BASE_TIER", ""), ("GITHUB_SHA", "b" * 40)):
            with mock.patch.dict(step.os.environ, {key: value}):
                self.check_pass([0, 0, 0], self.names)
        step.retry_hint(self.files, self.names).write_text("tests/outside.sh\\n")
        self.check_pass([0, 0, 0], self.names)
        self.files.append("other")
        self.check_pass([0, 0, 0], self.names)


class SelectTests(unittest.TestCase):
    def test_execution_reuses_selection_read_graph(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW,
                     "tests/test_a.sh": "source tests/lib/helper.sh\n",
                     "tests/lib/helper.sh": "cat docs/x.md\n",
                     "tests/test_b.sh": "true\n", "docs/x.md": "x"})
        expected = step.reads(root)["tests/test_a.sh"]
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.object(step, "changed_paths", return_value=["docs/x.md"]), \
                mock.patch.object(step, "reads", wraps=step.reads) as reads, \
                mock.patch.object(step, "needed_submodules", wraps=step.needed_submodules) as subs, \
                mock.patch.object(step, "run_bounded",
                                  return_value=subprocess.CompletedProcess([], 0)) as run:
            self.assertEqual(step.main([]), 0)
        reads.assert_called_once_with(root)
        subs.assert_called_once_with("tests/test_a.sh", root, expected)
        run.assert_called_once_with(["bash", "tests/test_a.sh"], cwd=root, timeout=step.GUARD_TIMEOUT)

    def test_explicit_empty_read_graph_is_not_rebuilt(self) -> None:
        with mock.patch.object(step, "reads", side_effect=AssertionError("unexpected scan")):
            self.assertEqual(step.select(["docs/x.md"], closures={}), [])

    def test_a_path_behind_a_root_variable_selects_the_guard(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, ".github/workflows/nightly.yml": "x",
                     "tests/test_a.sh": 'grep -q zig "$ROOT/.github/workflows/nightly.yml"\n',
                     "tests/test_b.sh": "true\n"})
        self.assertEqual([g for g, _ in step.select([".github/workflows/nightly.yml"], root)], ["tests/test_a.sh"])

    def test_a_spelled_helper_script_is_followed(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW,
                     "tests/test_a.sh": "source tests/lib/helper.sh\n",
                     "tests/lib/helper.sh": 'cat "${REPO_ROOT}/scripts/install-zig-ci.sh"\n',
                     "scripts/install-zig-ci.sh": "x", "tests/test_b.sh": "true\n"})
        self.assertIn("tests/test_a.sh", dict(step.select(["scripts/install-zig-ci.sh"], root)))

    def test_a_guard_selects_itself_and_nothing_unrelated(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": "true\n",
                     "tests/test_b.sh": "cat docs/x.md\n", "docs/x.md": "x", "docs/y.md": "y"})
        self.assertEqual([g for g, _ in step.select(["tests/test_a.sh", "docs/y.md"], root)], ["tests/test_a.sh"])

    def test_a_guard_ci_guards_does_not_run_is_not_selected(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": "true\n",
                     "tests/test_b.sh": "true\n", "tests/test_c.sh": "cat docs/x.md\n", "docs/x.md": "x"})
        self.assertEqual(step.select(["docs/x.md"], root), [])

    def test_a_file_a_guard_spells_before_it_exists_routes_the_pull_request_that_adds_it(self) -> None:
        # cmux#70115 made a guard spell scripts/ci/check_runs_on_pools.py and #70777 generated the map a minute
        # apart; a path counted only once tracked, so the change that made it real changed the map with no step to
        # judge it. A not-yet-tracked path under tests/, scripts/, ci/ or .github/ that names a file counts now.
        guard = "grep -q x scripts/ci/new_check.py\nls scripts/ci/*.sh scripts/ci/dir/ docs/later.md\n"
        before = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": guard,
                       "tests/test_b.sh": "true\n"})
        self.assertIn("scripts/ci/new_check.py\n", step.render(before))
        self.assertEqual(dict(step.select(["scripts/ci/new_check.py"], before)),
                         {"tests/test_a.sh": ["scripts/ci/new_check.py"]})
        # Globs, directories and paths outside those trees stay out.
        for absent in ("scripts/ci/*.sh", "scripts/ci/dir", "docs/later.md"):
            self.assertNotIn(f"{absent}\n", step.render(before))
        # Adding the file leaves the map as it was: no drift for the next pull request.
        after = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": guard,
                      "tests/test_b.sh": "true\n", "scripts/ci/new_check.py": "x"})
        self.assertEqual(step.render(before), step.render(after))

    def test_a_submodule_a_reader_declares_is_initialized_for_the_guard_that_reaches_it(self) -> None:
        # toolchain_notices.py reads ghostty-next/build.zig.zon through toolchains.json, so no guard spells it:
        # the guard reached the reader with ghostty-next empty and failed "ghostty-next/build.zig.zon: missing".
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, ".gitmodules": '[submodule "sub"]\n\tpath = sub\n',
                     "tests/test_a.sh": 'bash "$ROOT/scripts/check.sh"\n',
                     "scripts/check.sh": 'python3 "$ROOT/tools/notices.py"\n',
                     "tools/notices.py": "# reads-submodule: sub (its manifest names it, no path spells it)\n",
                     "tests/test_b.sh": "true\n"})
        self.assertEqual(step.needed_submodules("tests/test_a.sh", root), ["sub"])
        self.assertEqual(step.needed_submodules("tests/test_b.sh", root), [])

    def test_the_real_tree(self) -> None:
        got = dict(step.select([".github/workflows/nightly.yml", "scripts/install-zig-ci.sh"]))
        self.assertIn("tests/test_ci_universal_release_settings.sh", got)
        self.assertIn("tests/test_install_zig_ci_no_sudo.sh", got)

    def test_every_shell_guard_of_ci_guards_is_covered(self) -> None:
        text = (ROOT / step.WORKFLOW).read_text()
        named = {g for g in step.GUARD.findall(text) if (ROOT / g).is_file()}
        self.assertEqual(set(step.guards()), named)
        self.assertTrue(all(g in r for g, r in step.reads().items()), "a guard must route on its own file")

    def test_the_step_inputs_are_exactly_the_derived_reads(self) -> None:
        """The table builds the step's `inputs_from` from the tree as it loads (ci_steps.BUILT_INPUTS): its inputs
        are its own plus exactly what the guards read, with no committed copy to drift."""
        import ci_steps
        table_step = ci_steps.load().steps["shell-guards-reading-changes"]
        self.assertEqual(table_step.inputs_from, step.INPUTS)
        own = tuple(ci_steps.own_inputs("shell-guards-reading-changes"))
        self.assertEqual(table_step.inputs, own + tuple(step.derived_inputs()))

    def test_the_map_is_built_where_it_is_used_never_committed(self) -> None:
        """Leo, 2026-10-21: "don't commit generatable files". The committed copy drifted on every base merge and
        refused the pull request until someone ran --write by hand (cmux#75659 three times in six hours)."""
        tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", step.INPUTS],
                                 capture_output=True, text=True, check=True).stdout
        readers = _workflows_checking_out(step.INPUTS)
        if tracked and readers:
            # The pin that brings ci_steps.BUILT_INPUTS cannot land with the map gone, and the map cannot go before
            # ci_steps builds it: until cmux's follow-up drops it (and its sparse-checkout lines) in one change, the
            # base may still commit it, but only while a workflow still checks it out. Once none does, this binds.
            return
        self.assertEqual(readers, [], f"{step.INPUTS} is built by ci_steps.load; no workflow checks it out (BUILT_INPUTS_SPARSE)")
        self.assertEqual(tracked, "", f"{step.INPUTS} is built by ci_steps.load; take it out of git")
        ignored = subprocess.run(["git", "-C", str(ROOT), "check-ignore", "-q", "--no-index", step.INPUTS])
        self.assertEqual(ignored.returncode, 0, f"{step.INPUTS} (--write's output) belongs in .gitignore")

    def test_a_built_map_is_cached_by_the_tree_and_never_stale(self) -> None:
        """ci_steps.built_inputs reads a tree it built before from BUILT_INPUTS_CACHE; any edit, committed or not,
        is a new key, so the map is never older than the tree."""
        import ci_steps
        from unittest import mock
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": "cat docs/one.md\n",
                     "tests/test_b.sh": "true\n", "docs/one.md": "x", "docs/two.md": "y",
                     "scripts/ci/shell_guards_reading_changes.py":
                         (ROOT / "scripts/ci/shell_guards_reading_changes.py").read_text()})
        cache = Path(tempfile.mkdtemp())
        name = "ci/shell-guard-reads.txt"
        with mock.patch.object(ci_steps, "BUILT_INPUTS_CACHE", cache), \
                mock.patch.dict(ci_steps._built_inputs, clear=True):
            first = ci_steps.built_inputs(name, root)
            self.assertIn("docs/one.md", first)
            self.assertEqual(len(list(cache.glob("*.txt"))), 1)
            ci_steps._built_inputs.clear()
            self.assertEqual(ci_steps.built_inputs(name, root), first)
            (root / "tests/test_a.sh").write_text("cat docs/two.md\n")  # not even staged
            ci_steps._built_inputs.clear()
            second = ci_steps.built_inputs(name, root)
            self.assertIn("docs/two.md", second)
            self.assertNotIn("docs/one.md", second)

    def test_the_step_routes_by_a_derived_read_on_a_pull_request(self) -> None:
        import ci_steps
        got = ci_steps.route(ci_steps.load(), ["scripts/install-zig-ci.sh"], pr_scope=True)
        self.assertIn("shell-guards-reading-changes", got["linux"])


class ParallelExecutionTests(unittest.TestCase):
    def test_parallel_runs_guards_concurrently_with_deterministic_ordered_output(self) -> None:
        wf = (
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_a.sh\n"
            "      - run: bash tests/test_b.sh\n"
            "      - run: bash tests/test_c.sh\n"
            "      - run: bash tests/test_d.sh\n"
        )
        # Deterministic 3-way rendezvous barrier: each concurrent guard marks arrival and waits
        # for all 3 siblings before exiting. Serial execution deadlocks until timeout (exit 99),
        # while parallel execution completes immediately with zero wall-clock flakiness under load.
        barrier_snippet = (
            'mkdir -p .barrier && : > ".barrier/$1"\n'
            'i=0\n'
            'while [ ! -f .barrier/a ] || [ ! -f .barrier/c ] || [ ! -f .barrier/d ]; do\n'
            '  i=$((i + 1))\n'
            '  [ "$i" -lt 200 ] || { echo "barrier timeout for $1" >&2; exit 99; }\n'
            '  sleep 0.05\n'
            'done\n'
        )
        root = tree({
            ".github/workflows/ci-guards.yml": wf,
            "docs/x.md": "x\n",
            "tests/barrier.sh": barrier_snippet,
            "tests/test_a.sh": "cat docs/x.md >/dev/null\nbash tests/barrier.sh a || exit 99\necho A-out\n",
            "tests/test_b.sh": "cat docs/x.md >/dev/null\necho B-err >&2\nexit 2\n",
            "tests/test_c.sh": "cat docs/x.md >/dev/null\nbash tests/barrier.sh c || exit 99\necho C-out\n",
            "tests/test_d.sh": "cat docs/x.md >/dev/null\nbash tests/barrier.sh d || exit 99\necho D-out\n",
        })
        buf = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.object(step, "changed_paths", return_value=["docs/x.md"]), \
                contextlib.redirect_stdout(buf):
            rc = step.main(["--jobs", "4"])
        out = buf.getvalue()
        self.assertEqual(rc, 1)
        self.assertNotIn("barrier timeout", out)
        # Output blocks must appear in deterministic guard order without interleaving.
        groups = [line for line in out.splitlines() if line.startswith("::group::")]
        self.assertEqual(groups, [
            "::group::tests/test_a.sh",
            "::group::tests/test_b.sh",
            "::group::tests/test_c.sh",
            "::group::tests/test_d.sh",
        ])
        self.assertEqual(out.count("::endgroup::"), 4)
        idx_a = out.index("::group::tests/test_a.sh")
        idx_b = out.index("::group::tests/test_b.sh")
        idx_c = out.index("::group::tests/test_c.sh")
        idx_d = out.index("::group::tests/test_d.sh")
        self.assertIn("A-out", out[idx_a:idx_b])
        self.assertIn("B-err", out[idx_b:idx_c])
        self.assertIn("FAILED tests/test_b.sh (exit 2)", out[idx_b:idx_c])
        self.assertIn("C-out", out[idx_c:idx_d])
        self.assertIn("D-out", out[idx_d:])

    def test_parallel_timeout_exits_124_and_runs_remaining_guards(self) -> None:
        wf = (
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_a.sh\n"
            "      - run: bash tests/test_b.sh\n"
        )
        root = tree({
            ".github/workflows/ci-guards.yml": wf,
            "docs/x.md": "x\n",
            "tests/test_a.sh": "cat docs/x.md >/dev/null\n",
            "tests/test_b.sh": "cat docs/x.md >/dev/null\n",
        })

        def fake_run(cmd, **kwargs):
            if cmd[1] == "tests/test_a.sh":
                raise subprocess.TimeoutExpired(cmd, step.GUARD_TIMEOUT)
            return subprocess.CompletedProcess(cmd, 0)

        buf = io.StringIO()
        with mock.patch.object(step, "ROOT", root),                 mock.patch.object(step, "run_bounded", side_effect=fake_run),                 contextlib.redirect_stdout(buf):
            failed = step.run_guards(["tests/test_a.sh", "tests/test_b.sh"],
                                     {"tests/test_a.sh": {"tests/test_a.sh"}, "tests/test_b.sh": {"tests/test_b.sh"}},
                                     jobs=2)
        self.assertEqual(failed, ["tests/test_a.sh"])
        out = buf.getvalue()
        self.assertIn("tests/test_a.sh ran past", out)
        self.assertIn("FAILED tests/test_a.sh (exit 124)", out)
        self.assertNotIn("FAILED tests/test_b.sh", out)

    def test_parallel_deduplicates_submodule_init_and_isolates_init_failure(self) -> None:
        root = tree({
            ".github/workflows/ci-guards.yml": WORKFLOW,
            ".gitmodules": '[submodule "good"]\n\tpath = good\n[submodule "bad"]\n\tpath = bad\n',
            "scripts/ci/init-submodule.sh": "exit 0\n",
            "tests/test_a.sh": "cat good/file\n",
            "tests/test_b.sh": "cat good/file\n",
            "tests/test_c.sh": "cat bad/file\n",
            "tests/test_d.sh": "true\n",
        })
        init_calls: list[str] = []
        guard_calls: list[str] = []

        def fake_subproc(cmd, **kwargs):
            init_calls.append(cmd[2])
            rc = 7 if cmd[2] == "bad" else 0
            return subprocess.CompletedProcess(cmd, rc, stdout=f"init {cmd[2]}\n")

        def fake_run(cmd, **kwargs):
            guard_calls.append(cmd[1])
            return subprocess.CompletedProcess(cmd, 0)

        names = ["tests/test_a.sh", "tests/test_b.sh", "tests/test_c.sh", "tests/test_d.sh"]
        closures = {n: {n} for n in names}
        buf = io.StringIO()
        with mock.patch.object(step, "ROOT", root),                 mock.patch.object(step.subprocess, "run", side_effect=fake_subproc),                 mock.patch.object(step, "run_bounded", side_effect=fake_run),                 contextlib.redirect_stdout(buf):
            failed = step.run_guards(names, closures, jobs=4)
        # Each unique submodule is initialized exactly once serially before guards run.
        self.assertEqual(init_calls, ["good", "bad"])
        # Guard needing failed submodule `bad` is skipped and fails with init exit code 7; others run.
        self.assertEqual(sorted(guard_calls), ["tests/test_a.sh", "tests/test_b.sh", "tests/test_d.sh"])
        self.assertEqual(failed, ["tests/test_c.sh"])
        self.assertIn("FAILED tests/test_c.sh (exit 7)", buf.getvalue())

    def test_worker_jobs_respects_flag_env_and_cpu_cap(self) -> None:
        with mock.patch.object(step, "usable_cpus", return_value=32):
            with mock.patch.dict(step.os.environ, {}, clear=False):
                step.os.environ.pop("SHELL_GUARD_JOBS", None)
                self.assertEqual(step.worker_jobs(), step.MAX_JOBS)
                self.assertEqual(step.worker_jobs(3), 3)
                self.assertEqual(step.worker_jobs(0), 1)
            with mock.patch.dict(step.os.environ, {"SHELL_GUARD_JOBS": "5"}):
                self.assertEqual(step.worker_jobs(), 5)
            with mock.patch.dict(step.os.environ, {"SHELL_GUARD_JOBS": "bogus"}):
                self.assertEqual(step.worker_jobs(), step.MAX_JOBS)



class _FakePrismdShellServer:
    """Minimal AF_UNIX HTTP server speaking the prismd /v1/ac/{has,scope/digest} contract."""

    def __init__(self, sock_path: Path) -> None:
        import http.server
        import json as _json
        import socketserver

        self.sock_path = sock_path
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.get_keys: list[str] = []
        self.put_headers: list[tuple[str, str | None]] = []
        parent = self

        class _Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):  # noqa: ARG002
                return

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = _json.loads(self.rfile.read(length).decode("utf-8"))
                keys = body.get("keys", [])
                parent.has_calls.append(list(keys))
                present = [k for k in keys if k in parent.store]
                out = _json.dumps({"present": present}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

            def do_GET(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                parent.get_keys.append(key)
                val = parent.store.get(key)
                if val is None:
                    self.send_response(404)
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(val)))
                self.end_headers()
                self.wfile.write(val)

            def do_PUT(self):
                prefix = "/v1/ac/"
                key = self.path[len(prefix):] if self.path.startswith(prefix) else self.path
                length = int(self.headers.get("Content-Length", "0"))
                parent.store[key] = self.rfile.read(length)
                parent.put_headers.append((key, self.headers.get("X-Prism-TTL-Seconds")))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

        class _UnixHTTPServer(socketserver.UnixStreamServer):
            allow_reuse_address = True

        self._srv = _UnixHTTPServer(str(sock_path), _Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=2)


def _git_commit(root: Path, message: str) -> None:
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    subprocess.run(
        [
            "git",
            "-C",
            str(root),
            "-c",
            "user.name=test",
            "-c",
            "user.email=test@example.com",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-q",
            "-m",
            message,
        ],
        check=True,
    )


class PrismActionCacheTests(unittest.TestCase):
    def _make_committed_repo(self, files: dict[str, str]) -> Path:
        td = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-prism-")
        self.addCleanup(td.cleanup)
        root = Path(td.name) / "repo"
        root.mkdir()
        all_files = {".gitignore": "__pycache__/\n*.pyc\n", **files}
        for name, text in all_files.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text, encoding="utf-8")
        subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
        _git_commit(root, "initial")
        return root

    def _start_prismd(self) -> _FakePrismdShellServer:
        td = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-sock-")
        self.addCleanup(td.cleanup)
        srv = _FakePrismdShellServer(Path(td.name) / "p.sock")
        self.addCleanup(srv.close)
        return srv

    def test_cold_warm_cross_commit_and_diff_fail_closed(self) -> None:
        counter_dir = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-cnt-")
        self.addCleanup(counter_dir.cleanup)
        counter_file = Path(counter_dir.name) / "runs.log"

        wf = (
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_alpha.sh\n"
            "      - run: bash tests/test_beta.sh\n"
            "      - run: bash tests/test_diff_guard.sh\n"
        )
        root = self._make_committed_repo({
            ".github/workflows/ci-guards.yml": wf,
            "scripts/alpha.txt": "alpha-v1\n",
            "scripts/beta.txt": "beta-v1\n",
            "tests/test_alpha.sh": (
                f'echo alpha >> "{counter_file}"\n'
                'echo "ALPHA:$(cat scripts/alpha.txt)"\n'
            ),
            "tests/test_beta.sh": (
                f'echo beta >> "{counter_file}"\n'
                'echo "BETA:$(cat scripts/beta.txt)"\n'
            ),
            "tests/test_diff_guard.sh": (
                f'echo diff >> "{counter_file}"\n'
                '# git diff check must fail closed and never cache\n'
                'cat scripts/alpha.txt >/dev/null\n'
                'echo "DIFF-GUARD-OK"\n'
            ),
        })
        srv = self._start_prismd()
        env = {
            "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_SHELL_GUARDS_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        names = ["tests/test_alpha.sh", "tests/test_beta.sh", "tests/test_diff_guard.sh"]
        closures = step.reads(root)

        # 1. Cold run: all 3 execute; only the 2 pure guards are stored with 7-day TTL.
        buf1 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf1):
            failed1 = step.run_guards(names, closures, jobs=2)
        self.assertEqual(failed1, [])
        self.assertEqual(sorted(counter_file.read_text().splitlines()), ["alpha", "beta", "diff"])
        self.assertEqual(len(srv.has_calls), 1)
        self.assertEqual(len(srv.has_calls[0]), 2)
        self.assertTrue(all(k.startswith("ci-shell-guards/") for k in srv.has_calls[0]))
        self.assertEqual(len(srv.put_headers), 2)
        self.assertTrue(all(ttl == "604800" for _, ttl in srv.put_headers))
        self.assertNotIn("cached (prismd)", buf1.getvalue())

        # 2. Warm parallel run: 2 pure guards hit cache (0 re-runs), diff guard still runs.
        counter_file.write_text("")
        buf2 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf2):
            failed2 = step.run_guards(names, closures, jobs=2)
        self.assertEqual(failed2, [])
        self.assertEqual(counter_file.read_text().splitlines(), ["diff"])
        out2 = buf2.getvalue()
        self.assertIn("::group::tests/test_alpha.sh", out2)
        self.assertIn("ALPHA:alpha-v1", out2)
        self.assertIn("BETA:beta-v1", out2)
        self.assertIn("shell_guards_reading_changes: 2/3 guard(s) cached (prismd)", out2)

        # 3. Warm serial run (--jobs 1): also hits cache for the 2 pure guards.
        counter_file.write_text("")
        buf3 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf3):
            failed3 = step.run_guards(names, closures, jobs=1)
        self.assertEqual(failed3, [])
        self.assertEqual(counter_file.read_text().splitlines(), ["diff"])
        self.assertIn("shell_guards_reading_changes: 2/3 guard(s) cached (prismd)", buf3.getvalue())

        # 4. Cross-commit edit to scripts/beta.txt: test_alpha.sh STAYS cached, test_beta.sh re-runs!
        (root / "scripts/beta.txt").write_text("beta-v2\n", encoding="utf-8")
        _git_commit(root, "update beta")
        counter_file.write_text("")
        buf4 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf4):
            failed4 = step.run_guards(names, step.reads(root), jobs=2)
        self.assertEqual(failed4, [])
        self.assertEqual(sorted(counter_file.read_text().splitlines()), ["beta", "diff"])
        out4 = buf4.getvalue()
        self.assertIn("ALPHA:alpha-v1", out4)
        self.assertIn("BETA:beta-v2", out4)
        self.assertIn("shell_guards_reading_changes: 1/3 guard(s) cached (prismd)", out4)

    def test_opt_outs_and_dirty_tree_fail_closed(self) -> None:
        counter_dir = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-opt-")
        self.addCleanup(counter_dir.cleanup)
        counter_file = Path(counter_dir.name) / "runs.log"

        wf = "jobs:\n  g:\n    steps:\n      - run: bash tests/test_a.sh\n"
        root = self._make_committed_repo({
            ".github/workflows/ci-guards.yml": wf,
            "scripts/a.txt": "v1\n",
            "tests/test_a.sh": f'echo "a:$(cat scripts/a.txt)" >> "{counter_file}"\n',
        })
        srv = self._start_prismd()
        base_env = {
            "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_SHELL_GUARDS_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        closures = step.reads(root)
        # Seed cache first.
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(step.run_guards(["tests/test_a.sh"], closures, jobs=1), [])
        self.assertEqual(len(srv.store), 1)

        # Opt-out flags & env vars (including Rule #0 PRISM_DAEMON_SOCKET="") must bypass prismd.
        opt_outs = [
            ({}, True),
            ({"CMUX_PRISMD_DISABLE": "1"}, False),
            ({"PRISM_DAEMON_SOCKET": ""}, False),
            ({"CMUX_SHELL_GUARDS_NO_PRISM_CACHE": "1"}, False),
            ({"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "tests/test_a.sh"}, False),
        ]
        for extra_env, no_cache_flag in opt_outs:
            counter_file.write_text("")
            has_before = len(srv.has_calls)
            buf = io.StringIO()
            with mock.patch.object(step, "ROOT", root), \
                    mock.patch.dict(os.environ, {**base_env, **extra_env}), \
                    contextlib.redirect_stdout(buf):
                rc_list = step.run_guards(["tests/test_a.sh"], closures, jobs=1, no_prism_cache=no_cache_flag)
            self.assertEqual(rc_list, [])
            self.assertEqual(counter_file.read_text().splitlines(), ["a:v1"])
            self.assertEqual(len(srv.has_calls), has_before)
            self.assertNotIn("cached (prismd)", buf.getvalue())

        # Dirty working tree must fail closed and execute live.
        (root / "scripts/a.txt").write_text("v1-dirty\n", encoding="utf-8")
        counter_file.write_text("")
        has_before = len(srv.has_calls)
        buf = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, base_env), \
                contextlib.redirect_stdout(buf):
            self.assertEqual(step.run_guards(["tests/test_a.sh"], closures, jobs=1), [])
        self.assertEqual(counter_file.read_text().splitlines(), ["a:v1-dirty"])
        self.assertEqual(len(srv.has_calls), has_before)
        self.assertNotIn("cached (prismd)", buf.getvalue())

    def test_failing_guard_never_cached_while_passing_sibling_is_cached(self) -> None:
        counter_dir = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-fail-")
        self.addCleanup(counter_dir.cleanup)
        counter_file = Path(counter_dir.name) / "runs.log"

        wf = (
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_pass.sh\n"
            "      - run: bash tests/test_fail.sh\n"
        )
        root = self._make_committed_repo({
            ".github/workflows/ci-guards.yml": wf,
            "scripts/p.txt": "ok\n",
            "tests/test_pass.sh": f'echo pass >> "{counter_file}"\ncat scripts/p.txt\n',
            "tests/test_fail.sh": f'echo fail >> "{counter_file}"\necho BOOM\nexit 3\n',
        })
        srv = self._start_prismd()
        env = {
            "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_SHELL_GUARDS_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        names = ["tests/test_pass.sh", "tests/test_fail.sh"]
        closures = step.reads(root)

        buf1 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf1):
            failed1 = step.run_guards(names, closures, jobs=2)
        self.assertEqual(failed1, ["tests/test_fail.sh"])
        self.assertEqual(len(srv.store), 1)

        counter_file.write_text("")
        buf2 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf2):
            failed2 = step.run_guards(names, closures, jobs=2)
        self.assertEqual(failed2, ["tests/test_fail.sh"])
        self.assertEqual(counter_file.read_text().splitlines(), ["fail"])
        out2 = buf2.getvalue()
        self.assertIn("FAILED tests/test_fail.sh (exit 3)", out2)
        self.assertIn("shell_guards_reading_changes: 1/2 guard(s) cached (prismd)", out2)

    def test_ci_stable_overlay_preserves_untouched_hits_and_hashes_overlaid_guard(self) -> None:
        counter_dir = tempfile.TemporaryDirectory(dir="/tmp", prefix="sg-ov-")
        self.addCleanup(counter_dir.cleanup)
        counter_file = Path(counter_dir.name) / "runs.log"

        wf = (
            "jobs:\n  g:\n    steps:\n"
            "      - run: bash tests/test_alpha.sh\n"
            "      - run: bash tests/test_beta.sh\n"
        )
        root = self._make_committed_repo({
            ".github/workflows/ci-guards.yml": wf,
            "scripts/alpha.txt": "a1\n",
            "scripts/beta.txt": "b1\n",
            "tests/test_alpha.sh": f'echo alpha >> "{counter_file}"\ncat scripts/alpha.txt\n',
            "tests/test_beta.sh": f'echo beta-v1 >> "{counter_file}"\ncat scripts/beta.txt\n',
        })
        srv = self._start_prismd()
        env = {
            "PRISM_DAEMON_SOCKET": str(srv.sock_path),
            "CMUX_PRISMD_DISABLE": "",
            "CMUX_PRISM_DAEMON": "",
            "CMUX_SHELL_GUARDS_NO_PRISM_CACHE": "",
            "CMUX_NEW_RED_ONLY_RECHECK_PATHS": "",
        }
        names = ["tests/test_alpha.sh", "tests/test_beta.sh"]
        closures = step.reads(root)

        # 1. Cold run populates both guards.
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(step.run_guards(names, closures, jobs=2), [])
        self.assertEqual(sorted(counter_file.read_text().splitlines()), ["alpha", "beta-v1"])

        # 2. Unrelated ci-stable overlay under scripts/ci/ and tests/ keeps BOTH guards cached!
        (root / "scripts/ci").mkdir(parents=True, exist_ok=True)
        (root / "scripts/ci/overlaid_helper.py").write_text("# ci-stable\n", encoding="utf-8")
        (root / "tests/test_other_overlay.sh").write_text("echo ok\n", encoding="utf-8")
        counter_file.write_text("")
        buf_ov1 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf_ov1):
            self.assertEqual(step.run_guards(names, closures, jobs=2), [])
        self.assertEqual(counter_file.read_text().splitlines(), [])
        self.assertIn("shell_guards_reading_changes: 2/2 guard(s) cached (prismd)", buf_ov1.getvalue())

        # 3. Overlaying tests/test_beta.sh invalidates ONLY beta (alpha stays cached!) and caches overlaid beta!
        (root / "tests/test_beta.sh").write_text(f'echo beta-v2 >> "{counter_file}"\ncat scripts/beta.txt\n', encoding="utf-8")
        counter_file.write_text("")
        buf_ov2 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf_ov2):
            self.assertEqual(step.run_guards(names, closures, jobs=2), [])
        self.assertEqual(counter_file.read_text().splitlines(), ["beta-v2"])
        self.assertIn("shell_guards_reading_changes: 1/2 guard(s) cached (prismd)", buf_ov2.getvalue())

        # 4. Second run with same overlaid tests/test_beta.sh hits BOTH guards in prismd!
        counter_file.write_text("")
        buf_ov3 = io.StringIO()
        with mock.patch.object(step, "ROOT", root), \
                mock.patch.dict(os.environ, env), \
                contextlib.redirect_stdout(buf_ov3):
            self.assertEqual(step.run_guards(names, closures, jobs=2), [])
        self.assertEqual(counter_file.read_text().splitlines(), [])
        self.assertIn("shell_guards_reading_changes: 2/2 guard(s) cached (prismd)", buf_ov3.getvalue())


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
        and os.environ.get('TEST_SHELL_GUARDS_READING_CHANGES_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
