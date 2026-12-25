#!/usr/bin/env python3
"""scripts/ci/kit_sim_fleet.sh, run as a workflow step runs it (bash -e) against a fake gh and a fake fleet client:
the kit job takes the build fleet's simulator test build only when its artifact is there, and falls back to the Mac
on a missing artifact, a failed job, a repeated API failure and the time bound; the pool run reads a failed exit
and a failed test as a verdict instead of ending the step (review of cmux#59111)."""
from __future__ import annotations

import http.server
import io
import os
import socket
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
    def __init__(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "bin").mkdir()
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
                **env}
        full.pop("ACTIONS_ID_TOKEN_REQUEST_URL", None)
        done = subprocess.run([os.environ.get("CMUX_TEST_BASH", "bash"), "-e", str(SCRIPT), command], env=full, capture_output=True, text=True,
                              timeout=60)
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


class Wait(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.addCleanup(self.fake.tmp.cleanup)

    def test_the_artifact_is_a_hit_by_its_own_name(self):
        self.fake.answers("artifacts", "", "", "42")
        self.fake.answers("jobs", "queued", "in_progress")
        done, out = self.fake.run("wait")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"hit": "true", "products": "kit-sim-fleet-products-1-1"})

    def test_a_job_that_ended_without_the_artifact_falls_back(self):
        self.fake.answers("artifacts", "")
        self.fake.answers("jobs", "failure")
        done, out = self.fake.run("wait")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("Mac fallback", done.stdout)
        # It looked once more after the job ended, for an upload listed in between.
        self.assertEqual((self.fake.dir / "artifacts.n").read_text(), "2")

    def test_an_artifact_listed_as_the_job_ended_is_still_a_hit(self):
        self.fake.answers("artifacts", "", "7")
        self.fake.answers("jobs", "success")
        done, out = self.fake.run("wait")
        self.assertEqual(out.get("hit"), "true", done.stdout)

    def test_a_queued_job_is_waited_on_until_the_bound(self):
        self.fake.answers("artifacts", "")
        self.fake.answers("jobs", "queued")
        # bash's SECONDS is whole seconds and can tick just after the start, so a bound of 1 s could end after one
        # read (a flake, 1 run in 3). A bound of 3 s is at least 2 real seconds: a second read always comes first.
        done, out = self.fake.run("wait", BOUND="3", POLL="1")
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("none within 3 s", done.stdout)
        self.assertGreaterEqual(int((self.fake.dir / "jobs.n").read_text()), 2)

    def test_one_failed_read_is_retried(self):
        self.fake.answers("artifacts", "FAIL", "9")
        self.fake.answers("jobs", "in_progress")
        done, out = self.fake.run("wait")
        self.assertEqual(out.get("hit"), "true", done.stdout)

    def test_two_failed_reads_fall_back(self):
        self.fake.answers("artifacts", "FAIL")
        self.fake.answers("jobs", "in_progress")
        done, out = self.fake.run("wait")
        self.assertEqual(done.returncode, 0)
        self.assertEqual(out, {"hit": "false"})
        self.assertIn("failed twice", done.stdout)


class Pool(unittest.TestCase):
    def setUp(self):
        self.fake = Fake()
        self.addCleanup(self.fake.tmp.cleanup)

    def pool(self, rc, result, **env):
        return self.fake.run("pool", CI_CLIENT=str(self.fake.dir / "ci-client.py"), FAKE_RC=str(rc),
                             FAKE_RESULT=result, KIT_SIM_LOG_PAUSE="0", HEAD_SHA="a" * 40, PRODUCTS="1/kit-sim-fleet-products-1-1", **env)

    def skips(self):
        args = (self.fake.dir / "run.args").read_text().splitlines()
        return [args[i + 1][len("skip="):] for i, a in enumerate(args) if a == "--arg" and args[i + 1].startswith("skip=")]

    def test_shadow_skips_only_the_bundles_skipped_everywhere(self):
        done, out = self.pool(0, self.fake.result(3), CMUX_IOS_SIM_LINUX="shadow")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.skips(), ["CmuxMobileInstantPerfTests", "CmuxMobileDesignCoreTests",
                                        "CmuxMobileRealtimeTests", "CmuxMobileTransportTests"])

    def test_on_skips_the_bundles_that_stay_on_the_mac(self):
        stays = self.fake.dir / "stays.txt"
        stays.write_text("CmuxMobileAuthTests\n")
        done, out = self.pool(0, self.fake.result(3), CMUX_IOS_SIM_LINUX="on", CMUX_IOS_SIM_MAC_BUNDLES=str(stays))
        self.assertEqual((done.returncode, out["verdict"]), (0, "pass"), done.stderr)
        self.assertEqual(self.skips()[-1], "CmuxMobileAuthTests")

    def test_on_with_every_bundle_on_the_mac_submits_nothing(self):
        # Every bundle of the real kit listed, not scripts/ci/ios-sim-mac-bundles.txt: that list shrinks as bundles
        # pass their shadow streak, and a kit test target added without a list entry made this read "pass".
        import re
        package = ROOT / "cmux-next-ios/CmuxMobileKit/Package.swift"
        text = package.read_text().split("\n#if os(Linux)", 1)[0]
        stays = self.fake.dir / "stays.txt"
        stays.write_text("".join(f"{name}\n" for name in re.findall(r'\.testTarget\(\s*name:\s*"([A-Za-z0-9_]+)"', text)))
        done, out = self.pool(0, self.fake.result(3), CMUX_IOS_SIM_LINUX="on", CMUX_IOS_SIM_MAC_BUNDLES=str(stays))
        self.assertEqual((done.returncode, out["verdict"]), (0, "none"), done.stderr)
        self.assertFalse((self.fake.dir / "run.args").exists())
        self.assertIn("stays on the Mac", (self.fake.dir / "summary").read_text())

    def test_passed(self):
        done, out = self.pool(0, self.fake.result(3))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("pass", "3"))

    def test_failed_tests_are_a_verdict_not_an_ended_step(self):
        done, out = self.pool(1, self.fake.result(5))
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "5"))
        self.assertIn("seconds", out)

    def test_no_result_is_no_verdict_with_zero_cases(self):
        done, out = self.pool(2, "")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("none", "0"))
        self.assertIn("exit 2, 0 test cases", (self.fake.dir / "summary").read_text())
        self.assertEqual((self.fake.dir / "log.n").read_text(), "....")

    def test_a_failed_spilled_step_reads_its_verdict_from_its_whole_log(self):
        # Step d8a01cf883c5e8a1f6f047ed (kit run 46208133402): the overflow run uploads no artifact for a failed
        # step, so 3275 passed and 29 failed came back as "0 test cases" and no verdict.
        log = ("2026-11-29T01:35:53.9181806Z suite kit: exit 1, pool up 1 s, total 995 s, "
               "passed 3275, failed 29, skipped 0\n")
        done, out = self.pool(1, "", FAKE_LOG=log)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "3304"))
        self.assertIn("passed 3275, failed 29", done.stdout)

    def test_a_passed_run_with_a_result_never_reads_the_log(self):
        done, out = self.pool(0, self.fake.result(3), FAKE_LOG="suite kit: exit 1, passed 9, failed 9")
        self.assertEqual((out["verdict"], out["cases"]), ("pass", "3"))
        self.assertFalse((self.fake.dir / "log.n").exists())

    def public_args(self):
        return (self.fake.dir / "public.args").read_text().splitlines()

    def test_off_the_tailnet_it_submits_by_oidc(self):
        done, out = self.fake.run("pool", REACH="public", FAKE_PUBLIC="true", FAKE_RC="1",
                                  FAKE_RESULT=self.fake.result(4), PRODUCTS="1/kit-sim-fleet-products-1-1",
                                  RUNNER_NAME="cmux-runner-pool-s1a-0001-1")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual((out["verdict"], out["cases"]), ("fail", "4"))
        args = self.public_args()
        self.assertEqual(args[:2], ["--products", "1/kit-sim-fleet-products-1-1"])
        # The route takes bundle names, not the ci-client's --arg skip= pairs.
        skips = [args[i + 1] for i, a in enumerate(args) if a == "--skip"]
        self.assertIn("CmuxMobileInstantPerfTests", skips)
        self.assertFalse(any(a.startswith("skip=") or a == "--arg" for a in args), args)
        self.assertIn("submitted by OIDC from cmux-runner-pool-s1a-0001-1", (self.fake.dir / "summary").read_text())

    def test_a_controller_that_stops_answering_falls_to_the_public_route(self):
        done, out = self.fake.run("pool", CONTROLLER="", FAKE_PUBLIC="true", FAKE_RC="0",
                                  FAKE_RESULT=self.fake.result(2), PRODUCTS="1/p")
        self.assertEqual((done.returncode, out["verdict"]), (0, "pass"), done.stderr)
        self.assertTrue((self.fake.dir / "public.args").exists())

    def test_neither_route_is_no_verdict(self):
        done, out = self.fake.run("pool", REACH="public", PRODUCTS="1/p")
        self.assertEqual((done.returncode, out["verdict"]), (0, "none"), done.stderr)
        self.assertIn("neither the controller nor its public route", (self.fake.dir / "summary").read_text())


class Reach(unittest.TestCase):
    """`cmux-linux` is also served by GCP pool runners off the tailnet (run 45912028627 timed out there): the job
    asks first and hands the submit to an owned Mac on a no, instead of reading the timeout as a verdict."""

    def setUp(self):
        self.fake = Fake()
        self.addCleanup(self.fake.tmp.cleanup)

    def test_a_controller_that_answers_is_reached(self):
        class Manifest(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                code = 200 if self.path == "/v1/client/manifest" else 404
                self.send_response(code)
                self.end_headers()
                self.wfile.write(b'{"files": {}}')

            def log_message(self, *args):
                pass

        server = http.server.HTTPServer(("127.0.0.1", 0), Manifest)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True).start()
        self.addCleanup(server.shutdown)
        done, out = self.fake.run("reach", CONTROLLER=f"http://127.0.0.1:{server.server_port}")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"reach": "yes"})

    def test_no_route_is_a_no_and_never_ends_the_step(self):
        with socket.socket() as sock:  # a port nothing listens on: refused, as an off-tailnet route times out
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        done, out = self.fake.run("reach", CONTROLLER=f"http://127.0.0.1:{port}", REACH_TIMEOUT="1",
                                  RUNNER_NAME="cmux-runner-pool-s1a-0001-1")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(out, {"reach": "no"})
        self.assertIn("no route to the controller from cmux-runner-pool-s1a-0001-1", done.stdout)
        self.assertIn("owned Mac", done.stdout)

    def test_off_the_tailnet_with_the_public_route_is_public(self):
        done, out = self.fake.run("reach", CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="true",
                                  RUNNER_NAME="cmux-runner-pool-s1a-0001-1")
        self.assertEqual((done.returncode, out), (0, {"reach": "public"}), done.stderr)
        self.assertIn("cmux-runner-pool-s1a-0001-1 is not a tailnet peer; it submits the pool run by OIDC", done.stdout)

    def test_no_controller_variable_is_a_no(self):
        done, out = self.fake.run("reach", CONTROLLER="")
        self.assertEqual((done.returncode, out), (0, {"reach": "no"}))


def capabilities_server(test, body, code=200):
    class Caps(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(code if self.path == "/v1/capabilities" else 404)
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = http.server.HTTPServer(("127.0.0.1", 0), Caps)
    threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.005}, daemon=True).start()
    test.addCleanup(server.shutdown)
    return f"http://127.0.0.1:{server.server_port}"


class Supply(unittest.TestCase):
    """Run 45996304968 (2026-11-27): the Mac packed and uploaded 813 MB (437 s, before its swift test) for a pool
    run that ended "got no runner". The controller's capabilities say simsdk false then; the Mac skips both. Every
    other answer is a yes: an unreachable controller or an older one packs as before."""

    def setUp(self):
        self.fake = Fake()
        self.addCleanup(self.fake.tmp.cleanup)

    def test_simsdk_false_skips(self):
        done, out = self.fake.run("supply", CONTROLLER=capabilities_server(self, b'{"ci_steps": true, "simsdk": false}'))
        self.assertEqual((done.returncode, out), (0, {"live": "no"}), done.stderr)
        self.assertIn("no pack, no upload", done.stdout)

    def test_simsdk_true_packs(self):
        done, out = self.fake.run("supply", CONTROLLER=capabilities_server(self, b'{"ci_steps": true, "simsdk": true}'))
        self.assertEqual((done.returncode, out), (0, {"live": "yes"}), done.stderr)

    def test_every_other_answer_fails_open(self):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        for name, controller in {
            "older controller": capabilities_server(self, b'{"ci_steps": true}'),
            "not json": capabilities_server(self, b"<html>"),
            "HTTP 503": capabilities_server(self, b'{"simsdk": false}', code=503),
            "no route": f"http://127.0.0.1:{port}",
            "no variable": "",
        }.items():
            done, out = self.fake.run("supply", CONTROLLER=controller, REACH_TIMEOUT="1")
            self.assertEqual((done.returncode, out), (0, {"live": "yes"}), f"{name}: {done.stdout} {done.stderr}")

    def test_off_the_tailnet_the_public_route_answers(self):
        done, out = self.fake.run("supply", CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="false")
        self.assertEqual((done.returncode, out), (0, {"live": "no"}), done.stderr)
        done, out = self.fake.run("supply", CONTROLLER="http://127.0.0.1:9", REACH_TIMEOUT="1", FAKE_PUBLIC="true")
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
