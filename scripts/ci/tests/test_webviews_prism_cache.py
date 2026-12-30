#!/usr/bin/env python3
"""Hermetic unit and end-to-end tests for webviews_prism_cache.py + run-webviews-tests.sh."""
from __future__ import annotations

import http.server
import json
import os
from pathlib import Path
import socketserver
import stat
import subprocess
import sys
import tempfile
import threading
import unittest

CI_DIR = Path(__file__).resolve().parents[1]
if str(CI_DIR) not in sys.path:
    sys.path.insert(0, str(CI_DIR))

import webviews_prism_cache as wpc  # noqa: E402

RUNNER = CI_DIR / "run-webviews-tests.sh"


class _ThreadingUnixHTTPServer(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True
    allow_reuse_address = True


class _FakePrismd:
    def __init__(self, sock_path: Path, *, fail_status: int | None = None) -> None:
        self.sock_path = sock_path
        self.fail_status = fail_status
        self.store: dict[str, bytes] = {}
        self.has_calls: list[list[str]] = []
        self.get_calls: list[str] = []
        self.put_calls: list[tuple[str, dict[str, str], int]] = []
        self._lock = threading.Lock()
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt: str, *args) -> None:
                return

            def _send(self, code: int, body: bytes, ctype: str = "application/json") -> None:
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length > 0 else b"{}"
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if self.path != "/v1/ac/has":
                    self._send(404, b'{"error":"not found"}')
                    return
                data = json.loads(raw.decode("utf-8"))
                keys = list(data.get("keys") or [])
                with parent._lock:
                    parent.has_calls.append(keys)
                    present = [k for k in keys if k in parent.store]
                self._send(200, json.dumps({"present": present}).encode("utf-8"))

            def do_GET(self) -> None:
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if not self.path.startswith("/v1/ac/"):
                    self._send(404, b'{"error":"not found"}')
                    return
                key = self.path[len("/v1/ac/") :]
                with parent._lock:
                    parent.get_calls.append(key)
                    val = parent.store.get(key)
                if val is None:
                    self._send(404, b'{"error":"miss"}')
                    return
                self._send(200, val)

            def do_PUT(self) -> None:
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length > 0 else b""
                if parent.fail_status is not None:
                    self._send(parent.fail_status, b'{"error":"injected"}')
                    return
                if not self.path.startswith("/v1/ac/"):
                    self._send(404, b'{"error":"not found"}')
                    return
                if len(raw) > 65536:
                    self._send(413, b'{"error":"payload exceeds 65536 bytes"}')
                    return
                key = self.path[len("/v1/ac/") :]
                hdrs = {k.lower(): v for k, v in self.headers.items()}
                with parent._lock:
                    parent.put_calls.append((key, hdrs, len(raw)))
                    parent.store[key] = raw
                self._send(200, b'{"ok":true}')

        if sock_path.exists():
            sock_path.unlink()
        self._srv = _ThreadingUnixHTTPServer(str(sock_path), Handler)
        self._thread = threading.Thread(target=self._srv.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._srv.shutdown()
        self._srv.server_close()
        self._thread.join(timeout=5)
        if self.sock_path.exists():
            self.sock_path.unlink()


def _git(repo: Path, *args: str) -> None:
    env = {
        **os.environ,
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=str(repo), env=env, check=True, capture_output=True)


def _write_files(repo: Path, files: dict[str, str]) -> None:
    for rel, content in files.items():
        target = repo / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")


def _make_committed_repo(root: Path, files: dict[str, str]) -> Path:
    base_files = {
        "webviews/package.json": json.dumps({"name": "webviews-test", "devDependencies": {"playwright": "1.50.0"}}) + "\n",
        "webviews/bun.lock": "{}\n",
        "webviews/bunfig.toml": "[test]\n",
        "webviews/tsconfig.json": "{}\n",
        "scripts/ci/run-webviews-tests.sh": "# stub\n",
    }
    base_files.update(files)
    _write_files(root, base_files)
    _git(root, "init", "-q")
    _git(root, "add", "-A")
    _git(root, "commit", "-q", "-m", "initial")
    return root


def _make_fake_bun(bin_dir: Path, *, version: str = "1.4.4") -> Path:
    bin_dir.mkdir(parents=True, exist_ok=True)
    bun = bin_dir / "bun"
    bun.write_text(
        f"""#!/usr/bin/env bash
if [ "$1" = "--version" ]; then
  echo "{version}"
  exit 0
fi
if [ "$1" = "test" ]; then
  shift
  files=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --timeout) shift 2 ;;
      *) files+=("$1"); shift ;;
    esac
  done
  for f in "${{files[@]}}"; do
    clean="${{f#./}}"
    printf '%s\\n' "$clean" >> "$BUN_CALLS"
    if [ "${{FAKE_BUN_WARN:-0}}" = 1 ] && [[ "$clean" == *warn* ]]; then
      echo "::warning::synthetic warning"
    fi
    if [ "${{FAKE_BUN_FLAKY:-0}}" = 1 ] && [[ "$clean" == *flaky* ]]; then
      if [ ! -f "$BUN_CALLS.flaky" ]; then
        touch "$BUN_CALLS.flaky"
        echo "(fail) flaky first attempt"
        exit 1
      fi
    fi
    if [ "${{FAKE_BUN_RANNONE:-0}}" = 1 ] && [[ "$clean" == *rannone* ]]; then
      echo "skipping chromium: synthetic"
      echo " 0 pass"
      echo " 1 skip"
      echo "Ran 0 tests across 1 file."
      exit 0
    fi
    echo "$clean:"
    echo "(pass) $clean works [0.10ms]"
  done
  echo ""
  echo " ${{#files[@]}} pass"
  echo " 0 fail"
  echo "Ran ${{#files[@]}} tests across ${{#files[@]}} files. [1.00ms]"
  exit 0
fi
exit 9
""",
        encoding="utf-8",
    )
    bun.chmod(bun.stat().st_mode | stat.S_IXUSR)
    return bun


class WebviewsPrismCacheTests(unittest.TestCase):
    def _run_runner(self, repo: Path, bin_dir: Path, calls_file: Path, extra_env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        env = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ.get('PATH', '')}",
            "BUN_CALLS": str(calls_file),
            "CMUX_WEB_TEST_JOBS": "2",
            "CMUX_WEB_TEST_PURE_BATCH_SIZE": "0",
            "CMUX_WEB_TEST_R2_TRANSFORM_CACHE": "0",
            "CMUX_WEB_TEST_SHARED_SERVERS": "0",
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        env.pop("CMUX_PRISMD_DISABLE", None)
        env.pop("CMUX_PRISM_DAEMON", None)
        env.pop("CMUX_WEB_TEST_NO_PRISM_CACHE", None)
        env.pop("PRISM_DAEMON_SOCKET", None)
        env.pop("CMUX_BROWSER_TESTS", None)
        env.pop("GITHUB_ACTIONS", None)
        env.pop("CI", None)
        env.update(extra_env)
        return subprocess.run(
            ["bash", str(RUNNER)],
            cwd=str(repo / "webviews"),
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_tier1_cold_warm_cross_commit_survival_and_invalidation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = _make_committed_repo(
                base / "repo",
                {
                    "webviews/src/a.ts": "export const a = 1;\n",
                    "webviews/src/b.ts": "export const b = 2;\n",
                    "webviews/test/a.test.ts": 'import { test, expect } from "bun:test";\nimport { a } from "../src/a";\ntest("a", () => expect(a).toBe(1));\n',
                    "webviews/test/b.test.ts": 'import { test, expect } from "bun:test";\nimport { b } from "../src/b";\ntest("b", () => expect(b).toBe(2));\n',
                },
            )
            bin_dir = base / "bin"
            _make_fake_bun(bin_dir)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            # 1. Cold run executes both files and records both with 7d TTL.
            calls1 = base / "calls1"
            res1 = base / "results1.json"
            passed1 = base / "passed1.txt"
            r1 = self._run_runner(
                repo,
                bin_dir,
                calls1,
                {
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "CMUX_WEB_TEST_RESULTS": str(res1),
                    "CMUX_WEB_TEST_PASSED_OUT": str(passed1),
                    "TAP_CI_ENABLED": "1",
                },
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(sorted(calls1.read_text().splitlines()), ["test/a.test.ts", "test/b.test.ts"])
            self.assertEqual(len(srv.has_calls), 1)
            self.assertEqual(len(srv.put_calls), 2)
            for _k, hdrs, _sz in srv.put_calls:
                self.assertEqual(hdrs.get("x-prism-ttl-seconds"), str(wpc.PRISM_AC_TTL_S))
            self.assertEqual(json.loads(res1.read_text()), {"test/a.test.ts": True, "test/b.test.ts": True})

            # 2. Warm run hits 2/2 via 1-RTT POST /v1/ac/has and invokes bun test ZERO times!
            calls2 = base / "calls2"
            res2 = base / "results2.json"
            passed2 = base / "passed2.txt"
            raw_dir = base / "raw2"
            r2 = self._run_runner(
                repo,
                bin_dir,
                calls2,
                {
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "CMUX_WEB_TEST_RESULTS": str(res2),
                    "CMUX_WEB_TEST_PASSED_OUT": str(passed2),
                    "CMUX_WEB_TEST_RAW_LOG_DIR": str(raw_dir),
                    "TAP_CI_ENABLED": "1",
                },
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertFalse(calls2.exists(), "warm 100% hit must not invoke bun test")
            self.assertIn("prismd L1 AC: reused 2 of 2 webviews test file(s)", r2.stdout)
            self.assertIn("2 cached via prismd", r2.stdout)
            self.assertEqual(json.loads(res2.read_text()), {"test/a.test.ts": True, "test/b.test.ts": True})
            self.assertEqual(sorted(passed2.read_text().splitlines()), ["test/a.test.ts", "test/b.test.ts"])
            self.assertIn('"schema":"tap-test/v1"', r2.stdout)
            self.assertIn('"outcome":"pass"', r2.stdout)
            self.assertTrue((raw_dir / "summary").is_file())

            # 3. Cross-commit survival: commit unrelated repo file + modify src/b.ts ->
            # test/a.test.ts STILL hits prismd, while test/b.test.ts misses and re-runs!
            _write_files(
                repo,
                {
                    "docs/unrelated.md": "hello\n",
                    "webviews/src/b.ts": "export const b = 3;\n",
                },
            )
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "edit b and unrelated doc")
            calls3 = base / "calls3"
            res3 = base / "results3.json"
            r3 = self._run_runner(
                repo,
                bin_dir,
                calls3,
                {
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "CMUX_WEB_TEST_RESULTS": str(res3),
                },
            )
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertEqual(calls3.read_text().splitlines(), ["test/b.test.ts"])
            self.assertIn("prismd L1 AC: reused 1 of 2 webviews test file(s)", r3.stdout)
            self.assertEqual(json.loads(res3.read_text()), {"test/a.test.ts": True, "test/b.test.ts": True})

            # 4. Global lockfile edit invalidates both files.
            _write_files(repo, {"webviews/bun.lock": '{"v":2}\n'})
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "bump bun.lock")
            calls4 = base / "calls4"
            r4 = self._run_runner(repo, bin_dir, calls4, {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertEqual(sorted(calls4.read_text().splitlines()), ["test/a.test.ts", "test/b.test.ts"])

    def test_tier2_repo_tree_and_fail_closed_exclusions_and_opt_outs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            repo = _make_committed_repo(
                base / "repo",
                {
                    # Tier 2 (always-run because it imports node:fs)
                    "webviews/test/fs_reader.test.ts": 'import fs from "node:fs";\nimport { test } from "bun:test";\ntest("fs", () => { void fs; });\n',
                    # Strictly uncacheable (prScope / diff-reading)
                    "webviews/test/pr_scope_guard.test.ts": 'import { test } from "bun:test";\nconst p = "prScope";\ntest(p, () => {});\n',
                    # Flaky retry-only pass (must NOT be cached!)
                    "webviews/test/flaky.test.ts": 'import { test } from "bun:test";\ntest("flaky", () => {});\n',
                    # Ran-none (must NOT be cached!)
                    "webviews/test/rannone.test.ts": 'import { test } from "bun:test";\ntest("rn", () => {});\n',
                    # Warning-emitting (must NOT be cached!)
                    "webviews/test/warn_emit.test.ts": 'import { test } from "bun:test";\ntest("w", () => {});\n',
                },
            )
            bin_dir = base / "bin"
            _make_fake_bun(bin_dir)
            srv = _FakePrismd(base / "prismd.sock")
            self.addCleanup(srv.close)

            # Cold run: only fs_reader should be recorded!
            calls1 = base / "calls1"
            r1 = self._run_runner(
                repo,
                bin_dir,
                calls1,
                {
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "FAKE_BUN_FLAKY": "1",
                    "FAKE_BUN_RANNONE": "1",
                    "FAKE_BUN_WARN": "1",
                },
            )
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertEqual(len(srv.put_calls), 1, f"only fs_reader should be cached, got {srv.put_calls}")

            # Warm run: fs_reader hits Tier 2; pr_scope_guard, flaky, rannone, warn_emit all re-run!
            calls2 = base / "calls2"
            r2 = self._run_runner(
                repo,
                bin_dir,
                calls2,
                {
                    "PRISM_DAEMON_SOCKET": str(srv.sock_path),
                    "FAKE_BUN_FLAKY": "1",
                    "FAKE_BUN_RANNONE": "1",
                    "FAKE_BUN_WARN": "1",
                },
            )
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            ran2 = set(calls2.read_text().splitlines())
            self.assertNotIn("test/fs_reader.test.ts", ran2)
            self.assertIn("test/pr_scope_guard.test.ts", ran2)
            self.assertIn("test/flaky.test.ts", ran2)
            self.assertIn("test/rannone.test.ts", ran2)
            self.assertIn("test/warn_emit.test.ts", ran2)

            # Editing an unrelated repo file invalidates Tier 2 (HEAD^{tree} changed)!
            _write_files(repo, {"docs/touch.md": "change\n"})
            _git(repo, "add", "-A")
            _git(repo, "commit", "-q", "-m", "touch docs")
            calls3 = base / "calls3"
            r3 = self._run_runner(repo, bin_dir, calls3, {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
            self.assertIn("test/fs_reader.test.ts", set(calls3.read_text().splitlines()))

            # Dirty webviews tree disables caching completely (fail-closed).
            (repo / "webviews" / "dirty.txt").write_text("dirty\n", encoding="utf-8")
            calls4 = base / "calls4"
            r4 = self._run_runner(repo, bin_dir, calls4, {"PRISM_DAEMON_SOCKET": str(srv.sock_path)})
            self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
            self.assertIn("test/fs_reader.test.ts", set(calls4.read_text().splitlines()))
            (repo / "webviews" / "dirty.txt").unlink()

            # Rule #0 (PRISM_DAEMON_SOCKET=""), CMUX_WEB_TEST_NO_PRISM_CACHE=1, CMUX_PRISMD_DISABLE=1 all bypass prismd.
            for opt_env in (
                {"PRISM_DAEMON_SOCKET": ""},
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_WEB_TEST_NO_PRISM_CACHE": "1"},
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PRISMD_DISABLE": "1"},
                {"PRISM_DAEMON_SOCKET": str(srv.sock_path), "CMUX_PRISM_DAEMON": "0"},
            ):
                calls_opt = base / f"calls_opt_{len(opt_env)}_{list(opt_env.values())[-1]}"
                ro = self._run_runner(repo, bin_dir, calls_opt, opt_env)
                self.assertEqual(ro.returncode, 0, ro.stdout + ro.stderr)
                self.assertIn("test/fs_reader.test.ts", set(calls_opt.read_text().splitlines()))

    def test_pure_batch_log_extraction_and_overlay_digest_and_fail_open(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            # 1. Pure batch multi-file extraction keeps strictly per-file (pass) lines.
            batch_log = base / "pure-batch-0001.log"
            batch_log.write_text(
                "./test/alpha.test.ts:\n"
                "(pass) alpha one [0.1ms]\n"
                "(pass) alpha two [0.2ms]\n"
                "./test/beta.test.ts:\n"
                "(pass) beta only [0.3ms]\n"
                "\n 3 pass\n 0 fail\nRan 3 tests across 2 files. [1.0ms]\n",
                encoding="utf-8",
            )
            alpha = wpc.extract_canonical_pass_log(batch_log, "test/alpha.test.ts")
            beta = wpc.extract_canonical_pass_log(batch_log, "test/beta.test.ts")
            self.assertIsNotNone(alpha)
            self.assertIsNotNone(beta)
            assert alpha is not None and beta is not None
            self.assertIn("(pass) alpha one", alpha)
            self.assertNotIn("beta", alpha)
            self.assertIn("Ran 2 tests across 1 file.", alpha)
            self.assertIn("(pass) beta only", beta)
            self.assertNotIn("alpha", beta)
            self.assertIn("Ran 1 test across 1 file.", beta)

            # 2. HTTP 500 from prismd fails open cleanly!
            repo = _make_committed_repo(
                base / "repo",
                {"webviews/test/ok.test.ts": 'import { test } from "bun:test";\ntest("ok", () => {});\n'},
            )
            bin_dir = base / "bin"
            _make_fake_bun(bin_dir)
            bad_srv = _FakePrismd(base / "bad.sock", fail_status=500)
            self.addCleanup(bad_srv.close)
            calls = base / "calls_bad"
            rb = self._run_runner(repo, bin_dir, calls, {"PRISM_DAEMON_SOCKET": str(bad_srv.sock_path)})
            self.assertEqual(rb.returncode, 0, rb.stdout + rb.stderr)
            self.assertEqual(calls.read_text().splitlines(), ["test/ok.test.ts"])

            # 3. Non-semver fake bun fails closed (never touches prismd).
            good_srv = _FakePrismd(base / "good.sock")
            self.addCleanup(good_srv.close)
            fake_bin = base / "fake_bin"
            _make_fake_bun(fake_bin, version="not-a-semver")
            calls_fake = base / "calls_fake"
            rf = self._run_runner(repo, fake_bin, calls_fake, {"PRISM_DAEMON_SOCKET": str(good_srv.sock_path)})
            self.assertEqual(rf.returncode, 0, rf.stdout + rf.stderr)
            self.assertEqual(len(good_srv.put_calls), 0)

            # 4a. Unrelated scripts/ci overlay churn preserves scoped prismd hit (0 bun calls!).
            calls_ov1 = base / "calls_ov1"
            self.assertEqual(self._run_runner(repo, bin_dir, calls_ov1, {"PRISM_DAEMON_SOCKET": str(good_srv.sock_path)}).returncode, 0)
            self.assertEqual(len(good_srv.put_calls), 1)
            (repo / "scripts" / "ci" / "overlay_marker.txt").write_text("overlay-v2\n", encoding="utf-8")
            calls_ov_unrel = base / "calls_ov_unrel"
            r_ov_unrel = self._run_runner(repo, bin_dir, calls_ov_unrel, {"PRISM_DAEMON_SOCKET": str(good_srv.sock_path)})
            self.assertEqual(r_ov_unrel.returncode, 0, r_ov_unrel.stdout + r_ov_unrel.stderr)
            self.assertFalse(calls_ov_unrel.exists(), "unrelated overlay churn must still hit prismd")
            self.assertEqual(len(good_srv.put_calls), 1)

            # 4b. Symlink anywhere under scripts/ci (even outside scope) fails closed.
            bad_link = repo / "scripts" / "ci" / "unrelated_link.txt"
            os.symlink(str(repo / "webviews" / "package.json"), str(bad_link))
            self.assertIsNone(wpc._repo_state(repo))
            bad_link.unlink()

            # 4c. ci-stable overlay edit of a scoped runner script invalidates cleanly and re-records.
            (repo / "scripts" / "ci" / "ensure-web-bundles.sh").write_text("#!/bin/sh\n# overlay-v2\n", encoding="utf-8")
            calls_ov2 = base / "calls_ov2"
            r_ov2 = self._run_runner(repo, bin_dir, calls_ov2, {"PRISM_DAEMON_SOCKET": str(good_srv.sock_path)})
            self.assertEqual(r_ov2.returncode, 0, r_ov2.stdout + r_ov2.stderr)
            self.assertEqual(calls_ov2.read_text().splitlines(), ["test/ok.test.ts"])
            self.assertEqual(len(good_srv.put_calls), 2)
            # Same overlay hits on second run!
            calls_ov3 = base / "calls_ov3"
            r_ov3 = self._run_runner(repo, bin_dir, calls_ov3, {"PRISM_DAEMON_SOCKET": str(good_srv.sock_path)})
            self.assertEqual(r_ov3.returncode, 0, r_ov3.stdout + r_ov3.stderr)
            self.assertFalse(calls_ov3.exists())


if __name__ == "__main__":
    unittest.main()
