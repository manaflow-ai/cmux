#!/usr/bin/env python3
"""Tests for fast_yaml/sitecustomize.py and run_python_test_lane.py PYTHONPATH wiring."""
from __future__ import annotations

import os
import contextlib
from unittest import mock
import threading
import socket
import json
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FAST_YAML_DIR = ROOT / "scripts/ci/fast_yaml"
RUNNER = ROOT / "scripts/ci/run_python_test_lane.py"


class FastYamlSitecustomizeTest(unittest.TestCase):
    def _run_py(self, code: str, *, extra_pythonpath: list[str], extra_env: dict[str, str] | None = None) -> str:
        env = os.environ.copy()
        env["PYTHONPATH"] = os.pathsep.join(extra_pythonpath)
        env.pop("CMUX_FAST_YAML", None)
        if extra_env:
            env.update(extra_env)
        proc = subprocess.run(
            [sys.executable, "-c", code],
            env=env,
            capture_output=True,
            text=True,
            check=True,
            timeout=30,
        )
        return proc.stdout.strip()

    def test_safe_load_and_safe_load_all_use_csafeloader_and_preserve_safeloader_subclass(self) -> None:
        out = self._run_py(
            """
import yaml
assert getattr(yaml, "_cmux_fast_yaml_installed", False) == hasattr(yaml, "CSafeLoader")
assert yaml.safe_load("a: [1, 2]\\nb: true\\n") == {"a": [1, 2], "b": True}
assert list(yaml.safe_load_all("a: 1\\n---\\nb: 2\\n")) == [{"a": 1}, {"b": 2}]
class Sub(yaml.SafeLoader):
    pass
assert yaml.load("k: v", Loader=Sub) == {"k": "v"}
assert yaml.load("on: true\\nn: 1\\n", Loader=yaml.BaseLoader) == {"on": "true", "n": "1"}
class BaseSub(yaml.BaseLoader):
    pass
assert yaml.load("on: true\\n", Loader=BaseSub) == {"on": "true"}
node = yaml.compose("k: v\\n", Loader=yaml.SafeLoader)
assert node is not None and node.start_mark.line == 0
node_default = yaml.compose("k: v\\n")
assert node_default is not None and node_default.start_mark.line == 0
tokens = list(yaml.scan("a: &x 1\\nb: *x\\n"))
assert any(isinstance(t, yaml.tokens.AliasToken) for t in tokens)
events = list(yaml.parse("k: hello\\n"))
assert any(isinstance(e, yaml.events.ScalarEvent) and e.value == "hello" for e in events)
print("OK")
""",
            extra_pythonpath=[str(FAST_YAML_DIR)],
        )
        self.assertEqual(out, "OK")

    def test_opt_out_env_leaves_yaml_untouched(self) -> None:
        out = self._run_py(
            """
import yaml
assert not getattr(yaml, "_cmux_fast_yaml_installed", False)
print("OPT_OUT_OK")
""",
            extra_pythonpath=[str(FAST_YAML_DIR)],
            extra_env={"CMUX_FAST_YAML": "0"},
        )
        self.assertEqual(out, "OPT_OUT_OK")

    def test_chains_to_shadowed_sitecustomize(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            shadow = td / "shadow"
            shadow.mkdir()
            marker = td / "chained.txt"
            (shadow / "sitecustomize.py").write_text(
                f"from pathlib import Path\nPath({str(marker)!r}).write_text('CHAINED')\n",
                encoding="utf-8",
            )
            out = self._run_py(
                "import yaml; print(getattr(yaml, '_cmux_fast_yaml_installed', False))",
                extra_pythonpath=[str(FAST_YAML_DIR), str(shadow)],
            )
            self.assertEqual(marker.read_text(encoding="utf-8"), "CHAINED")
            self.assertIn(out, ("True", "False"))

    def test_run_python_test_lane_wires_fast_yaml_into_child_env(self) -> None:
        text = RUNNER.read_text(encoding="utf-8")
        self.assertIn("FAST_YAML_DIR", text)
        self.assertIn("CMUX_FAST_YAML", text)



class _FakePrismdLaneServer:
    def __init__(self, sock_path: str) -> None:
        self._sock_path = sock_path
        self._stop = threading.Event()
        self.ac_store: dict[str, bytes] = {}
        self.put_headers: list[dict[str, str]] = []
        self.requests: list[tuple[str, str]] = []
        self._sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._sock.bind(sock_path)
        self._sock.listen(16)
        self._sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _read_request(self, conn):
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(4096)
            if not chunk:
                return None
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        lines = head.decode("utf-8", errors="replace").split("\r\n")
        parts = lines[0].split(" ")
        if len(parts) < 2:
            return None
        method, raw_path = parts[0], parts[1]
        headers: dict[str, str] = {}
        for ln in lines[1:]:
            if ":" in ln:
                k, v = ln.split(":", 1)
                headers[k.strip().lower()] = v.strip()
        content_len = int(headers.get("content-length", "0") or "0")
        while len(rest) < content_len:
            chunk = conn.recv(min(65536, content_len - len(rest)))
            if not chunk:
                break
            rest += chunk
        return method, raw_path, headers, rest[:content_len]

    def _serve(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                conn.settimeout(2.0)
                try:
                    parsed = self._read_request(conn)
                except OSError:
                    continue
                if parsed is None:
                    continue
                method, raw_path, headers, req_body = parsed
                path = raw_path.split("?", 1)[0]
                self.requests.append((method, path))
                if (method, path) == ("POST", "/v1/ac/has"):
                    req_json = json.loads(req_body.decode("utf-8"))
                    keys = req_json.get("keys") or []
                    present = [k for k in keys if f"/v1/ac/{k}" in self.ac_store]
                    missing = [k for k in keys if f"/v1/ac/{k}" not in self.ac_store]
                    body = json.dumps({"present": present, "missing": missing}).encode("utf-8")
                    status = "200 OK"
                elif path.startswith("/v1/ac/"):
                    if method == "PUT":
                        self.ac_store[path] = req_body
                        self.put_headers.append(headers)
                        body = b'{"ok":true}'
                        status = "201 Created"
                    elif method == "GET":
                        if path in self.ac_store:
                            body = self.ac_store[path]
                            status = "200 OK"
                        else:
                            body = b'{"error":"miss"}'
                            status = "404 Not Found"
                    else:
                        body = b'{"error":"method not allowed"}'
                        status = "405 Method Not Allowed"
                else:
                    body = b'{"error":"not found"}'
                    status = "404 Not Found"
                resp = (
                    f"HTTP/1.1 {status}\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n"
                ).encode("utf-8") + body
                try:
                    conn.sendall(resp)
                except OSError:
                    pass

    def close(self) -> None:
        self._stop.set()
        try:
            self._sock.close()
        except OSError:
            pass
        self._thread.join(timeout=2.0)
        try:
            os.unlink(self._sock_path)
        except OSError:
            pass


class PrismActionCacheTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_per_test_scoped_cross_commit_hit_fail_closed_and_opt_out(self) -> None:
        if not hasattr(socket, "AF_UNIX"):
            self.skipTest("AF_UNIX required")
        if str(ROOT / "scripts/ci") not in sys.path:
            sys.path.insert(0, str(ROOT / "scripts/ci"))
        import run_python_test_lane as lane  # noqa: PLC0415

        with tempfile.TemporaryDirectory(dir="/tmp") as tmp:
            root = Path(tmp)
            repo = root / "repo"
            (repo / "tests").mkdir(parents=True)
            (repo / "scripts").mkdir(parents=True)
            alpha_log = root / "alpha.log"
            beta_log = root / "beta.log"
            diff_log = root / "diff.log"
            fail_flag = root / "fail_beta.flag"

            (repo / ".gitignore").write_text("__pycache__/\n*.pyc\n", encoding="utf-8")
            (repo / "tests" / "fleet_test_host.py").write_text("def refuse_here():\n    return None\n", encoding="utf-8")
            (repo / "scripts" / "alpha_data.txt").write_text("alpha-v1\n", encoding="utf-8")
            (repo / "scripts" / "beta_data.txt").write_text("beta-v1\n", encoding="utf-8")
            (repo / "tests" / "test_alpha.py").write_text(
                "from pathlib import Path\n"
                "ROOT = Path(__file__).resolve().parents[1]\n"
                "assert (ROOT / 'scripts/alpha_data.txt').read_text().startswith('alpha')\n"
                f"with open({str(alpha_log)!r}, 'a') as f: f.write('1\\n')\n"
                "print('alpha ok')\n",
                encoding="utf-8",
            )
            (repo / "tests" / "test_beta.py").write_text(
                "import os, sys\n"
                "from pathlib import Path\n"
                "ROOT = Path(__file__).resolve().parents[1]\n"
                "assert (ROOT / 'scripts/beta_data.txt').read_text().startswith('beta')\n"
                f"with open({str(beta_log)!r}, 'a') as f: f.write('1\\n')\n"
                f"if os.path.exists({str(fail_flag)!r}): print('beta fail'); sys.exit(1)\n"
                "print('beta ok')\n",
                encoding="utf-8",
            )
            (repo / "tests" / "test_diff_sensitive.py").write_text(
                "import os\n"
                "_ = os.environ.get('CI_PATHS_FILE')\n"
                f"with open({str(diff_log)!r}, 'a') as f: f.write('1\\n')\n"
                "print('diff ok')\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(repo)], check=True, timeout=10)
            subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "."], check=True, timeout=10)
            subprocess.run(
                ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c1"],
                check=True,
                timeout=10,
            )

            entries = [
                {"lane": "linux-guard", "path": "tests/test_alpha.py", "requirements": [], "serial": False},
                {"lane": "linux-guard", "path": "tests/test_beta.py", "requirements": [], "serial": False},
                {"lane": "linux-guard", "path": "tests/test_diff_sensitive.py", "requirements": [], "serial": False},
            ]
            sock = os.path.join(tmp, "prismd.sock")
            srv = _FakePrismdLaneServer(sock)

            def invoke(extra_args=(), env_extra=None):
                buf = io.StringIO()
                env_patch = {"PRISM_DAEMON_SOCKET": sock, "CMUX_NOW_EPOCH": "1767225600"}
                if env_extra:
                    env_patch.update(env_extra)
                with (
                    mock.patch.dict(os.environ, env_patch, clear=False),
                    mock.patch.object(lane, "ROOT", repo),
                    mock.patch.object(lane, "load_tree", return_value=entries),
                    mock.patch.object(lane, "recorded_seconds", return_value={}),
                    contextlib.redirect_stdout(buf),
                ):
                    rc = lane.main(["--lane", "linux-guard", "--jobs", "2", *extra_args])
                return rc, buf.getvalue()

            try:
                # 1. Cold run executes all 3; caches ONLY the 2 pure tests (diff-sensitive fails closed!)
                rc1, out1 = invoke()
                self.assertEqual(rc1, 0, out1)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 1)
                self.assertEqual(len(beta_log.read_text().splitlines()), 1)
                self.assertEqual(len(diff_log.read_text().splitlines()), 1)
                self.assertEqual(len(srv.ac_store), 2)
                self.assertTrue(all(k.startswith("/v1/ac/ci-python-lane/") for k in srv.ac_store))
                self.assertTrue(all(h.get("x-prism-ttl-seconds") == "604800" for h in srv.put_headers))
                self.assertIn(("POST", "/v1/ac/has"), srv.requests)

                # 2. Warm run hits prismd for test_alpha + test_beta; diff-sensitive STILL re-runs!
                rc2, out2 = invoke()
                self.assertEqual(rc2, 0, out2)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 1)
                self.assertEqual(len(beta_log.read_text().splitlines()), 1)
                self.assertEqual(len(diff_log.read_text().splitlines()), 2)
                self.assertIn("run_python_test_lane: 2/3 tests cached (prismd)", out2)

                # 3. Cross-commit scoped hit: editing scripts/beta_data.txt invalidates ONLY test_beta, keeping test_alpha cached!
                (repo / "scripts" / "beta_data.txt").write_text("beta-v2\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "scripts/beta_data.txt"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c2-beta"],
                    check=True,
                    timeout=10,
                )
                rc3, out3 = invoke()
                self.assertEqual(rc3, 0, out3)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 1)
                self.assertEqual(len(beta_log.read_text().splitlines()), 2)
                self.assertEqual(len(diff_log.read_text().splitlines()), 3)
                self.assertIn("run_python_test_lane: 1/3 tests cached (prismd)", out3)

                # 4. Opt-outs (--no-prism-cache, CMUX_PRISMD_DISABLE=1, Rule #0 PRISM_DAEMON_SOCKET="", RECHECK_PATHS)
                for extra_args, env_override in (
                    (["--no-prism-cache"], {}),
                    ([], {"CMUX_PRISMD_DISABLE": "1"}),
                    ([], {"PRISM_DAEMON_SOCKET": ""}),
                    ([], {"CMUX_NEW_RED_ONLY_RECHECK_PATHS": "/tmp/recheck.txt"}),
                ):
                    rc_opt, out_opt = invoke(extra_args=extra_args, env_extra=env_override)
                    self.assertEqual(rc_opt, 0, out_opt)
                    self.assertNotIn("cached (prismd)", out_opt)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 5)

                # 5. Dirty tree fails closed (no cached hit)
                (repo / "scripts" / "alpha_data.txt").write_text("alpha-dirty\n", encoding="utf-8")
                rc_dirty, out_dirty = invoke()
                self.assertEqual(rc_dirty, 0, out_dirty)
                self.assertNotIn("cached (prismd)", out_dirty)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 6)
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "checkout", "--", "scripts/alpha_data.txt"], check=True, timeout=10)

                # 6. Failing test is NEVER cached while passing sibling IS cached
                (repo / "scripts" / "beta_data.txt").write_text("beta-v3\n", encoding="utf-8")
                subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "scripts/beta_data.txt"], check=True, timeout=10)
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "c3-fail"],
                    check=True,
                    timeout=10,
                )
                fail_flag.write_text("1\n", encoding="utf-8")
                rc_fail, _ = invoke()
                self.assertEqual(rc_fail, 1)
                fail_flag.unlink()
                rc_ok, out_ok = invoke()
                self.assertEqual(rc_ok, 0, out_ok)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 6)
                self.assertIn("run_python_test_lane: 1/3 tests cached (prismd)", out_ok)

                # 7. ci-stable overlay under scripts/ci/ and tests/:
                #    - Unrelated overlay file preserves warm hit for alpha & beta!
                #    - Overlaying tests/test_beta.py invalidates ONLY beta (alpha stays cached!) and caches the overlaid beta!
                (repo / "scripts" / "ci").mkdir(parents=True, exist_ok=True)
                (repo / "scripts" / "ci" / "unrelated_overlay.py").write_text("# ci-stable\n", encoding="utf-8")
                (repo / "tests" / "test_unrelated_overlay.py").write_text("# ci-stable\n", encoding="utf-8")
                rc_ov1, out_ov1 = invoke()
                self.assertEqual(rc_ov1, 0, out_ov1)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 6)
                self.assertIn("run_python_test_lane: 2/3 tests cached (prismd)", out_ov1)

                # Overlay tests/test_beta.py itself -> beta misses & runs overlaid bytes, alpha STILL hits!
                orig_beta = (repo / "tests" / "test_beta.py").read_text(encoding="utf-8")
                (repo / "tests" / "test_beta.py").write_text(orig_beta + "\n# overlaid\n", encoding="utf-8")
                rc_ov2, out_ov2 = invoke()
                self.assertEqual(rc_ov2, 0, out_ov2)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 6)
                self.assertIn("run_python_test_lane: 1/3 tests cached (prismd)", out_ov2)

                # Second run with the same overlaid tests/test_beta.py hits BOTH alpha & overlaid beta!
                rc_ov3, out_ov3 = invoke()
                self.assertEqual(rc_ov3, 0, out_ov3)
                self.assertEqual(len(alpha_log.read_text().splitlines()), 6)
                self.assertIn("run_python_test_lane: 2/3 tests cached (prismd)", out_ov3)
            finally:
                srv.close()

if __name__ == "__main__":
    unittest.main()
