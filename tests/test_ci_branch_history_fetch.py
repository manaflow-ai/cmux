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
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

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
                    "promote-production", "rollback-production", "chief-off-production"],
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
                             check=True, capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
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

    def test_fetch_also_brings_an_off_branch_commit_in_the_same_fetch(self):
        _git(self.up, "checkout", "-q", "-b", "pr")
        head = self.commit(9)
        _git(self.up, "checkout", "-q", "main")
        self.commit(5)
        self.checkout_tip()
        env = dict(os.environ, GIT_TRACE="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", FETCH_ALSO=head)
        out = subprocess.run(["bash", str(ROOT / "scripts" / "ci" / "fetch_branch_history.sh"), "main", str(self.ws)],
                             check=True, capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stderr.count("built-in: git fetch"), 1, out.stderr)
        self.assert_complete()
        self.assertEqual(_git(self.ws, "cat-file", "-t", head), "commit")

    def test_fetch_also_refuses_a_non_commit_id(self):
        env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1", FETCH_ALSO="main; rm")
        out = subprocess.run(["bash", str(ROOT / "scripts" / "ci" / "fetch_branch_history.sh"), "main", str(self.ws)],
                             capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
        self.assertEqual(out.returncode, 2)


class IosVerifyOneFetch(unittest.TestCase):
    """cmux ios verify fetches feat-cmux-next and the PR head in one fetch, after the passing-record skip.

    Two fetches were two negotiations with github.com: 35 s + 31 s of a 166 s mean job (20 jobs, 2026-12-01
    01:4xZ), at ~2,000 jobs a day."""

    def test_one_fetch_after_the_record_skip(self):
        steps = yaml.safe_load((WORKFLOWS / "cmux-next-ios-verify-auto.yml").read_text())["jobs"]["verify-fleet"]["steps"]
        runs = [s.get("run") or "" for s in steps]
        fetches = [i for i, r in enumerate(runs) if "fetch_branch_history.sh" in r]
        self.assertEqual(len(fetches), 1)
        self.assertIn('FETCH_ALSO="$SHA"', runs[fetches[0]])
        self.assertIn('FETCH_AUTH_HEADER="$auth"', runs[fetches[0]])
        self.assertEqual([i for i, r in enumerate(runs) if " fetch " in r], [])
        proved = [i for i, s in enumerate(steps) if s.get("id") == "proved"][0]
        self.assertGreater(fetches[0], proved)
        self.assertEqual(steps[fetches[0]]["if"], "${{ steps.proved.outputs.go == 'true' }}")
        checkouts = [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith("actions/checkout@")]
        self.assertNotIn("fetch-depth", steps[checkouts[0]].get("with") or {})


if __name__ == "__main__":
    unittest.main()
