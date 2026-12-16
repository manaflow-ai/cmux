#!/usr/bin/env python3
"""No script or Rust caller falls back to a written fleet-controller address (cmux#85273).

The scrub replaced the controller's tailnet address with a documentation placeholder. A caller that used the
address as its default when CMUX_CI_CONTROLLER was unset would then ask an address that answers nothing, and the
`*-live.py` scripts forced it into cmux-ci's environment over the client's own config. Every caller now reads the
address from the environment or the fleet config the host already carries (scripts/lib/fleet_controller.py, or the
same order inline where a job checks out one file) and, with none, stops with a message that says what to set.
"""
import contextlib
import importlib.util
import io
import os
import re
import subprocess
import tempfile
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/lib/fleet_controller.py"
# An IP literal on the controller's port: the real address or the placeholder, both a written default.
WRITTEN = re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}:18765\b")
TEST_PATH = re.compile(r"(^|/)(tests?|Tests)/|(^|/)test[-_][^/]*$|[-_.]test\.[^/]+$|_tests?\.rs$")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class NoWrittenControllerTest(unittest.TestCase):
    def test_no_script_or_rust_caller_writes_a_controller_address(self):
        files = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", "scripts", "Native/OptChat"],
                               capture_output=True, check=True).stdout.decode().split("\0")
        found = []
        for rel in filter(None, files):
            if TEST_PATH.search(rel) or not rel.endswith((".py", ".sh", ".rs")):
                continue
            try:
                text = (ROOT / rel).read_text(errors="replace")
            except OSError:
                continue
            found += [f"{rel}:{n}" for n, line in enumerate(text.splitlines(), 1) if WRITTEN.search(line)]
        self.assertEqual(found, [], "a written controller address (read CMUX_CI_CONTROLLER or the fleet config instead)")


class HelperTest(unittest.TestCase):
    def setUp(self):
        self.assertTrue(HELPER.is_file(), "scripts/lib/fleet_controller.py: the controller from env or fleet config")
        self.helper = load("fleet_controller_under_test", HELPER)
        self.home = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.home)], check=False))
        # A fleet worker carries /etc/cmux-ci/worker.env: read none here, so the test means the same on any host.
        patch = unittest.mock.patch.object(self.helper.CONFIG, "WORKER_ENV", self.home / "no-worker.env")
        patch.start()
        self.addCleanup(patch.stop)

    def test_nothing_configured_stops_with_what_to_set(self):
        with self.assertRaises(self.helper.NoController) as raised:
            self.helper.controller({"HOME": str(self.home)})
        self.assertIn("CMUX_CI_CONTROLLER", str(raised.exception))
        self.assertIn("client.json", str(raised.exception))

    def test_env_then_client_config(self):
        client = self.home / ".local/share/cmux-fleet-client"
        client.mkdir(parents=True)
        (client / "client.json").write_text('{"controller": "https://ctl.example/"}')
        self.assertEqual(self.helper.controller({"HOME": str(self.home)}), "https://ctl.example")
        self.assertEqual(self.helper.controller({"HOME": str(self.home), "CMUX_CI_CONTROLLER": "http://env.example/"}),
                         "http://env.example")

    def test_the_cli_exits_2_with_the_reason(self):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = self.helper.main({"HOME": str(self.home)})
        self.assertEqual((code, out.getvalue()), (2, ""), err.getvalue())
        self.assertIn("no fleet controller is configured", err.getvalue())

class CompileTrailerTest(unittest.TestCase):
    def test_no_controller_fails_open_naming_what_to_set(self):
        ct = load("compile_trailer_under_test", ROOT / "scripts/cmux-next/compile_trailer.py")
        self.assertTrue(hasattr(ct, "controller"), "compile_trailer reads the controller from env or client.json")
        with tempfile.TemporaryDirectory() as home:
            with self.assertRaises(ct.ControllerDown) as raised:
                ct.controller({"HOME": home})
            self.assertIn("CMUX_CI_CONTROLLER_URL", str(raised.exception))
            self.assertEqual(ct.controller({"HOME": home, "CMUX_CI_CONTROLLER_URL": "http://a.example/"}),
                             "http://a.example")
            with unittest.mock.patch.dict(os.environ, {"HOME": home}, clear=True):
                with self.assertRaises(ct.StoreDown):
                    ct.fetch_receipts({"artifact": "sha256:" + "0" * 64}, timeout=0.5)


if __name__ == "__main__":
    unittest.main()
