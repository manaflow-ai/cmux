#!/usr/bin/env python3
"""scripts/ios-live/host.sh: the supervisor keeps slots warm only on a host somebody used in the last 7 days.

The keeper rebuilt a slot at every tip and kept its simulators up on hosts whose last take was over a week old. The
supervisor now reads leases.jsonl: with no lease but its own for 7 days it builds nothing ahead and shuts the free slots'
simulators down, and the first real take brings both back.

host.sh runs here for real against a scratch IOS_LIVE_ROOT and a scratch fleet mirror; df, xcrun, pgrep, launchctl and
curl are fakes, so no simulator, download or launchd job is touched.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

HOST_SH = Path(__file__).resolve().parents[1] / "scripts" / "ios-live" / "host.sh"
DAY = 86400
FAKES = {
    "df": 'echo "Filesystem 1G-blocks Used Available Capacity Mounted on"\necho "/dev/disk3s5 900 100 800 20% /Data"\n',
    "xcrun": 'echo "$*" >>"$FAKE_LOG"\n',
    # Every slot's simulators run (the supervisor asks pgrep -f SLOT/sims/).
    "pgrep": "echo 4242\n",
    "launchctl": "exit 0\n",
    "curl": "exit 1\n",
}


class WarmWhereUsed(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-used-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "home" / "ios-live"
        (self.root / "logs").mkdir(parents=True)
        (self.root / "logs" / "trim.stamp").touch()
        (self.root / "host.own.conf").write_text("slots=2\n")
        for n in (1, 2):
            for d in ("lease", "sims", "logs"):
                (self.root / "slots" / str(n) / d).mkdir(parents=True)
            (self.root / "slots" / str(n) / "state.json").write_text(json.dumps({"base": "a" * 40, "dd_base": "a" * 40}))
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, text in FAKES.items():
            (bin_dir / name).write_text("#!/usr/bin/env bash\n" + text)
            (bin_dir / name).chmod(0o755)
        mirror = self.tmp / "git" / "cmux.git"
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", "-b", "feat-cmux-next", str(self.tmp / "tip")], check=True)
        subprocess.run([*git, "-C", str(self.tmp / "tip"), "commit", "-q", "--allow-empty", "-m", "tip"], check=True)
        subprocess.run([*git, "clone", "-q", "--bare", str(self.tmp / "tip"), str(mirror)], check=True)
        self.xcrun = self.tmp / "xcrun.log"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("IOS_LIVE_")}
        self.env.update(
            PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", HOME=str(self.tmp / "home"), IOS_LIVE_ROOT=str(self.root),
            IOS_LIVE_SLOTS_PER_HOST="2", CMUX_CI_STEP_GLAEDA_MIRROR_DIR=str(self.tmp / "git"), FAKE_LOG=str(self.xcrun),
            DEVELOPER_DIR=str(self.tmp / "xcode"), GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0=f"url.{mirror}.insteadOf",
            GIT_CONFIG_VALUE_0="https://github.com/manaflow-ai/cmux.git")

    def log(self, *events: tuple[float, str, str]) -> None:
        with (self.root / "leases.jsonl").open("a") as f:
            for days, event, owner in events:
                f.write(json.dumps({"ts": int(time.time() - days * DAY), "slot": "1", "owner": owner, "event": event}) + "\n")

    def host(self, *args: str, **extra: str) -> subprocess.CompletedProcess:
        return subprocess.run(["bash", str(HOST_SH), *args], env={**self.env, **extra}, capture_output=True, text=True, timeout=120)

    def supervise(self, **extra: str) -> str:
        p = self.host("supervise", **extra)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        return p.stdout + p.stderr

    def built(self) -> bool:  # a warm build started; waits for its end, so nothing runs on in the scratch folder
        if not (self.root / "logs" / "warm.stamp").exists():
            return False
        end = time.time() + 60
        while time.time() < end:
            log = self.root / "logs" / "warm.log"
            if log.exists() and "up exit" in log.read_text():
                return True
            time.sleep(0.1)
        self.fail("the warm build started and never ended")

    def shut(self) -> int:
        return self.xcrun.read_text().count("shutdown all") if self.xcrun.exists() else 0

    def test_unused_host_goes_quiet_and_the_first_take_brings_it_back(self) -> None:
        self.log((9, "take", "agent-a"), (9, "release", "agent-a"), (1, "take", "ios-live-warm"),
                 (1, "release", "ios-live-warm"), (0, "renew", "ios-live-disk-cap"))
        out = self.supervise()
        self.assertFalse(self.built(), "a host nobody used started a warm build")
        self.assertEqual(self.shut(), 2, "both free slots' simulators go")
        self.assertIn("nobody took a slot here for 7 days", out)
        self.assertNotIn("nobody took a slot here", self.supervise(), "said once, not on every tick")
        # A take for a built slot goes on to the next host; one for any slot gets it and counts as the use.
        self.assertEqual(self.host("slot-take", "agent-b", "20", "built").returncode, 3)
        p = self.host("slot-take", "agent-b", "20")
        self.assertEqual((p.returncode, p.stdout.split()[-1:]), (0, ["1"]), p.stderr)
        shut = self.shut()
        self.assertIn("a slot was taken here: warm again", self.supervise())
        # The holder has the one slot this host keeps warm (IOS_LIVE_WARM_SLOTS 1); once released it is kept at the tip.
        self.assertFalse(self.built(), "no warm build in a slot somebody holds")
        self.host("lease", "release", "agent-b", IOS_LIVE_SLOT="1")
        self.supervise()
        self.assertTrue(self.built(), "the slot is kept at the tip again")
        self.assertEqual(self.shut(), shut, "no simulator is shut down on a host in use")

    def test_every_kind_of_real_use_keeps_a_host_warm(self) -> None:
        for owner in ("aziz", "agent-a", "ios-sim-run/runner/12", "ios-verify/1/2/3"):
            for event in ("take", "renew", "beat", "release"):
                with self.subTest(owner=owner, event=event):
                    (self.root / "leases.jsonl").unlink(missing_ok=True)
                    self.log((30, "take", "x"), (6.9, event, owner), *[(3, "take", "ios-live-warm")] * 2000)
                    self.assertEqual(self.host("slot-take", owner, "20", "built").returncode, 0)
                    self.host("lease", "release", owner, IOS_LIVE_SLOT="1")

    def test_doubt_keeps_a_host_warm(self) -> None:
        # No log, a log younger than the window, and lines that do not parse: as before, warm.
        for name, lines in (("missing", None), ("young", '{"ts": %d, "owner": "ios-live-warm", "event": "take"}\n' % time.time()),
                            ("garbage", "not json\n[]\n")):
            with self.subTest(name):
                if lines is None:
                    (self.root / "leases.jsonl").unlink(missing_ok=True)
                else:
                    (self.root / "leases.jsonl").write_text(lines)
                self.assertNotIn("nobody took a slot", self.supervise(IOS_LIVE_WARM_SLOTS="0"))
                self.assertEqual(self.shut(), 0)

    def test_a_lapsed_lease_logged_late_does_not_hide_a_use(self) -> None:
        # `expired` carries the lapsed lease's old end: read backwards it must not end the search before a newer use.
        self.log((30, "take", "x"), (1, "take", "agent-a"), (20, "expired", "x"))
        self.assertNotIn("nobody took a slot", self.supervise(IOS_LIVE_WARM_SLOTS="0"))

    def test_used_days_0_keeps_a_host_warm(self) -> None:
        self.log((90, "take", "agent-a"), (0, "take", "ios-live-warm"))
        self.assertIn("nobody took a slot", self.supervise(IOS_LIVE_WARM_SLOTS="0"))
        (self.root / "host.own.conf").write_text("slots=2\nused_days=0\n")
        self.assertIn("warm again", self.supervise(IOS_LIVE_WARM_SLOTS="0"))


if __name__ == "__main__":
    unittest.main()
