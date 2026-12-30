#!/usr/bin/env python3
"""Unit tests for R2 binary caching in cmux/scripts/ci/ensure-openssl-pq.sh.

Covers:
- Deterministic, ABI/glibc/OS/arch/version/config-flags isolated cache keys
- Valid .tar.gz and .tar.zst R2 restore + GITHUB_ENV export
- Rejection of SHA-256 mismatch, symlink/path-traversal/unexpected tar members, and metadata mismatch
- Clean fallback to source build on R2 404 or rejection
- --seed HEAD fast-skip when R2 already holds the key
- Fork, pull_request, pull_request_target, and non-base-branch upload refusal
"""
import hashlib
import http.server
import io
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import threading
import unittest
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

SCRIPT_DIR = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
ENSURE_PATH = os.path.join(SCRIPT_DIR, "ensure-openssl-pq.sh")


def _pinned_constants():
    with open(ENSURE_PATH, encoding="utf-8") as handle:
        text = handle.read()
    ver = re.search(r"\nOPENSSL_VERSION=([^\n]+)\n", text).group(1).strip()
    sha = re.search(r"\nOPENSSL_SHA256=([0-9a-f]{64})\n", text).group(1).strip()
    return ver, sha


def _make_fake_openssl_bytes(version: str, with_ml_dsa: bool = True) -> bytes:
    alg = (
        "  { 2.16.840.1.101.3.4.3.19, id-ml-dsa-87, ML-DSA-87, MLDSA87 } @ default"
        if with_ml_dsa
        else "  ED25519"
    )
    return (
        "#!/bin/sh\n"
        'if [ "$1" = "version" ]; then\n'
        f'  echo "OpenSSL {version} 6 Dec 2026 (Library: OpenSSL {version})"\n'
        "  exit 0\n"
        "fi\n"
        'if [ "$1" = "list" ]; then\n'
        f'  echo "{alg}"\n'
        "  exit 0\n"
        "fi\n"
        "exit 0\n"
    ).encode("utf-8")


def _build_bundle_targz(
    key: str,
    version: str,
    src_sha: str,
    bin_bytes: bytes | None = None,
    manifest_sha: str | None = None,
    meta_version: str | None = None,
    meta_key: str | None = None,
    extra_members=(),
) -> bytes:
    if bin_bytes is None:
        bin_bytes = _make_fake_openssl_bytes(version)
    if manifest_sha is None:
        manifest_sha = hashlib.sha256(bin_bytes).hexdigest()
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tf:
        def add_bytes(name: str, data: bytes, mode: int = 0o644):
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = mode
            tf.addfile(info, io.BytesIO(data))

        add_bytes("bin/openssl", bin_bytes, mode=0o755)
        add_bytes("manifest.sha256", f"{manifest_sha}  bin/openssl\n".encode("utf-8"))
        meta = (
            f"OPENSSL_VERSION={meta_version or version}\n"
            f"OPENSSL_SHA256={src_sha}\n"
            f"CACHE_KEY={meta_key or key}\n"
        ).encode("utf-8")
        add_bytes("metadata.txt", meta)
        for info, payload in extra_members:
            tf.addfile(info, io.BytesIO(payload) if payload is not None else None)
    return buf.getvalue()


class EnsureOpensslPqCacheKeyTest(unittest.TestCase):
    def _key(self, **overrides: str) -> str:
        env = {**os.environ, **overrides}
        res = subprocess.run(
            ["bash", ENSURE_PATH, "--cache-key"],
            env=env,
            capture_output=True,
            text=True,
            check=True,
        )
        return res.stdout.strip()

    def test_cache_key_format_and_abi_isolation(self):
        ver, sha = _pinned_constants()
        u24 = self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="x86_64", CMUX_OPENSSL_ABI="glibc-2.39")
        u22 = self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="x86_64", CMUX_OPENSSL_ABI="glibc-2.35")
        deb12 = self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="x86_64", CMUX_OPENSSL_ABI="glibc-2.36")
        musl = self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="x86_64", CMUX_OPENSSL_ABI="musl-1.2.5")
        arm = self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="arm64", CMUX_OPENSSL_ABI="glibc-2.39")
        mac = self._key(CMUX_OPENSSL_OS="Darwin", CMUX_OPENSSL_ARCH="arm64", CMUX_OPENSSL_ABI="macos-26")
        alt_cfg = self._key(
            CMUX_OPENSSL_OS="Linux",
            CMUX_OPENSSL_ARCH="x86_64",
            CMUX_OPENSSL_ABI="glibc-2.39",
            CMUX_OPENSSL_CONFIGURE_FLAGS="--libdir=lib no-shared no-tests no-docs no-asm",
        )
        keys = [u24, u22, deb12, musl, arm, mac, alt_cfg]
        self.assertEqual(len(set(keys)), len(keys), f"collision among keys: {keys}")
        for k in keys:
            self.assertRegex(k, r"^[A-Za-z0-9._-]+$")
            self.assertIn(ver, k)
            self.assertIn(sha[:16], k)
        self.assertIn("-linux-aarch64-glibc-2.39-", arm)
        self.assertEqual(
            u24,
            self._key(CMUX_OPENSSL_OS="Linux", CMUX_OPENSSL_ARCH="x86_64", CMUX_OPENSSL_ABI="glibc-2.39"),
            "cache key must be deterministic",
        )


class EnsureOpensslPqR2CacheTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="ensure-openssl-pq-test-")
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.version, self.src_sha = _pinned_constants()
        self.objects: dict[str, bytes] = {}
        self.requests: list[tuple[str, str]] = []
        test_case = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_HEAD(self):
                test_case.requests.append(("HEAD", self.path))
                if self.path in test_case.objects:
                    self.send_response(200)
                    self.send_header("Content-Length", str(len(test_case.objects[self.path])))
                    self.end_headers()
                else:
                    self.send_response(404)
                    self.end_headers()

            def do_GET(self):
                test_case.requests.append(("GET", self.path))
                data = test_case.objects.get(self.path)
                if data is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, fmt, *args):
                return

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_port
        self.thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
        self.thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)

        self.ns = "Linux-X64"
        self.base_env = {
            **os.environ,
            "CMUX_OPENSSL_SKIP_SYSTEM": "1",
            "CMUX_OPENSSL_OS": "Linux",
            "CMUX_OPENSSL_ARCH": "x86_64",
            "CMUX_OPENSSL_ABI": "glibc-2.39",
            "CI_CACHE_R2_NAMESPACE": self.ns,
            "CMUX_OPENSSL_R2_URL": f"http://127.0.0.1:{self.port}",
            "CMUX_LAN_CACHE_SOCKET": os.path.join(self.tmp, "no-lan.sock"),
            "RUNNER_TEMP": self.tmp,
            "CMUX_OPENSSL_CACHE": os.path.join(self.tmp, "cache"),
        }
        self.base_env.pop("CMUX_OPENSSL", None)
        self.base_env.pop("GITHUB_ENV", None)
        self.key = subprocess.run(
            ["bash", ENSURE_PATH, "--cache-key"],
            env=self.base_env,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
        self.obj_prefix = f"/v1/{self.ns}/objects/{self.key}"

    def _with_failing_source_curl(self, env: dict[str, str]) -> dict[str, str]:
        """Wrap curl so loopback R2 URLs work while upstream github.com source download fails fast."""
        real_curl = shutil.which("curl")
        fake_bin = os.path.join(self.tmp, "fake-bin")
        os.makedirs(fake_bin, exist_ok=True)
        wrapper = os.path.join(fake_bin, "curl")
        with open(wrapper, "w", encoding="utf-8") as fh:
            fh.write(
                "#!/bin/sh\n"
                'for arg in "$@"; do\n'
                '  case "$arg" in\n'
                '    *github.com*) echo "FALLBACK_SOURCE_DOWNLOAD_ATTEMPTED" >&2; exit 22 ;;\n'
                "  esac\n"
                "done\n"
                f'exec "{real_curl}" "$@"\n'
            )
        os.chmod(wrapper, 0o755)
        out = dict(env)
        out["PATH"] = f"{fake_bin}:{env.get('PATH', '')}"
        return out

    def test_r2_restore_valid_targz_and_writes_github_env(self):
        self.objects[f"{self.obj_prefix}.tar.gz"] = _build_bundle_targz(
            self.key, self.version, self.src_sha
        )
        gh_env = os.path.join(self.tmp, "github_env")
        env = self._with_failing_source_curl({**self.base_env, "GITHUB_ENV": gh_env})
        res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("restored", res.stdout)
        expected_bin = os.path.realpath(os.path.join(self.tmp, "cache", "bin", "openssl"))
        self.assertTrue(os.path.isfile(expected_bin))
        with open(gh_env, encoding="utf-8") as handle:
            self.assertIn(f"CMUX_OPENSSL={expected_bin}", handle.read())

    def test_r2_restore_valid_tarzst(self):
        zstd = shutil.which("zstd")
        if not zstd:
            self.skipTest("zstd not installed")
        bin_bytes = _make_fake_openssl_bytes(self.version)
        manifest_sha = hashlib.sha256(bin_bytes).hexdigest()
        tar_buf = io.BytesIO()
        with tarfile.open(fileobj=tar_buf, mode="w:") as tf:
            for name, data, mode in (
                ("bin/openssl", bin_bytes, 0o755),
                ("manifest.sha256", f"{manifest_sha}  bin/openssl\n".encode("utf-8"), 0o644),
                (
                    "metadata.txt",
                    (
                        f"OPENSSL_VERSION={self.version}\n"
                        f"OPENSSL_SHA256={self.src_sha}\n"
                        f"CACHE_KEY={self.key}\n"
                    ).encode("utf-8"),
                    0o644,
                ),
            ):
                info = tarfile.TarInfo(name=name)
                info.size = len(data)
                info.mode = mode
                tf.addfile(info, io.BytesIO(data))
        zst_bytes = subprocess.run(
            [zstd, "-q", "-c"], input=tar_buf.getvalue(), capture_output=True, check=True
        ).stdout
        self.objects[f"{self.obj_prefix}.tar.zst"] = zst_bytes
        env = self._with_failing_source_curl(self.base_env)
        res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn(".tar.zst from R2", res.stdout)

    def test_r2_rejects_sha256_mismatch_and_falls_back(self):
        self.objects[f"{self.obj_prefix}.tar.gz"] = _build_bundle_targz(
            self.key, self.version, self.src_sha, manifest_sha="0" * 64
        )
        env = self._with_failing_source_curl(self.base_env)
        res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("sha256 mismatch", res.stderr)
        self.assertIn("FALLBACK_SOURCE_DOWNLOAD_ATTEMPTED", res.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.tmp, "cache", "bin", "openssl")))

    def test_r2_rejects_symlink_traversal_and_unexpected_members(self):
        sym = tarfile.TarInfo(name="bin/openssl")
        sym.type = tarfile.SYMTYPE
        sym.linkname = "/etc/passwd"
        sym_buf = io.BytesIO()
        with tarfile.open(fileobj=sym_buf, mode="w:gz") as tf:
            tf.addfile(sym)

        trav = tarfile.TarInfo(name="../escape.txt")
        trav.size = 4
        trav_archive = _build_bundle_targz(
            self.key, self.version, self.src_sha, extra_members=[(trav, b"evil")]
        )

        extra = tarfile.TarInfo(name="bin/extra.sh")
        extra.size = 4
        extra_archive = _build_bundle_targz(
            self.key, self.version, self.src_sha, extra_members=[(extra, b"evil")]
        )

        for label, archive_bytes, expected_err in (
            ("symlink", sym_buf.getvalue(), "disallowed tar member type"),
            ("traversal", trav_archive, "path traversal"),
            ("unexpected", extra_archive, "unexpected member"),
        ):
            with self.subTest(case=label):
                cache_dir = os.path.join(self.tmp, f"cache-{label}")
                self.objects[f"{self.obj_prefix}.tar.gz"] = archive_bytes
                env = self._with_failing_source_curl({**self.base_env, "CMUX_OPENSSL_CACHE": cache_dir})
                res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
                self.assertNotEqual(res.returncode, 0)
                self.assertIn(expected_err, res.stderr)
                self.assertIn("FALLBACK_SOURCE_DOWNLOAD_ATTEMPTED", res.stderr)
                self.assertFalse(os.path.exists(os.path.join(cache_dir, "bin", "openssl")))

    def test_r2_rejects_metadata_mismatch_and_falls_back(self):
        self.objects[f"{self.obj_prefix}.tar.gz"] = _build_bundle_targz(
            self.key, self.version, self.src_sha, meta_key="openssl-pq-wrong-key"
        )
        env = self._with_failing_source_curl(self.base_env)
        res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("metadata key mismatch", res.stderr)
        self.assertIn("FALLBACK_SOURCE_DOWNLOAD_ATTEMPTED", res.stderr)

    def test_r2_404_falls_back_cleanly_to_source_build(self):
        env = self._with_failing_source_curl(self.base_env)
        res = subprocess.run(["bash", ENSURE_PATH], env=env, capture_output=True, text=True)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("FALLBACK_SOURCE_DOWNLOAD_ATTEMPTED", res.stderr)

    def test_seed_skips_when_r2_already_holds_key(self):
        self.objects[f"{self.obj_prefix}.tar.gz"] = b"already-present"
        env = {
            **self.base_env,
            "AWS_ACCESS_KEY_ID": "test-key",
            "AWS_SECRET_ACCESS_KEY": "test-secret",
            "CI_CACHE_R2_ENDPOINT": f"http://127.0.0.1:{self.port}",
            "CI_CACHE_R2_BUCKET": "cmux-ci-cache-next",
            "GITHUB_ACTIONS": "true",
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_REF": "refs/heads/feat-cmux-next",
        }
        res = subprocess.run(["bash", ENSURE_PATH, "--seed"], env=env, capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
        self.assertIn("already holds", res.stdout)
        self.assertTrue(any(m == "HEAD" for m, _ in self.requests))

    def test_seed_refuses_untrusted_pr_fork_or_non_base_ref(self):
        base = {
            **self.base_env,
            "AWS_ACCESS_KEY_ID": "test-key",
            "AWS_SECRET_ACCESS_KEY": "test-secret",
            "CI_CACHE_R2_ENDPOINT": f"http://127.0.0.1:{self.port}",
            "CI_CACHE_R2_BUCKET": "cmux-ci-cache-next",
            "GITHUB_ACTIONS": "true",
            "GITHUB_EVENT_NAME": "push",
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_REF": "refs/heads/feat-cmux-next",
        }
        for label, bad in (
            ("pull_request", {"GITHUB_EVENT_NAME": "pull_request"}),
            ("pull_request_target", {"GITHUB_EVENT_NAME": "pull_request_target"}),
            ("fork_repo", {"GITHUB_REPOSITORY": "attacker/cmux"}),
            ("feature_ref", {"GITHUB_REF": "refs/heads/perf/feature"}),
        ):
            with self.subTest(case=label):
                res = subprocess.run(
                    ["bash", ENSURE_PATH, "--seed"],
                    env={**base, **bad},
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode, 2)
                self.assertIn("trusted branch", res.stderr)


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
        or _os.environ.get("CMUX_TEST_ENSURE_OPENSSL_PQ_R2_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 2:
        return
    started = _time.monotonic()
    setup_classes = []
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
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
