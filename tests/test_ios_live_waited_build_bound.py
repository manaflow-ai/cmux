#!/usr/bin/env python3
"""scripts/ios-live/ios-live: a build somebody waits for runs at normal priority and is not ended while it is quiet.

Regression (2026-12-25): `ios-live up` went through reach at its defaults, nice 10, an end after 1800 s and an end after
600 s without output, while the build prints nothing until it is done. The warm keeper's builds are nice 10 so that real
ones go first; a real one ran at the same priority. A fake `reach` records the bound each call hands it.
"""
from __future__ import annotations

import fcntl
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DROP = ("IOS_LIVE_", "REACH_")


class WaitedBuildBound(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-bound-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.log = self.tmp / "reach.log"
        (self.tmp / "bin").mkdir()
        fake = self.tmp / "bin" / "reach"
        fake.write_text('#!/usr/bin/env bash\necho "${REACH_REMOTE_NICE-unset} ${REACH_REMOTE_TIMEOUT-unset}" >>"$FAKE_REACH_LOG"\n'
                        "echo; echo __ios_live_rc=0\n")
        fake.chmod(0o755)
        repo = self.tmp / "repo"
        shutil.copytree(ROOT / "scripts" / "ios-live", repo / "scripts" / "ios-live")
        genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@t",
                    GIT_CONFIG_NOSYSTEM="1")
        for cmd in (["init", "-q", "-b", "feat-cmux-next", str(repo)], ["-C", str(repo), "add", "-A"],
                    ["-C", str(repo), "commit", "-q", "-m", "ios-live"],
                    ["-C", str(repo), "update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD"]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        (repo / "scripts" / "change.txt").write_text("a change to swap in\n")
        self.repo, home = repo, self.tmp / "home"
        home.mkdir()
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(DROP)}
        self.env.update(PATH=f"{self.tmp / 'bin'}{os.pathsep}{os.environ['PATH']}", HOME=str(home), IOS_LIVE_OWNER="t/owner",
                        XDG_CACHE_HOME=str(self.tmp / "cache"), FAKE_REACH_LOG=str(self.log), IOS_LIVE_HOST="cibox",
                        IOS_LIVE_REPO_URL="file:///nonexistent")

    def bound(self, *args: str, **env: str) -> str:
        """The bound of the last call reach got for `ios-live ARGS`."""
        self.log.unlink(missing_ok=True)
        r = subprocess.run(["bash", str(self.repo / "scripts/ios-live/ios-live"), *args], env=dict(self.env, **env),
                           capture_output=True, text=True, timeout=120, cwd=str(self.repo))
        self.assertTrue(self.log.exists(), r.stderr)
        return self.log.read_text().splitlines()[-1]

    def test_a_build_runs_at_normal_priority_for_as_long_as_it_takes(self) -> None:
        for args in (("up",), ("swap",)):
            with self.subTest(args=args):
                self.assertEqual(self.bound(*args), "0 14400")

    def test_every_command_that_builds_inside_the_call_has_the_bound(self) -> None:
        client = (ROOT / "scripts/ios-live/ios-live").read_text()
        body = re.search(r"^host_bound\(\) \{\n.*?^\}\n", client, re.S | re.M).group(0)
        env = {k: v for k, v in os.environ.items() if not k.startswith(DROP)}
        for command, bound in (("up", True), ("swap", True), ("pair-up", True), ("phone-build", True), ("slots", False)):
            with self.subTest(command):
                got = subprocess.run(["bash", "-c", body + f"host_bound {command}"], env=env, capture_output=True, text=True).stdout
                self.assertEqual("REACH_REMOTE_TIMEOUT=14400" in got, bound, got)

    def test_a_slot_whose_build_outlived_its_lease_is_not_handed_out(self) -> None:
        root = self.tmp / "ios-live"
        # No floor and no room asked for a cold build: a runner with a small disk gives a slot here too.
        env = dict(self.env, IOS_LIVE_ROOT=str(root), IOS_LIVE_SLOTS_PER_HOST="2", IOS_LIVE_MIN_FREE_GIB="0",
                   IOS_LIVE_COLD_SLOT_GIB="0", IOS_LIVE_SUPERVISE="0")
        env.pop("IOS_LIVE_HOST")

        def take(owner: str) -> str:
            p = subprocess.run(["bash", str(ROOT / "scripts/ios-live/host.sh"), "slot-take", owner, "20"], env=env,
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
            return p.stdout.strip().splitlines()[-1]

        lease = root / "slots/1/lease"
        lease.mkdir(parents=True)
        (lease / "owner.json").write_text('{"owner": "alice", "since": 1, "until": 2}')
        build = os.open(lease / "drive.lock", os.O_RDWR | os.O_CREAT, 0o644)
        fcntl.flock(build, fcntl.LOCK_EX)
        self.assertEqual(take("bob"), "2")
        os.close(build)
        self.assertEqual(take("carol"), "1")

    def test_a_read_keeps_reachs_time_bound(self) -> None:
        self.assertEqual(self.bound("status"), "0 unset")

    def test_the_callers_own_bound_stays(self) -> None:
        self.assertEqual(self.bound("up", REACH_REMOTE_NICE="5", REACH_REMOTE_TIMEOUT="600"), "5 600")


if __name__ == "__main__":
    unittest.main()
