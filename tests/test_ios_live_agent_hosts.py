#!/usr/bin/env python3
"""scripts/ios-live/ios-live never sends a slot, build or test to an agent host.

Regression (2026-12-14): the ios pool list named an agent session host, so `cmux ios verify` put two test shards'
slots there and their DerivedData took its free disk from 81 to 6 GiB in an hour. The fleet registry's role (`runs`
names agent-host or session-host) decides, not a list in the script. A fake `reach` records each host it is asked
for and answers nothing, so no host is touched.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "scripts" / "ios-live"
DROP = ("IOS_LIVE_HOST", "IOS_LIVE_AT", "IOS_LIVE_OWNER", "IOS_LIVE_PERSON", "IOS_LIVE_SLOTS_PER_HOST")


class IosLiveAgentHosts(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-agent-hosts-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        self.log = self.tmp / "reach.log"
        (bin_dir / "reach").write_text('#!/usr/bin/env bash\necho "$1" >>"$FAKE_REACH_LOG"\nexit 1\n')
        (bin_dir / "reach").chmod(0o755)
        repo = self.tmp / "repo"
        shutil.copytree(SRC, repo / "scripts" / "ios-live")
        genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                    GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_NOSYSTEM="1")
        for cmd in (["init", "-q", "-b", "feat-cmux-next", str(repo)], ["-C", str(repo), "add", "-A"],
                    ["-C", str(repo), "commit", "-q", "-m", "ios-live"],
                    ["-C", str(repo), "update-ref", "refs/remotes/origin/feat-cmux-next", "HEAD"]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        self.client = repo / "scripts" / "ios-live" / "ios-live"
        self.registry = self.tmp / "fleet-registry.json"
        self.registry.write_text(json.dumps({"machines": {
            "agentbox": {"runs": ["agent-host", "remote-canary"]},
            "sessionbox": {"runs": ["session-host"]},
            "cibox": {"runs": ["ci-runner"]},
        }}))
        home = self.tmp / "home"
        home.mkdir()
        self.env = {k: v for k, v in os.environ.items() if k not in DROP}
        self.env.update(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", HOME=str(home),
                        XDG_CACHE_HOME=str(self.tmp / "cache"), FAKE_REACH_LOG=str(self.log),
                        IOS_LIVE_FLEET_REGISTRY=str(self.registry), IOS_LIVE_OWNER="t/owner",
                        IOS_LIVE_REPO_URL="file:///nonexistent")

    def run_client(self, hosts: str, *args: str) -> subprocess.CompletedProcess:
        env = dict(self.env, IOS_LIVE_HOSTS=hosts)
        return subprocess.run(["bash", str(self.client), *args], env=env, capture_output=True, text=True,
                              timeout=120, cwd=str(self.tmp))

    def asked(self) -> list[str]:
        return self.log.read_text().split() if self.log.exists() else []

    def test_lease_take_skips_agent_hosts(self) -> None:
        r = self.run_client("agentbox,cibox,sessionbox", "lease", "take")
        self.assertNotEqual(r.returncode, 0, r.stderr)  # the fake reach answers nothing
        asked = self.asked()
        self.assertIn("cibox", asked, r.stderr)
        self.assertNotIn("agentbox", asked, r.stderr)
        self.assertNotIn("sessionbox", asked, r.stderr)

    def test_only_agent_hosts_is_refused_without_a_call(self) -> None:
        r = self.run_client("agentbox,sessionbox", "slots")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("agent host", r.stderr)
        self.assertEqual(self.asked(), [])

    def test_no_registry_keeps_the_list(self) -> None:
        self.env["IOS_LIVE_FLEET_REGISTRY"] = str(self.tmp / "missing.json")
        r = self.run_client("agentbox,cibox", "slots")
        self.assertNotEqual(r.returncode, 0, r.stderr)
        self.assertEqual(sorted(set(self.asked())), ["agentbox", "cibox"], r.stderr)


if __name__ == "__main__":
    unittest.main()
