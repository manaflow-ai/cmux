#!/usr/bin/env python3
"""scripts/ci/kit_sim_fleet.sh, run as a workflow step runs it (bash -e) against a fake gh and a fake fleet client:
the kit job takes the build fleet's simulator test build only when its artifact is there, and falls back to the Mac
on a missing artifact, a failed job, a repeated API failure and the time bound; the pool run reads a failed exit
and a failed test as a verdict instead of ending the step (review of cmux#59111)."""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import http.server
import io
import os
import re
import shutil
import socket
import sys
import threading
import subprocess
import tarfile
import tempfile
import textwrap
import unittest
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/kit_sim_fleet.sh"
_TEST_TARGET_RE = re.compile(r'\.testTarget\(\s*name:\s*"([A-Za-z0-9_]+)"')


def _usable_cpus() -> int:
    ci_dir = str(ROOT / "scripts" / "ci")
    if ci_dir not in sys.path:
        sys.path.insert(0, ci_dir)
    try:
        import ci_process_tree  # by name: one module object per file (tests/test_script_module_loads.py)
        return ci_process_tree.usable_cpus()
    except (ImportError, AttributeError):
        return os.cpu_count() or 4

FAKE_GH = textwrap.dedent("""\
    #!/usr/bin/env python3
    # Fake `gh api URL --jq E`: answers from $FAKE/<kind> lines, one per call (the last repeats); FAIL fails the call.
    import os, sys
    from pathlib import Path
    url = sys.argv[2]
    kind = "artifacts" if "/artifacts?" in url else "jobs"
    root = Path(os.environ["FAKE"])
    count = root / f"{kind}.n"
    n = int(count.read_text()) if count.exists() else 0
    count.write_text(str(n + 1))
    lines = (root / kind).read_text().splitlines()
    answer = lines[min(n, len(lines) - 1)]
    if answer == "FAIL":
        sys.exit(1)
    print(answer)
""")

FAKE_CLIENT = textwrap.dedent("""\
    # Fake ci-client.py: `run` writes its args to $FAKE/run.args, prints its step and exits $FAKE_RC; `artifact STEP OUT` writes $FAKE_RESULT to OUT.
    import os, shutil, sys
    if sys.argv[1] == "run":
        with open(os.path.join(os.environ["FAKE"], "run.args"), "w") as f:
            f.write("\\n".join(sys.argv[2:]))
        print("submitted step 0123456789abcdef01234567")
        sys.exit(int(os.environ["FAKE_RC"]))
    if sys.argv[1] == "artifact":
        result = os.environ.get("FAKE_RESULT", "")
        if not result:
            sys.exit(1)
        shutil.copy(result, sys.argv[-1])
    if sys.argv[1] == "log":
        with open(os.path.join(os.environ["FAKE"], "log.n"), "a") as f:
            f.write(".")
        print(os.environ.get("FAKE_LOG", ""))
""")

FAKE_PUBLIC = textwrap.dedent("""\
    # Fake ios_sim_public.py: FAKE_PUBLIC unset is a route that does not answer; "true"/"false" is its simsdk.
    # `run` writes its args to $FAKE/public.args, prints its step, writes $FAKE_RESULT to --out and exits $FAKE_RC.
    import os, shutil, sys
    answer = os.environ.get("FAKE_PUBLIC", "")
    if not answer:
        print("ios_sim_public: 0: no OIDC token", file=sys.stderr)
        sys.exit(1)
    if sys.argv[1] == "probe":
        print(answer)
        sys.exit(0)
    if sys.argv[1] == "run":
        with open(os.path.join(os.environ["FAKE"], "public.args"), "w") as f:
            f.write("\\n".join(sys.argv[2:]))
        print("step 0123456789abcdef01234567 submitted by OIDC")
        if os.environ.get("FAKE_RESULT"):
            shutil.copy(os.environ["FAKE_RESULT"], sys.argv[sys.argv.index("--out") + 1])
        sys.exit(int(os.environ.get("FAKE_RC", "0")))
""")


class Fake:
    def __init__(self, base_dir: Path | None = None):
        if base_dir is None:
            self.tmp = tempfile.TemporaryDirectory()
            self.dir = Path(self.tmp.name)
        else:
            self.tmp = None
            self.dir = base_dir
            self.dir.mkdir(parents=True, exist_ok=True)
        (self.dir / "bin").mkdir(exist_ok=True)
        gh = self.dir / "bin/gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        (self.dir / "ci-client.py").write_text(FAKE_CLIENT)
        (self.dir / "ios_sim_public.py").write_text(FAKE_PUBLIC)
        self.output = self.dir / "output"
        self.output.write_text("")

    def run(self, command, **env):
        full = {**os.environ, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}", "FAKE": str(self.dir),
                "GITHUB_OUTPUT": str(self.output), "GITHUB_STEP_SUMMARY": str(self.dir / "summary"),
                "RUNNER_TEMP": str(self.dir / "temp"), "RETRY_SLEEP": "0", "POLL": "0",
                "RUN": "repos/o/r/actions/runs/1", "ATTEMPT": "1", "JOB": "kit fleet build",
                "ARTIFACT": "kit-sim-fleet-products-1-1", "SIM_PUBLIC": str(self.dir / "ios_sim_public.py"),
                "PYTHONDONTWRITEBYTECODE": "1",
                **env}
        full.pop("ACTIONS_ID_TOKEN_REQUEST_URL", None)
        done = subprocess.run(["bash", "-e", str(SCRIPT), command], env=full, capture_output=True, text=True,
                              timeout=60, stdin=subprocess.DEVNULL)
        outputs = dict(line.split("=", 1) for line in self.output.read_text().splitlines() if "=" in line)
        return done, outputs

    def answers(self, kind, *lines):
        (self.dir / kind).write_text("\n".join(lines) + "\n")

    def result(self, cases):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            for name, body in (("summary.txt", "summary\n"),
                               ("junit.xml", "".join(f'<testcase name="t{i}"/>\n' for i in range(cases)))):
                data = body.encode()
                info = tarfile.TarInfo(name)
                info.size = len(data)
                tar.addfile(info, io.BytesIO(data))
        path = self.dir / "result.tgz"
        path.write_bytes(buf.getvalue())
        return str(path)


_PREWARMED_BASE: Path | None = None
_PREWARMED: dict | None = None


def _start_http(handler_cls):
    server = http.server.HTTPServer(("127.0.0.1", 0), handler_cls)
    thread = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    thread.start()

    def stop():
        server.shutdown()
        thread.join()
        server.server_close()

    return f"http://127.0.0.1:{server.server_port}", stop


def _make_caps_handler(body: bytes, code: int = 200):
    class Caps(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(code if self.path == "/v1/capabilities" else 404)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass
    return Caps


def _make_manifest_handler():
    class Manifest(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            code = 200 if self.path == "/v1/client/manifest" else 404
            self.send_response(code)
            self.end_headers()
            self.wfile.write(b'{"files": {}}')

        def log_message(self, *args):
            pass
    return Manifest


def _ensure_prewarmed() -> dict:
    global _PREWARMED_BASE, _PREWARMED
    if _PREWARMED is not None:
        return _PREWARMED
    base_dir = Path(tempfile.mkdtemp(prefix="kit-sim-fleet-"))
    _PREWARMED_BASE = base_dir
    unittest.addModuleCleanup(shutil.rmtree, base_dir, True)

    # Pre-write every Fake executable stub (bin/gh, ci-client.py, ios_sim_public.py, fixtures) on the main thread.
    def make_fake(name: str) -> Fake:
        return Fake(base_dir / name)

    stops: list = []
    manifest_url, stop_m = _start_http(_make_manifest_handler())
    stops.append(stop_m)
    caps_false_url, s1 = _start_http(_make_caps_handler(b'{"ci_steps": true, "simsdk": false}'))
    caps_true_url, s2 = _start_http(_make_caps_handler(b'{"ci_steps": true, "simsdk": true}'))
    caps_old_url, s3 = _start_http(_make_caps_handler(b'{"ci_steps": true}'))
    caps_html_url, s4 = _start_http(_make_caps_handler(b"<html>"))
    caps_503_url, s5 = _start_http(_make_caps_handler(b'{"simsdk": false}', code=503))
    stops.extend((s1, s2, s3, s4, s5))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        closed_port = sock.getsockname()[1]

    package = ROOT / "cmux-next-ios/CmuxMobileKit/Package.swift"
    pkg_text = package.read_text().split("\n#if os(Linux)", 1)[0]
    all_bundles = "".join(f"{name}\n" for name in _TEST_TARGET_RE.findall(pkg_text))

    jobs: list[tuple[str, Fake, str, dict]] = []

    def add_wait(name: str, artifacts, job_ans, **env):
        f = make_fake(name)
        f.answers("artifacts", *artifacts)
        f.answers("jobs", *job_ans)
        jobs.append((name, f, "wait", env))

    def add_pool(name: str, rc: int, cases: int | None, **env):
        f = make_fake(name)
        res = f.result(cases) if cases is not None else ""
        jobs.append((name, f, "pool", dict(
            CI_CLIENT=str(f.dir / "ci-client.py"), FAKE_RC=str(rc), FAKE_RESULT=res,
            KIT_SIM_LOG_PAUSE="0", HEAD_SHA="a" * 40, PRODUCTS="1/kit-sim-fleet-products-1-1", **env,
        )))

    # Longest case first (3 s bound) so it overlaps with every fast case.
    add_wait("wait_queued_bound", ("",), ("queued",), BOUND="3", POLL="1")
    add_wait("wait_hit", ("", "", "42"), ("queued", "in_progress"))
    add_wait("wait_ended_fallback", ("",), ("failure",))
    add_wait("wait_listed_as_ended", ("", "7"), ("success",))
    add_wait("wait_one_retry", ("FAIL", "9"), ("in_progress",))
    add_wait("wait_two_fail", ("FAIL",), ("in_progress",))

    add_pool("pool_shadow", 0, 3, CMUX_IOS_SIM_LINUX="shadow")
    f_on = make_fake("pool_on")
    stays_on = f_on.dir / "stays.txt"
    stays_on.write_text("CmuxMobileAuthTests\n")
    jobs.append(("pool_on", f_on, "pool", dict(
        CI_CLIENT=str(f_on.dir / "ci-client.py"), FAKE_RC="0", FAKE_RESULT=f_on.result(3),
        KIT_SIM_LOG_PAUSE="0", HEAD_SHA="a" * 40, PRODUCTS="1/kit-sim-fleet-products-1-1",
        CMUX_IOS_SIM_LINUX="on", CMUX_IOS_SIM_MAC_BUNDLES=str(stays_on),
    )))
    f_all = make_fake("pool_all_mac")
    stays_all = f_all.dir / "stays.txt"
    stays_all.write_text(all_bundles)
    jobs.append(("pool_all_mac", f_all, "pool", dict(
        CI_CLIENT=str(f_all.dir / "ci-client.py"), FAKE_RC="0", FAKE_RESULT=f_all.result(3),
        KIT_SIM_LOG_PAUSE="0", HEAD_SHA="a" * 40, PRODUCTS="1/kit-sim-fleet-products-1-1",
        CMUX_IOS_SIM_LINUX="on", CMUX_IOS_SIM_MAC_BUNDLES=str(stays_all),
    )))
    add_pool("pool_passed", 0, 3)
    add_pool("pool_failed_tests", 1, 5)
    add_pool("pool_no_result", 2, None)
    spilled_log = ("2026-11-29T01:35:53.9181806Z suite kit: exit 1, pool up 1 s, total 995 s, "
                   "passed 3275, failed 29, skipped 0\n")
    add_pool("pool_spilled", 1, None, FAKE_LOG=spilled_log)
    add_pool("pool_passed_no_log", 0, 3, FAKE_LOG="suite kit: exit 1, passed 9, failed 9")

    f_oidc = make_fake("pool_oidc")
    jobs.append(("pool_oidc", f_oidc, "pool", dict(
        REACH="public", FAKE_PUBLIC="true", FAKE_RC="1", FAKE_RESULT=f_oidc.result(4),
        PRODUCTS="1/kit-sim-fleet-products-1-1", RUNNER_NAME="cmux-runner-pool-s1a-0001-1",
    )))
    f_fall = make_fake("pool_fallback_public")
    jobs.append(("pool_fallback_public", f_fall, "pool", dict(
        CONTROLLER="", FAKE_PUBLIC="true", FAKE_RC="0", FAKE_RESULT=f_fall.result(2), PRODUCTS="1/p",
    )))
    jobs.append(("pool_neither", make_fake("pool_neither"), "pool", dict(REACH="public", PRODUCTS="1/p")))

    jobs.append(("reach_yes", make_fake("reach_yes"), "reach", dict(CONTROLLER=manifest_url)))
    jobs.append(("reach_no_route", make_fake("reach_no_route"), "reach", dict(
        CONTROLLER=f"http://127.0.0.1:{closed_port}", REACH_TIMEOUT="1", RUNNER_NAME="cmux-runner-pool-s1a-0001-1",
    )))
    jobs.append(("reach_public", make_fake("reach_public"), "reach", dict(
        CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="true",
        RUNNER_NAME="cmux-runner-pool-s1a-0001-1",
    )))
    jobs.append(("reach_empty", make_fake("reach_empty"), "reach", dict(CONTROLLER="")))

    jobs.append(("supply_false", make_fake("supply_false"), "supply", dict(CONTROLLER=caps_false_url)))
    jobs.append(("supply_true", make_fake("supply_true"), "supply", dict(CONTROLLER=caps_true_url)))
    for key, ctrl in (
        ("supply_open_old", caps_old_url),
        ("supply_open_html", caps_html_url),
        ("supply_open_503", caps_503_url),
        ("supply_open_closed", f"http://127.0.0.1:{closed_port}"),
        ("supply_open_empty", ""),
    ):
        jobs.append((key, make_fake(key), "supply", dict(CONTROLLER=ctrl, REACH_TIMEOUT="1")))
    jobs.append(("supply_pub_false", make_fake("supply_pub_false"), "supply", dict(
        CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="false",
    )))
    jobs.append(("supply_pub_true", make_fake("supply_pub_true"), "supply", dict(
        CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="true",
    )))

    def exec_job(item):
        name, fake, command, env = item
        done, out = fake.run(command, **env)
        return name, (fake, done, out)

    try:
        workers = min(4, max(2, _usable_cpus()))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            _PREWARMED = dict(pool.map(exec_job, jobs))
    finally:
        for stop in stops:
            stop()
    return _PREWARMED


class Wait(unittest.TestCase):
    def test_the_artifact_is_a_hit_by_its_own_name(self):
        _, done, out = _ensure_prewarmed()["wait_hit"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"hit": "true", "products": "kit-sim-fleet-products-1-1"})

    def test_a_job_that_ended_without_the_artifact_falls_back(self):
        fake, done, out = _ensure_prewarmed()["wait_ended_fallback"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("Mac fallback", done.stdout)
        # It looked once more after the job ended, for an upload listed in between.
        self.assertEqual((fake.dir / "artifacts.n").read_text(), "2")

    def test_an_artifact_listed_as_the_job_ended_is_still_a_hit(self):
        _, done, out = _ensure_prewarmed()["wait_listed_as_ended"]
        self.assertEqual(out.get("hit"), "true", done.stdout)

    def test_a_queued_job_is_waited_on_until_the_bound(self):
        # bash's SECONDS is whole seconds and can tick just after the start, so a bound of 1 s could end after one
        # read (a flake, 1 run in 3). A bound of 3 s is at least 2 real seconds: a second read always comes first.
        fake, done, out = _ensure_prewarmed()["wait_queued_bound"]
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("none within 3 s", done.stdout)
        self.assertGreaterEqual(int((fake.dir / "jobs.n").read_text()), 2)

    def test_one_failed_read_is_retried(self):
        _, done, out = _ensure_prewarmed()["wait_one_retry"]
        self.assertEqual(out.get("hit"), "true", done.stdout)

    def test_two_failed_reads_fall_back(self):
        _, done, out = _ensure_prewarmed()["wait_two_fail"]
        self.assertEqual(done.returncode, 0)
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("failed twice", done.stdout)


class Pool(unittest.TestCase):
    @staticmethod
    def skips_of(fake: Fake):
        args = (fake.dir / "run.args").read_text().splitlines()
        return [args[i + 1][len("skip="):] for i, a in enumerate(args) if a == "--arg" and args[i + 1].startswith("skip=")]

    def test_shadow_skips_only_the_bundles_skipped_everywhere(self):
        fake, done, _ = _ensure_prewarmed()["pool_shadow"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.skips_of(fake), ["CmuxMobileInstantPerfTests", "CmuxMobileDesignCoreTests",
                                               "CmuxMobileRealtimeTests", "CmuxMobileTransportTests"])

    def test_on_skips_the_bundles_that_stay_on_the_mac(self):
        fake, done, out = _ensure_prewarmed()["pool_on"]
        self.assertEqual((done.returncode, out["verdict"]), (0, "pass"), done.stderr)
        self.assertEqual(self.skips_of(fake)[-1], "CmuxMobileAuthTests")

    def test_on_with_every_bundle_on_the_mac_submits_nothing(self):
        # Every bundle of the real kit listed, not scripts/ci/ios-sim-mac-bundles.txt: that list shrinks as bundles
        # pass their shadow streak, and a kit test target added without a list entry made this read "pass".
        fake, done, out = _ensure_prewarmed()["pool_all_mac"]
        self.assertEqual((done.returncode, out["verdict"]), (0, "none"), done.stderr)
        self.assertFalse((fake.dir / "run.args").exists())
        self.assertIn("stays on the Mac", (fake.dir / "summary").read_text())

    def test_passed(self):
        _, done, out = _ensure_prewarmed()["pool_passed"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("pass", "3"))

    def test_failed_tests_are_a_verdict_not_an_ended_step(self):
        _, done, out = _ensure_prewarmed()["pool_failed_tests"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "5"))
        self.assertIn("seconds", out)

    def test_no_result_is_no_verdict_with_zero_cases(self):
        fake, done, out = _ensure_prewarmed()["pool_no_result"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("none", "0"))
        self.assertIn("exit 2, 0 test cases", (fake.dir / "summary").read_text())
        self.assertEqual((fake.dir / "log.n").read_text(), "....")

    def test_a_failed_spilled_step_reads_its_verdict_from_its_whole_log(self):
        # Step d8a01cf883c5e8a1f6f047ed (kit run 46208133402): the overflow run uploads no artifact for a failed
        # step, so 3275 passed and 29 failed came back as "0 test cases" and no verdict.
        _, done, out = _ensure_prewarmed()["pool_spilled"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "3304"))
        self.assertIn("passed 3275, failed 29", done.stdout)

    def test_a_passed_run_with_a_result_never_reads_the_log(self):
        fake, done, out = _ensure_prewarmed()["pool_passed_no_log"]
        self.assertEqual((out["verdict"], out["cases"]), ("pass", "3"))
        self.assertFalse((fake.dir / "log.n").exists())

    def test_off_the_tailnet_it_submits_by_oidc(self):
        fake, done, out = _ensure_prewarmed()["pool_oidc"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "4"))
        args = (fake.dir / "public.args").read_text().splitlines()
        self.assertEqual(args[:2], ["--products", "1/kit-sim-fleet-products-1-1"])
        # The route takes bundle names, not the ci-client's --arg skip= pairs.
        skips = [args[i + 1] for i, a in enumerate(args) if a == "--skip"]
        self.assertIn("CmuxMobileInstantPerfTests", skips)
        self.assertFalse(any(a.startswith("skip=") or a == "--arg" for a in args), args)
        self.assertIn("submitted by OIDC from cmux-runner-pool-s1a-0001-1", (fake.dir / "summary").read_text())

    def test_a_controller_that_stops_answering_falls_to_the_public_route(self):
        fake, done, out = _ensure_prewarmed()["pool_fallback_public"]
        self.assertEqual((done.returncode, out["verdict"]), (0, "pass"), done.stderr)
        self.assertTrue((fake.dir / "public.args").exists())

    def test_neither_route_is_no_verdict(self):
        fake, done, out = _ensure_prewarmed()["pool_neither"]
        self.assertEqual((done.returncode, out["verdict"]), (0, "none"), done.stderr)
        self.assertIn("neither the controller nor its public route", (fake.dir / "summary").read_text())


class Reach(unittest.TestCase):
    """`cmux-linux` is also served by GCP pool runners off the tailnet (run 45912028627 timed out there): the job
    asks first and hands the submit to an owned Mac on a no, instead of reading the timeout as a verdict."""

    def test_a_controller_that_answers_is_reached(self):
        _, done, out = _ensure_prewarmed()["reach_yes"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"reach": "yes"})

    def test_no_route_is_a_no_and_never_ends_the_step(self):
        _, done, out = _ensure_prewarmed()["reach_no_route"]
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"reach": "no"})
        self.assertIn("no route to the controller from cmux-runner-pool-s1a-0001-1", done.stdout)
        self.assertIn("owned Mac", done.stdout)

    def test_off_the_tailnet_with_the_public_route_is_public(self):
        _, done, out = _ensure_prewarmed()["reach_public"]
        self.assertEqual((done.returncode, out), (0, {"reach": "public"}), done.stderr)
        self.assertIn("cmux-runner-pool-s1a-0001-1 is not a tailnet peer; it submits the pool run by OIDC", done.stdout)

    def test_no_controller_variable_is_a_no(self):
        _, done, out = _ensure_prewarmed()["reach_empty"]
        self.assertEqual((done.returncode, out), (0, {"reach": "no"}))


def capabilities_server(test, body, code=200):
    url, stop = _start_http(_make_caps_handler(body, code=code))
    test.addCleanup(stop)
    return url


class Supply(unittest.TestCase):
    """Run 45996304968 (2026-11-27): the Mac packed and uploaded 813 MB (437 s, before its swift test) for a pool
    run that ended "got no runner". The controller's capabilities say simsdk false then; the Mac skips both. Every
    other answer is a yes: an unreachable controller or an older one packs as before."""

    def test_simsdk_false_skips(self):
        _, done, out = _ensure_prewarmed()["supply_false"]
        self.assertEqual((done.returncode, out), (0, {"live": "no"}), done.stderr)
        self.assertIn("no pack, no upload", done.stdout)

    def test_simsdk_true_packs(self):
        _, done, out = _ensure_prewarmed()["supply_true"]
        self.assertEqual((done.returncode, out), (0, {"live": "yes"}), done.stderr)

    def test_every_other_answer_fails_open(self):
        pre = _ensure_prewarmed()
        for name, key in (
            ("older controller", "supply_open_old"),
            ("not json", "supply_open_html"),
            ("HTTP 503", "supply_open_503"),
            ("no route", "supply_open_closed"),
            ("no variable", "supply_open_empty"),
        ):
            _, done, out = pre[key]
            self.assertEqual((done.returncode, out), (0, {"live": "yes"}), f"{name}: {done.stdout} {done.stderr}")

    def test_off_the_tailnet_the_public_route_answers(self):
        pre = _ensure_prewarmed()
        _, done, out = pre["supply_pub_false"]
        self.assertEqual((done.returncode, out), (0, {"live": "no"}), done.stderr)
        _, done, out = pre["supply_pub_true"]
        self.assertEqual((done.returncode, out), (0, {"live": "yes"}), done.stderr)

    def test_the_kit_workflow_skips_pack_and_upload_on_a_no(self):
        import yaml
        loader = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
        steps = {s.get("id"): s for s in yaml.load((ROOT / ".github/workflows/cmux-next-ios-kit.yml").read_text(), Loader=loader)["jobs"]["kit-tests"]["steps"]}
        self.assertEqual(steps["sim-supply"]["run"], "bash scripts/ci/kit_sim_fleet.sh supply")
        self.assertIn("steps.sim-supply.outputs.live != 'no'", steps["sim-pack"]["if"])
        self.assertIn("steps.sim-pack.outcome == 'success'", steps["sim-upload"]["if"])
        self.assertIn('"$SUPPLY" == no', steps["sim-products"]["run"])


if __name__ == "__main__":
    unittest.main()
