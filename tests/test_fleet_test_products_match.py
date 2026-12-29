#!/usr/bin/env python3
"""A Mac runs only the test bundles of its own commit, package and toolchain, and waits for them on Linux.

The Linux pool builds a pull request head's tests once (hq build-fleet/cmd/controller/test_products_land.go) and packs
the bundles with the commit, the package's git tree and the toolchain. Anything else is refused and the Mac builds."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("fleet_test_products", ROOT / "scripts/ci/fleet-test-products.py")
ftp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ftp)

SHA, TREE, PACKAGE = "a" * 40, "c" * 40, "Packages/macOS/CmuxNext"
GOOD = {"version": 1, "sha": SHA, "package_path": PACKAGE, "package_tree": TREE, "toolchain_id": "swift-6.3.3+Xcode_26.6/abc"}


class Refusal(unittest.TestCase):
    def why(self, xcode="Xcode_26.6", tree=TREE, **change):
        return ftp.refusal({**GOOD, **change}, SHA, PACKAGE, tree, xcode)

    def test_this_commits_products_are_taken(self):
        self.assertEqual(self.why(), "")

    def test_another_commit_package_or_tree_is_refused(self):
        self.assertIn("not " + SHA, self.why(sha="b" * 40))
        self.assertIn("not " + PACKAGE, self.why(package_path="Packages/macOS/Other"))
        self.assertIn("package tree", self.why(package_tree="d" * 40))
        self.assertIn("package tree", self.why(package_tree=None))  # packed before the tree was recorded
        self.assertIn("package tree", self.why(tree=""))

    def test_another_xcode_is_refused_until_the_pair_is_proven(self):
        self.assertIn("built with", self.why(xcode="Xcode_27.2"))
        self.assertIn("built with", self.why(toolchain_id=""))
        self.assertIn("built with", self.why(xcode=""))
        kept = ftp.PROVEN_XCODES
        try:
            ftp.PROVEN_XCODES = frozenset({("Xcode_26.6", "Xcode_27.2")})
            self.assertEqual(self.why(xcode="Xcode_27.2"), "")
            self.assertIn("built with", self.why(xcode="Xcode_27.3"))
        finally:
            ftp.PROVEN_XCODES = kept


class WaitsOnLinux(unittest.TestCase):
    def route(self, *answers, products="fleet", xcode="Xcode_26.6", wait="30"):
        """The pull request route against a controller that gives these (state, expected_s) answers in turn: what it was
        asked, and the arguments the Mac was asked with. Xcode_26.6 is the pool's own, so that pair needs no proof."""
        asked = []

        class Controller(BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                if not self.path.startswith("/v1/compile-checks/v1/"):  # the controller's API has no other path for it
                    self.send_error(404)
                    return
                asked.append(self.path)
                state, expected = answers[min(len(asked), len(answers)) - 1]
                body = ('{"state": "%s", "job_id": "j", "expected_s": %d}' % (state, expected)).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        server = HTTPServer(("127.0.0.1", 0), Controller)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                client = Path(tmp, "client")
                client.write_text('#!/usr/bin/env bash\necho "called: $*"\necho "Swift suite results (Packages/macOS/CmuxNext):"\n'
                                  'printf "%-48s %-24s %6ss\\n" MenuTests passed 9\n')
                client.chmod(0o755)
                done = subprocess.run(["bash", "scripts/ci/cmux-next-steps/swift-test-fleet-wait.sh"], cwd=ROOT, env={
                    "PATH": os.environ["PATH"], "RUNNER_TEMP": tmp, "CMUX_CI_CLIENT": str(client), "REF": SHA, "PR_NUMBER": "7",
                    "CMUX_FLEET_CONTROLLER": f"http://127.0.0.1:{server.server_port}", "CMUX_SWIFT_TEST_PRODUCTS": products,
                    "XCODE_APP": f"/Applications/{xcode}.app", "CMUX_TEST_PRODUCTS_POLL_SECONDS": "0.05",
                    "CMUX_TEST_PRODUCTS_WAIT_SECONDS": wait, "SWIFT_SUITES_ONLY": "1", "SWIFT_PRIORITY_FILTER": "[./](MenuTests)[./]",
                    "GITHUB_OUTPUT": f"{tmp}/out", "GITHUB_STEP_SUMMARY": f"{tmp}/summary"}, capture_output=True, text=True, timeout=60)
                self.assertEqual((done.returncode, Path(tmp, "out").read_text().strip()), (0, "verdict=pass"), done.stdout + done.stderr)
                return asked, next(line for line in done.stdout.splitlines() if line.startswith("called: "))
        finally:
            server.shutdown()
            server.server_close()

    TAKES = "--env CMUX_SWIFT_TEST_PRODUCTS=fleet --env CMUX_PR_NUMBER=7 --env CMUX_TEST_PRODUCTS_WAIT_SECONDS=0"

    def test_it_waits_while_the_bundles_come_sooner_than_a_build(self):
        asked, called = self.route(("running", 500), ("queued", 120), ("pass", 0))
        self.assertEqual(len(asked), 3)
        self.assertIn("phase=test-products", asked[0])
        self.assertIn("pr=7", asked[0])
        self.assertIn(self.TAKES, called)

    def test_a_compile_that_ends_later_than_a_build_is_not_waited_for(self):
        for expected in (1380, 720, 0):  # just begun; as long as a build; a controller that names no time
            asked, called = self.route(("running", expected))
            self.assertEqual(len(asked), 1, expected)
            self.assertIn(self.TAKES, called)  # ready by the time a Mac is free: taken

    def test_the_wait_has_an_end(self):
        asked, called = self.route(("running", 500), wait="1")
        self.assertGreater(len(asked), 1)
        self.assertIn(self.TAKES, called)

    def test_an_unproven_xcode_asks_and_waits_for_nothing(self):
        asked, called = self.route(("running", 100), xcode="Xcode_27.2")
        self.assertEqual(asked, [])
        self.assertNotIn("CMUX_SWIFT_TEST_PRODUCTS", called)

    def test_without_bundles_the_mac_builds(self):
        for state in ("fail", "unavailable"):
            self.assertNotIn("CMUX_SWIFT_TEST_PRODUCTS", self.route((state, 0))[1])

    def test_switched_off_asks_nothing(self):
        asked, called = self.route(("pass", 0), products="")
        self.assertEqual(asked, [])
        self.assertNotIn("CMUX_SWIFT_TEST_PRODUCTS", called)

    def test_fetch_client_and_relocate_run_concurrently(self):
        import hashlib  # noqa: PLC0415
        import json  # noqa: PLC0415
        from unittest import mock  # noqa: PLC0415

        files = {"ci-client.py": b"a = 1\n", "helper.py": b"b = 2\n"}
        manifest = json.dumps({"files": {k: hashlib.sha256(v).hexdigest() for k, v in files.items()}}).encode()
        barrier = threading.Barrier(len(files), timeout=5)

        def _fake_request(url, timeout, **kw):
            if url.endswith("/v1/client/manifest"):
                return 200, manifest, {}
            barrier.wait()
            return 200, files[url.rsplit("/", 1)[1]], {}

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with mock.patch.object(ftp._HTTP_POOL, "request", side_effect=_fake_request):
                client = ftp.fetch_client("http://controller", root / "client")
            self.assertEqual(client, root / "client" / "ci-client.py")
            self.assertEqual((root / "client" / "helper.py").read_bytes(), b"b = 2\n")

            stage = root / "stage"
            stage.mkdir()
            old = b"/Users/build/src"
            new = b"/tmp/cmux-ftp-01"
            (stage / "plain.txt").write_bytes(b"hello " + old)
            (stage / "bin").write_bytes(b"\xcf\xfa\xed\xfe" + old)
            (stage / "untouched.txt").write_bytes(b"nope")
            edited, machos = ftp.relocate(stage, old, new)
            self.assertEqual(edited, 2)
            self.assertEqual(machos, [stage / "bin"])
            self.assertEqual((stage / "plain.txt").read_bytes(), b"hello " + new)
            self.assertEqual((stage / "bin").read_bytes(), b"\xcf\xfa\xed\xfe" + new)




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
        or _os.environ.get("CMUX_TEST_FLEET_TEST_PRODUCTS_MATCH_SERIAL") == "1"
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
