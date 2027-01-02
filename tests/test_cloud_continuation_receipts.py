"""Exercise the continuation receipt boundary without Bun, a mux or a live account."""

import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "clients/ts/cloud/verify/check.py"
HOME = dict(case="day", host="synthetic", commandOnly=True, starts=1, commands=6, virtualMs=90016000,
            concurrentReads=2, sourceRepliesFenced=2, markerSha256="a" * 64, capToRefusalMs=3,
            capToPending409Ms=7, capToRetirementMs=20, successorResponseMs=None, directDiscovery=True,
            duplicateTicketsRefused=6, consentRenewed=True, birthsPaused=True, staleDestinationRefused=True,
            usageFacts=2, runningUsd=1.25, pausedDiskUsd=0.2, epoch=2, clean=True, elapsedMs=47)
MUX = {"guestCalls": 2, "replyMs": 3, "bunVersion": "1.4.4"}
STATIC_REPORT = """<testsuites tests="1" assertions="7" failures="0" skipped="0" time="0.5">
<testsuite file="test/net.test.ts" tests="1" assertions="7" failures="0" skipped="0" time="0.4">
<testcase file="test/net.test.ts" name="preview answers a GET from a port on the machine, sandboxed"
 assertions="7" time="0.3" /></testsuite></testsuites>"""
SERVER_CASE = """<testcase file="test/net.test.ts"
 name="preview distinguishes a surviving server from a restart on the same port"
 assertions="6" time="0.1" />"""
REPORT = (STATIC_REPORT.replace('tests="1"', 'tests="2"').replace('assertions="7" failures', 'assertions="13" failures')
          .replace("</testsuite>", SERVER_CASE + "</testsuite>"))


class Receipts(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.cmux, self.platform = self.root / "cmux", self.root / "platform"
        self.script = self.cmux / "clients/ts/cloud/verify/check.py"
        self.owner = self.platform / "src/server/auth/Owners.ts"
        for path in (self.script, self.cmux / "cloud-ts/test/net.test.ts", self.owner,
                     self.platform / "workers/cmux-cloud-v2/fixtures/check-dev-home.cjs"):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(SCRIPT.read_text() if path == self.script else path.name)
        for root in (self.cmux, self.platform):
            def git(*args):
                return subprocess.check_output(["git", *args], cwd=root, env={"PATH": os.environ["PATH"],
                                                "HOME": tmp.name}, text=True).strip()

            git("init", "-q")
            git("add", ".")
            git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture")
        self.platform_sha = git("rev-parse", "HEAD")

    def check(self, component, data, *, binary=sys.executable, during=None, version=None, ok=False):
        output = self.root / f"receipt-{len(list(self.root.iterdir()))}"
        real = subprocess.check_output

        def command(cmd, **kwargs):
            if cmd[0] == "git":
                return real(cmd, **kwargs)
            if cmd[1] in ("--version", "-p"):
                return version or ("v24.22.3" if cmd[0] == "node" else "1.4.4")
            if during:
                during()
            if component in ("home", "mux"):
                prefix = "PASS managed Home schedule " if component == "home" else ""
                return prefix + (data if isinstance(data, str) else json.dumps(data))
            path = next(arg.split("=", 1)[1] for arg in cmd if arg.startswith("--reporter-outfile="))
            Path(path).write_text(data)
            return ""

        argv = [str(self.script), component, str(output)]
        if component == "home":
            argv += ["--platform", str(self.platform)]
        if component == "mux":
            argv += ["--mux", binary]
        with patch.object(sys, "argv", argv), patch.object(subprocess, "check_output", command):
            if ok:
                runpy.run_path(str(self.script), run_name="__main__")
                return json.loads(output.read_text())
            with self.assertRaises(SystemExit):
                runpy.run_path(str(self.script), run_name="__main__")
            self.assertFalse(output.exists())

    def test_git_environment_cannot_relabel_platform(self):
        with patch.dict(os.environ, GIT_WORK_TREE=str(self.cmux), GIT_DIR=str(self.cmux / ".git")):
            receipt = self.check("home", HOME, ok=True)
        self.assertEqual(receipt["platform"], self.platform_sha)
        self.assertNotEqual(receipt["cmux"], receipt["platform"])

    def test_wrong_platform_root(self):
        self.platform = self.platform / "workers"
        self.check("home", HOME)

    def test_imported_source_dirty_before(self):
        self.owner.write_text("changed")
        self.check("home", HOME)

    def test_imported_source_dirty_after(self):
        self.check("home", HOME, during=lambda: self.owner.write_text("changed"))

    def test_home_contract(self):
        for change in ({"starts": True}, {"commands": 5}, {"elapsedMs": float("nan")},
                       {"epoch": 0}, {"directDiscovery": 1}, {"extra": "not receipt data"}):
            with self.subTest(change=change):
                self.check("home", HOME | change)
        self.check("home", {k: HOME[k] for k in ("case", "host", "starts", "directDiscovery", "clean", "commandOnly")})

    def test_mux_contract(self):
        for result in ({"guestCalls": 2}, MUX | {"replyMs": -1}, MUX | {"replyMs": True},
                       MUX | {"replyMs": float("inf")}, MUX | {"component": "signed-device", "schema": "other"},
                       MUX | {"bunVersion": "1.3.0"}):
            with self.subTest(result=result):
                self.check("mux", result)
        self.assertEqual(self.check("mux", MUX, ok=True)["component"], "mux")

    def test_launcher(self):
        launcher = self.root / "launcher"
        launcher.write_text("#!/bin/sh\nexit 0\n")
        launcher.chmod(0o700)
        self.check("mux", MUX, binary=str(launcher))

    def test_required_version(self):
        self.check("home", HOME, version="v22.0.1")
        self.check("mux", MUX, version="1.3.0")

    def test_ambiguous_json(self):
        for component, prefix, result in (("mux", '{"guestCalls":3,', MUX), ("home", '{"starts":2,', HOME)):
            with self.subTest(component=component):
                self.check(component, prefix + json.dumps(result)[1:])

    def test_nested_duplicate_key(self):
        parse = runpy.run_path(str(SCRIPT))["parse_result"]
        with self.assertRaises(SystemExit):
            parse('{"observed":{"guestCalls":3,"guestCalls":2}}')

    def test_junit_outcomes_belong_to_cases(self):
        case = '<testcase file="test/net.test.ts" name="filtered-{}" assertions="0" time="0">{}</testcase>'
        filtered = "".join(case.format(i, "<skipped/>") for i in range(7))
        valid = (REPORT.replace('tests="2"', 'tests="9"').replace('skipped="0"', 'skipped="7"')
                 .replace("</testsuite>", filtered + "</testsuite>"))
        self.assertEqual(len(self.check("preview", valid, ok=True)["tests"]), 2)
        for marker in ("<skipped/><skipped/>", "<failure/>", "<error/>"):
            with self.subTest(orphan=marker):
                bad = valid.replace("</testsuite>", marker + "</testsuite>")
                self.check("preview", bad.replace('skipped="7"', 'skipped="9"') if "skipped" in marker else bad)
        for marker in ("<skipped/><skipped/>", "<skipped/><failure/>", "<skipped/><error/>",
                       "<skipped><skipped/></skipped>", "<failure/>", "<error/>"):
            with self.subTest(marker=marker):
                count = 6 + marker.count("<skipped")
                bad = valid.replace("<skipped/>", marker, 1)
                self.check("preview", bad.replace('skipped="7"', f'skipped="{count}"'))

    def test_preview_server_changed_during_check(self):
        server = self.cmux / "cloud-ts/test/preview-server.ts"
        self.check("preview", REPORT, during=lambda: server.write_text("changed"))

    def test_static_page_alone_cannot_prove_server_continuity(self):
        self.check("preview", STATIC_REPORT)
        self.check("preview", REPORT.replace('assertions="6"', 'assertions="5"').replace('assertions="13"', 'assertions="12"'))
        self.check("preview", REPORT.replace("same port", "different port"))

    def test_junit_contract(self):
        for source, bad in [('tests="2"', 'tests="0"'), ('failures="0"', 'failures="1"'),
                            ('sandboxed"', 'sandboxed incorrectly"'), ('assertions="7"', 'assertions="1"'),
                            ('time="0.3"', 'time="NaN"'), ("net.test.ts", "other.test.ts")]:
            with self.subTest(bad=bad):
                self.check("preview", REPORT.replace(source, bad))
        self.assertEqual(len(self.check("preview", REPORT, ok=True)["tests"]), 2)


if __name__ == "__main__":
    unittest.main()
