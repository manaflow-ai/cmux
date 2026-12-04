"""ios-live's supervisor reads a slot's app as running from the host's process list (host.sh app_running).

The old probe (`simctl spawn launchctl list` under a 20 s bound) took 22 s on a busy slot host, so a live app read
as dead and the supervisor reinstalled it every pass. This runs host.sh's own app_running against a stand-in app
process at the path a simulator app has.
"""
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HOST_SH = Path(__file__).resolve().parents[1] / "scripts" / "ios-live" / "host.sh"


def app_running_fn() -> str:
    text = HOST_SH.read_text()
    match = re.search(r"^app_running\(\) \{\n.*?^\}\n", text, re.S | re.M)
    assert match, "host.sh has no app_running"
    return match.group(0)


class AppRunningTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.sims = self.tmp / "slots" / "1" / "sims"
        self.udid = "02AC0F61-B666-4029-BB22-1B7A26570598"

    def probe(self) -> int:
        script = 'sims="$SIMS"; udid="$UDID"\n' + app_running_fn() + "app_running\n"
        env = dict(os.environ, SIMS=str(self.sims), UDID=self.udid)
        return subprocess.run(["bash", "-c", script], env=env).returncode

    def start_app(self, udid):
        app = self.sims / udid / "data/Containers/Bundle/Application/7C3E0D7D-AE58/CmuxMobileApp.app"
        app.mkdir(parents=True)
        exe = app / "CmuxMobileApp"
        shutil.copy(shutil.which("sleep"), exe)
        proc = subprocess.Popen([str(exe), "30"])
        self.addCleanup(proc.kill)
        time.sleep(0.2)
        return proc

    def test_a_running_app_reads_as_running_at_once(self):
        self.start_app(self.udid)
        started = time.monotonic()
        self.assertEqual(self.probe(), 0)
        self.assertLess(time.monotonic() - started, 5)

    def test_no_app_reads_as_not_running(self):
        self.assertNotEqual(self.probe(), 0)

    def test_another_devices_app_is_not_this_ones(self):
        self.start_app("11111111-2222-3333-4444-555555555555")
        self.assertNotEqual(self.probe(), 0)

    def test_an_exited_app_reads_as_not_running(self):
        proc = self.start_app(self.udid)
        proc.kill()
        proc.wait()
        self.assertNotEqual(self.probe(), 0)


if __name__ == "__main__":
    unittest.main()
