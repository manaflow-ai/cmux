"""nightly.yml's cmux-infra overlay step (&ci-infra-scripts) never stops a job on a refused CI_INFRA_READ_TOKEN.

CI_INFRA_READ_TOKEN is a 1 h App token the key home pushes. Jobs that start late in their run (retry-nightly-next,
report-nightly-failure, shadow-release-publisher: about 50 min after decide) read it expired, and every one of them
failed with "fatal: could not read Username for 'https://github.com'" then "could not resolve cmux-infra
refs/heads/ci-stable" (run 48409134344, six jobs on two hosts). The step now names the refusal and lays the same tree
from cmux's public ci-infra/stable branch (cmux-infra publish_stable.py, which carries .cmux-infra-sha), over the job's
own token. Pattern page: cmuxterm-hq docs/handbook/pre-minted-token-expires-before-a-late-job.md.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

NIGHTLY = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "nightly.yml"


def overlay_body() -> str:
    text = NIGHTLY.read_text()
    start = text.index("- &ci-infra-scripts")
    run = text.index("run: |\n", start)
    end = text.index("scripts/ci laid over $n checkout(s)", run)
    return text[run:end]


class LateJobOverlay(unittest.TestCase):
    def setUp(self) -> None:
        self.body = overlay_body()

    def test_no_git_call_waits_on_a_username_prompt(self) -> None:
        self.assertIn("export GIT_TERMINAL_PROMPT=0", self.body)

    def test_a_refused_token_takes_the_public_route_not_a_bare_failure(self) -> None:
        self.assertNotIn('fail "could not resolve cmux-infra $ref"', self.body)
        self.assertNotIn('fail "no CI_INFRA_READ_TOKEN', self.body)
        self.assertNotIn('fail "fetching cmux-infra $sha failed"', self.body)
        self.assertIn('public_route "$(refused "$work/lsr.err")"', self.body)
        self.assertIn('public_route "no CI_INFRA_READ_TOKEN', self.body)
        self.assertIn('public_route "fetching cmux-infra $sha failed after its retries"', self.body)

    def test_the_refusal_is_named(self) -> None:
        self.assertRegex(self.body, r"could not read Username\|")
        self.assertIn("github.com refused CI_INFRA_READ_TOKEN (expired", self.body)

    def test_the_public_route_is_cmux_own_published_branch_never_a_pull_requests(self) -> None:
        self.assertIn("https://github.com/manaflow-ai/cmux.git", self.body)
        self.assertIn("eager \"public fetch\" refs/heads/ci-infra/stable", self.body)
        self.assertIn(".cmux-infra-sha", self.body)
        self.assertNotRegex(self.body, r"github\.(head_ref|event\.pull_request)")
        # The public route serves ci-stable only; a frozen sha stays cmux-infra's.
        self.assertIn('[ "$ref" = refs/heads/ci-stable ] || fail', self.body)
        # It runs on the job's own git config, never CI_INFRA_READ_TOKEN.
        public = self.body[self.body.index("public_route() {"):self.body.index("refused() {")]
        self.assertNotIn("$auth", public)
        self.assertIn("GIT_CONFIG_COUNT=$job_git_count", public)


def overlay_run() -> str:
    """The step's whole run: body, as bash runs it."""
    sys.path.insert(0, str(NIGHTLY.parents[2] / "scripts" / "ci" / "_vendor"))
    import yaml  # noqa: PLC0415

    def walk(node):
        if isinstance(node, dict):
            if str(node.get("name", "")).startswith("Run cmux-infra's CI scripts at ci-stable"):
                yield node["run"]
            for v in node.values():
                yield from walk(v)
        elif isinstance(node, list):
            for v in node:
                yield from walk(v)

    return next(walk(yaml.safe_load(NIGHTLY.read_text())))


class StalledFetchStillLaysTheTree(unittest.TestCase):
    """Run 48429980608: a lazy promisor blob fetch at checkout stalled ("curl 28 Operation too slow ... could not fetch
    2f1b8e15 from promisor remote") and nothing retried it. Each fetch is now capped and retried, the blobs come in one
    batch before checkout, and checkout never fetches lazily. A git that stalls one fetch still lays the tree."""

    def lay(self, stall_at: int):
        tmp = Path(tempfile.mkdtemp())
        real = shutil.which("git")
        src = tmp / "src"
        (src / "cmux/scripts/ci").mkdir(parents=True)
        (src / "cmux/scripts/ci/a.sh").write_text("new\n")
        (src / "other.txt").write_text("not laid\n")
        g = lambda *a, cwd=src: subprocess.run([real, *a], cwd=cwd, check=True, capture_output=True, text=True)  # noqa: E731
        g("init", "-q", "-b", "ci-stable")
        g("-c", "user.name=t", "-c", "user.email=t@t", "add", "-A")
        g("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x")
        sha = g("rev-parse", "HEAD").stdout.strip()
        g("config", "uploadpack.allowFilter", "true")
        g("config", "uploadpack.allowAnySHA1InWant", "true")
        ws = tmp / "ws"
        (ws / "scripts/ci").mkdir(parents=True)
        (ws / "scripts/ci/a.sh").write_text("old\n")
        (tmp / "rt").mkdir()
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "git").write_text(
            "#!/bin/bash\n"
            f'if [[ " $* " == *" fetch "* ]]; then n=$(( $(cat {tmp}/n 2>/dev/null || echo 0) + 1 )); echo $n > {tmp}/n\n'
            f'  [ "$n" = {stall_at} ] && exec sleep 60; fi\n'
            f'exec {real} -c protocol.file.allow=always -c url.file://{src}.insteadOf=https://github.com/manaflow-ai/cmux-infra.git "$@"\n')
        (bin_dir / "git").chmod(0o755)
        start = time.monotonic()
        r = subprocess.run(["bash", "-c", overlay_run()], capture_output=True, text=True, timeout=90,
                           env={"PATH": f"{bin_dir}:{os.environ['PATH']}", "HOME": str(tmp), "GITHUB_WORKSPACE": str(ws),
                                "RUNNER_TEMP": str(tmp / "rt"), "GITHUB_ENV": str(tmp / "env"),
                                "GITHUB_STEP_SUMMARY": str(tmp / "sum"), "CI_INFRA_TOKEN": "t", "CI_INFRA_PIN": "",
                                "CI_INFRA_FETCH_CAP_S": "4"})
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertLess(time.monotonic() - start, 40, r.stderr)
        self.assertIn("stalled past", r.stderr)
        self.assertNotIn("public ci-infra/stable", r.stdout + r.stderr)
        self.assertEqual((ws / "scripts/ci/a.sh").read_text(), "new\n")
        self.assertIn(f"CI_INFRA_SHA={sha}", (tmp / "env").read_text())

    def test_stalled_tree_fetch_is_retried(self):
        self.lay(stall_at=1)

    def test_stalled_blob_fetch_is_retried(self):
        self.lay(stall_at=2)

    def test_checkout_never_fetches_lazily(self):
        body = overlay_run()
        self.assertIn("remote.origin.promisor false", body)
        self.assertIn("--no-write-fetch-head --filter=blob:none --refetch origin $oids", body)
        self.assertNotIn("g checkout -q --detach FETCH_HEAD", body)


if __name__ == "__main__":
    unittest.main()
