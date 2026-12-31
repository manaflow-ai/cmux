#!/usr/bin/env python3
"""Execute the real warm-checkout script against isolated local Git mirrors."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/ci/nightly-steps/warm-checkout.sh"


class WarmCheckoutFaults(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(prefix="cmux-warm-checkout-")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.origin = self.root / "origin"
        self.mirror = self.root / "mirrors" / "cmux.git"
        self.ws = self.root / "workspace"
        self.temp = self.root / "runner"
        self.home = self.root / "home"
        for d in (self.origin, self.mirror.parent, self.ws, self.temp, self.home):
            d.mkdir()
        # Copy the real script alone; the independent CI overlay relay is outside
        # this fixture's boundary. The script's own local Git checks still execute.
        self.script = self.root / "warm-checkout.sh"
        shutil.copyfile(SCRIPT, self.script)
        wf = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text())
        self.assertTrue(any("warm-checkout.sh" in str(s.get("run", ""))
                            for s in wf["jobs"]["nightly-next-one"]["steps"]),
                        "the fixture must exercise a script used by the live workflow")
        self.env = {**os.environ, "HOME": str(self.home),
                    "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                    "GIT_ALLOW_PROTOCOL": "file", "GIT_TERMINAL_PROMPT": "0"}
        self.git(self.origin, "init", "-q")
        (self.origin / "version").write_text("old\n")
        self.git(self.origin, "add", "version")
        self.git(self.origin, "commit", "-qm", "old")
        self.old = self.git(self.origin, "rev-parse", "HEAD")
        self.git(self.root, "clone", "-q", "--bare", str(self.origin), str(self.mirror))
        (self.mirror / "glaeda-verified").touch()
        (self.origin / "version").write_text("new\n")
        self.git(self.origin, "commit", "-qam", "new")
        self.new = self.git(self.origin, "rev-parse", "HEAD")

    def git(self, cwd, *args):
        done = subprocess.run(
            ["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
             "-c", "commit.gpgsign=false", "-C", str(cwd), *args],
            env=self.env, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=8,
        )
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        return done.stdout.strip()

    def checkout(self, sha, *, token="fixture", origin=None):
        env = {**self.env, "GITHUB_WORKSPACE": str(self.ws), "RUNNER_TEMP": str(self.temp),
               "BUILD_SHA": sha, "WORKFLOW_SHA": sha,
               "REPO_URL": (origin or self.origin).as_uri(),
               "GITHUB_SERVER_URL": "https://fixture.invalid",
               "GITHUB_REPOSITORY": "fixture/local", "FETCH_TOKEN": token,
               "GLAEDA_GIT_MIRROR_DIR": str(self.mirror.parent),
               "GLAEDA_GIT_MIRROR_TOOL": str(self.root / "absent-tool"),
               "CHECKOUT_MIRROR_WAIT_SECONDS": "0", "CHECKOUT_FETCH_BACKOFF_SECONDS": "0",
               "GITHUB_STEP_SUMMARY": str(self.temp / "summary")}
        return subprocess.run(["bash", str(self.script)], cwd=self.ws, env=env,
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=15)

    def test_cold_workspace_uses_verified_mirror(self):
        out = self.checkout(self.old, token="", origin=self.root / "absent-origin")
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(self.git(self.ws, "rev-parse", "HEAD"), self.old)
        self.assertIn("source=mirror", out.stdout)

    def test_stale_mirror_falls_back_to_exact_origin_commit(self):
        out = self.checkout(self.new)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        self.assertEqual(self.git(self.ws, "rev-parse", "HEAD"), self.new)
        self.assertEqual((self.ws / "version").read_text(), "new\n")
        self.assertIn("source=github", out.stdout)

    def test_stale_mirror_without_token_refuses_existing_old_head(self):
        old = self.checkout(self.old)
        self.assertEqual(old.returncode, 0, old.stdout + old.stderr)
        out = self.checkout(self.new, token="")
        self.assertNotEqual(out.returncode, 0, out.stdout)
        self.assertIn("no token", out.stdout)
        self.assertEqual(self.git(self.ws, "rev-parse", "HEAD"), self.old)
        self.assertNotIn("fetched " + self.new, out.stdout)

    def test_repair_pending_mirror_cannot_be_borrowed(self):
        (self.mirror / "glaeda-repair-pending").touch()
        out = self.checkout(self.old, token="", origin=self.root / "absent-origin")
        self.assertNotEqual(out.returncode, 0, out.stdout)
        self.assertIn("no token", out.stdout)
        self.assertFalse((self.ws / ".git/objects/info/alternates").exists())
        self.assertFalse((self.ws / "version").exists())


if __name__ == "__main__":
    unittest.main()
