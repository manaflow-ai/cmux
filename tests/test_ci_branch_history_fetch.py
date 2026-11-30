#!/usr/bin/env python3
"""Jobs that need ancestry fetch one branch's history, not checkout's fetch-depth 0 of every ref.

On 2026-11-23 actions/checkout's fetch-depth 0 (+refs/heads/* and +refs/tags/*, 80,000+ refs) stalled under
1000 B/s and failed on all three tries in browser-host release (job 137965629300), the Cloudflare relay plan
(137746568589) and the web bundle publish (137969522125). These jobs check out the tip and run
scripts/ci/fetch_branch_history.sh instead.
"""
import os
import pathlib
import subprocess
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parent.parent
WORKFLOWS = ROOT / ".github" / "workflows"
JOBS = {
    "cmux-browser-host-release.yml": ["version"],
    "cloudflare-relay.yml": ["plan", "deploy-staging", "deploy-production"],
    "cmux-next-web-bundle-publish.yml": ["build"],
    # The same failure in the backend deploy on 2026-11-23 and 24: deploy-staging (jobs 138123838319, 138095039278)
    # and deploy-dashboard-staging (137939866003), so a merged console fix did not reach staging.
    # And in the production promote on 2026-11-24: promote-production 138367811946 picked 3bbe7dc (the
    # owner.state_full sign-in fix every production Cloud probe was failing on) and died in checkout.
    "backend.yml": ["deploy-staging", "deploy-dashboard-staging", "deploy-development", "promote-gates",
                    "promote-production", "rollback-production", "chief-off-production", "journey-production"],
}


class BranchHistoryFetch(unittest.TestCase):
    def test_jobs_fetch_one_branch_after_a_tip_checkout(self):
        for name, jobs in JOBS.items():
            wf = yaml.safe_load((WORKFLOWS / name).read_text())
            for job in jobs:
                steps = wf["jobs"][job]["steps"]
                for s in steps:
                    if str(s.get("uses", "")).startswith("actions/checkout@"):
                        self.assertNotIn("fetch-depth", s.get("with") or {}, f"{name}:{job}")
                fetches = [i for i, s in enumerate(steps) if "scripts/ci/fetch_branch_history.sh feat-cmux-next" in (s.get("run") or "")]
                self.assertTrue(fetches, f"{name}:{job} does not fetch feat-cmux-next's history")
                checkouts = [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")]
                self.assertGreater(fetches[0], checkouts[0], f"{name}:{job}")

    def test_the_migrations_push_guard_fetches_two_commits_not_every_ref(self):
        # The guard compares the pushed tree with the previous head's and needs no ancestry. Its checkout's
        # fetch-depth 0 failed the same way (jobs 138141296796, 138140836520), and the production promote's G1
        # needs this job green. The commits come whole: its lints read the previous head's files with `git show`
        # and count an unreadable file as absent, so a blob filter could pass a changed migration.
        steps = yaml.safe_load((WORKFLOWS / "backend.yml").read_text())["jobs"]["migrations-push-guard"]["steps"]
        checkouts = [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")]
        self.assertNotIn("fetch-depth", steps[checkouts[0]].get("with") or {})
        self.assertNotIn("filter", steps[checkouts[0]].get("with") or {})
        fetches = [i for i, s in enumerate(steps) if "--depth=1 origin" in (s.get("run") or "")]
        self.assertEqual(len(fetches), 1)
        run = steps[fetches[0]]["run"]
        self.assertEqual(steps[fetches[0]]["env"], {"BEFORE": "${{ github.event.before }}"})
        self.assertIn('fetch_one "+refs/heads/feat-cmux-next:refs/remotes/origin/feat-cmux-next"', run)
        self.assertIn('fetch_one "$BEFORE"', run)
        self.assertIn("--no-tags", run)
        # A reused workspace can carry a configured blob filter; --no-filter overrides it.
        self.assertIn("fetch --no-filter ", run)
        self.assertNotIn("--filter", run)
        self.assertNotIn("|| true", run)
        guards = [i for i, s in enumerate(steps) if "git diff --name-status" in (s.get("run") or "")]
        self.assertTrue(checkouts[0] < fetches[0] < guards[0])

    def test_script_fetches_one_branch_blobless_with_retries(self):
        lines = (ROOT / "scripts" / "ci" / "fetch_branch_history.sh").read_text().splitlines()
        text = "\n".join(line for line in lines if not line.lstrip().startswith("#"))
        self.assertIn("--no-tags", text)
        self.assertIn("--filter=blob:none", text)
        self.assertIn("for try in 1 2 3", text)
        self.assertIn('"+refs/heads/$branch:refs/remotes/origin/$branch"', text)
        self.assertNotIn("refs/heads/*", text)


def _git(cwd, *args):
    env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
               GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    return subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True, text=True, env=env).stdout.strip()


class ReusedWorkspaceFetch(unittest.TestCase):
    """A reused pool workspace that already holds the branch's history is not downloaded again.

    actions/checkout's depth-1 fetch writes the tip into .git/shallow even when its parents are all present,
    so every cmux ios verify job on the fleet Macs ran --unshallow and fetched feat-cmux-next's whole history
    (56 s of a 2.7 min job, job 141601787403, 2026-11-30).
    """

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        root = pathlib.Path(self.tmp.name)
        self.up, self.ws = root / "up", root / "ws"
        self.up.mkdir()
        _git(self.up, "init", "-q", "-b", "main")
        _git(self.up, "config", "uploadpack.allowFilter", "true")
        _git(self.up, "config", "uploadpack.allowAnySHA1InWant", "true")
        for i in range(5):
            self.commit(i)
        _git(root, "clone", "-q", "--no-local", f"file://{self.up}", str(self.ws))

    def tearDown(self):
        self.tmp.cleanup()

    def commit(self, i):
        (self.up / "f").write_text(str(i))
        _git(self.up, "add", "f")
        _git(self.up, "commit", "-qm", f"c{i}")
        return _git(self.up, "rev-parse", "HEAD")

    def checkout_tip(self):
        tip = _git(self.up, "rev-parse", "HEAD")
        _git(self.ws, "fetch", "-q", "--no-tags", "--depth=1", "origin", f"+{tip}:refs/remotes/origin/main")

    def run_script(self):
        env = dict(os.environ, GIT_TRACE="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        out = subprocess.run(["bash", str(ROOT / "scripts" / "ci" / "fetch_branch_history.sh"), "main", str(self.ws)],
                             check=True, capture_output=True, text=True, env=env)
        return out.stderr

    def assert_complete(self):
        self.assertEqual(_git(self.ws, "rev-parse", "--is-shallow-repository"), "false")
        self.assertEqual(_git(self.ws, "rev-list", "--count", "origin/main"), _git(self.up, "rev-list", "--count", "HEAD"))

    def test_a_tip_whose_parent_is_here_drops_the_stale_boundary_and_fetches_incrementally(self):
        self.commit(5)
        self.checkout_tip()
        self.assertEqual(_git(self.ws, "rev-parse", "--is-shallow-repository"), "true")
        trace = self.run_script()
        self.assertNotIn("--unshallow", trace)
        self.assert_complete()

    def test_a_tip_whose_parent_is_missing_still_unshallows(self):
        self.commit(5)
        self.commit(6)
        self.checkout_tip()
        trace = self.run_script()
        self.assertIn("--unshallow", trace)
        self.assert_complete()

    def test_a_fresh_shallow_clone_still_unshallows(self):
        fresh = pathlib.Path(self.tmp.name) / "fresh"
        _git(self.tmp.name, "clone", "-q", "--no-local", "--depth=1", f"file://{self.up}", str(fresh))
        self.ws = fresh
        trace = self.run_script()
        self.assertIn("--unshallow", trace)
        self.assert_complete()


if __name__ == "__main__":
    unittest.main()
