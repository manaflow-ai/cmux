#!/usr/bin/env python3
"""scripts/ios-live/ios-live pair: leases on the always-on Mac+iPhone pairs, the reservation and its idle fallback.

Each call runs in its own bash with a fake `reach` that runs host.sh locally (tests/test_ios_live_lease_owner.py's
harness): two pairs on one fake host, two agents (two checkouts) and a reserved person.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "scripts" / "ios-live"
SESSION_VARS = ("IOS_LIVE_REPO_URL", "IOS_LIVE_OWNER", "CLAUDE_CODE_SESSION_ID", "CLAUDE_SESSION_ID", "CODEX_THREAD_ID",
                "CODEX_SESSION_ID", "IOS_LIVE_HOST", "IOS_LIVE_AT", "IOS_LIVE_PAIRS", "IOS_LIVE_AT_PAIR")


class IosLivePairs(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-pairs-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.host_home = self.tmp / "host-home"
        self.host_home.mkdir()
        reach = bin_dir / "reach"
        reach.write_text('#!/usr/bin/env bash\nshift\n'
                         'HOME="$FAKE_HOST_HOME" CMUX_CI_STEP_GLAEDA_MIRROR_DIR="$FAKE_MIRROR_DIR" exec bash -c "$*"\n')
        reach.chmod(0o755)
        repo = self.tmp / "repo"
        shutil.copytree(SRC, repo / "scripts" / "ios-live")
        genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                    GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_NOSYSTEM="1")
        mirror = self.tmp / "fleet-git" / "cmux.git"
        for cmd in (["init", "-q", "-b", "feat-cmux-next", str(repo)], ["-C", str(repo), "add", "-A"],
                    ["-C", str(repo), "commit", "-q", "-m", "ios-live"],
                    ["clone", "-q", "--mirror", str(repo), str(mirror)],
                    ["-C", str(repo), "remote", "add", "origin", str(mirror)], ["-C", str(repo), "fetch", "-q", "origin"]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        self.client = repo / "scripts" / "ios-live" / "ios-live"
        self.env = {k: v for k, v in os.environ.items() if k not in SESSION_VARS}
        self.env.update(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", FAKE_HOST_HOME=str(self.host_home),
                        FAKE_MIRROR_DIR=str(mirror.parent), IOS_LIVE_REPO_URL="file:///nonexistent",
                        XDG_CACHE_HOME=str(self.tmp / "cache"), IOS_LIVE_PAIRS="fakehost/1,fakehost/2",
                        IOS_LIVE_PAIR_WAIT="0", IOS_LIVE_SUPERVISE="0")
        self.checkouts = {}
        for name in ("a", "b", "c"):
            d = self.tmp / f"checkout-{name}"
            d.mkdir()
            subprocess.run(["git", "init", "-q", str(d)], check=True)
            self.checkouts[name] = d

    def call(self, checkout: str, *args: str, **extra: str) -> subprocess.CompletedProcess:
        env = dict(self.env, **extra)
        return subprocess.run(["bash", "-c", '"$0" "$@"', str(self.client), *args], cwd=self.checkouts[checkout],
                              env=env, capture_output=True, text=True, timeout=60)

    def ok(self, checkout: str, *args: str, **extra: str) -> str:
        r = self.call(checkout, *args, **extra)
        self.assertEqual(r.returncode, 0, f"ios-live {' '.join(args)}: {r.stdout}\n{r.stderr}")
        return r.stdout.strip()

    def take(self, checkout: str, **extra: str) -> subprocess.CompletedProcess:
        return self.call(checkout, "pair", "take", **extra)

    def test_take_renews_yours_then_the_next_free_pair_and_refuses_when_all_are_held(self) -> None:
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")  # a renewal, not a second pair
        self.assertEqual(self.ok("b", "pair", "take").splitlines()[-1], "fakehost/2")
        busy = self.take("c")
        self.assertNotEqual(busy.returncode, 0)
        self.assertIn("every pair is held", busy.stderr)
        listed = [json.loads(line) for line in self.ok("a", "pair", "list").splitlines() if line.startswith("{")]
        self.assertEqual([(p["pair"], p["up"], bool(p["holder"])) for p in listed], [(1, False, True), (2, False, True)])
        self.ok("a", "pair", "release", "--keep")
        self.assertEqual(self.take("c").stdout.strip().splitlines()[-1], "fakehost/1")

    def test_reserved_pair_takes_only_its_person_until_idle(self) -> None:
        self.ok("a", "pair", "reserve", "fakehost/1", "aziz", "4")
        # Another agent skips the reserved pair, and with the other pair held it gets none.
        self.assertEqual(self.ok("b", "pair", "take").splitlines()[-1], "fakehost/2")
        refused = self.take("c")
        self.assertNotEqual(refused.returncode, 0)
        # Aziz and his agents (aziz/...) take it.
        self.assertEqual(self.ok("c", "pair", "take", IOS_LIVE_OWNER="aziz/agent-1").splitlines()[-1], "fakehost/1")
        self.ok("c", "pair", "release", "--keep", IOS_LIVE_OWNER="aziz/agent-1")
        # Idle past IDLE_H (the reservation is backdated), it is shared.
        res = self.host_home / "ios-live" / "pairs" / "1" / "reserved.json"
        doc = json.loads(res.read_text())
        doc["since"] = int(time.time()) - 5 * 3600
        res.write_text(json.dumps(doc))
        log = self.host_home / "ios-live" / "leases.jsonl"
        log.write_text("\n".join(line for line in log.read_text().splitlines() if '"pair/1"' not in line) + "\n")
        self.assertEqual(self.ok("a", "pair", "take").splitlines()[-1], "fakehost/1")
        self.assertIn('"reserved_for": "aziz"', self.ok("a", "pair", "list"))


if __name__ == "__main__":
    sys.exit(unittest.main())
