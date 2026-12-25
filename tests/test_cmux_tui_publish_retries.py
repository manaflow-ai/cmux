#!/usr/bin/env python3
"""A transient GitHub or R2 hiccup never leaves a cmux-tui tree unpublished.

Nightly-next promotion needs a published cmux-tui tree (request-nightly-next.sh),
so a failed publish run holds the NEXT nightly back until a later commit's
tree publishes. On 2026-10-26 promotions stopped from 18:42 to 19:44 UTC:
- runs 40376958903 and 40380418761 failed in actions/attest-build-provenance
  with "API rate limit exceeded for installation" (the hourly budget other
  workflows had spent);
- run 40376958903's publish-tree timed out after 120 s on a 40 MB companion,
  with no retry.
Run 40422130372 (2026-10-27) then failed both tries of a single retry 4 s
apart: its core budget had calls left, so the refusal was GitHub's secondary
limit. The attestation is now tried four times, and the last try must pass.
Each failed try backs off through scripts/ci/gh_budget_wait.sh --backoff-probe:
owner run 41017791425 (2026-10-30) spent its fixed 60, 120 and 240 s while the
limit still held, so the backoff now reads the attestations API with the same
token and waits for the reset each refusal names until GitHub answers it, within
50 minutes in all. The job timeouts leave room for that wait.
publish-tree's reads go straight to R2 (scripts/ci/upload-r2-object.py
--download-to), which retries a dropped, stalled or 5xx read and exits 22 on a
404: run 40670486094 lost the tree to one HTTP/2 reset from files.cmux.com
(curl exit 92), a transfer error curl's --retry never retries. The step's
verification reads the public URLs, and reads a transfer error again from a
fresh URL. (A short remote read during manifest verification is retried in
verify_published_manifest.py; its unit tests cover that.)
"""

import json
import os
import re
import subprocess
import sys
import copy
import functools
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
ATTEST = "actions/attest-build-provenance@"


@functools.lru_cache(maxsize=1)
def _load_cached() -> dict:
    return _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))


def load() -> dict:
    return copy.deepcopy(_load_cached())


class PublishRetries(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = load()["jobs"]

    def test_attestation_retries_with_backoff(self) -> None:
        for job_name in ("publish", "publish-windows"):
            steps = self.jobs[job_name]["steps"]
            attests = [i for i, s in enumerate(steps) if str(s.get("uses", "")).startswith(ATTEST)]
            self.assertEqual(len(attests), 4, f"{job_name}: expected four attestation tries")
            tries = [steps[i] for i in attests]
            first, last = tries[0], tries[-1]
            self.assertIsNone(first.get("if"), f"{job_name}: the first try always runs")
            for earlier, later, index in zip(tries, tries[1:], range(1, len(tries))):
                self.assertEqual(earlier.get("with"), later.get("with"), f"{job_name}: every try attests the same subjects")
                self.assertTrue(earlier.get("continue-on-error"), f"{job_name}: a try before the last must not fail the job")
                step_id = earlier.get("id")
                self.assertTrue(step_id, f"{job_name}: an attestation try before the last needs an id")
                gate = f"steps.{step_id}.outcome == 'failure'"
                self.assertEqual(later.get("if"), gate, f"{job_name}: a try runs only after the one before it failed")
                between = steps[attests[index - 1] + 1 : attests[index]]
                self.assertEqual(len(between), 1, f"{job_name}: exactly one backoff sits between two tries")
                backoff = between[0]
                self.assertEqual(backoff.get("if"), gate)
                # Each backoff waits until GitHub stops refusing a read of the attestations API (owner run
                # 41017791425, 2026-10-30: a fixed 60/120/240 s ran out while the limit still held).
                self.assertRegex(str(backoff.get("run", "")), rf'gh_budget_wait\.sh --backoff-probe {index} "\$ATTEST_PROBE"')
                env = backoff.get("env", {})
                # Without a token the backoff cannot read the reset and the next try hits the same limit.
                # It reads the budget of the token the next try writes with (the job's, or the release App's when
                # minted: runs 48113865697 and 48118686758, 2026-12-08, waited 12 min on a GITHUB_TOKEN budget).
                self.assertEqual(env.get("GH_TOKEN"), later["with"].get("github-token", "${{ github.token }}"),
                                 f"{job_name}: the backoff reads the budget of the token the next try uses")
                self.assertTrue(env["GH_TOKEN"].endswith("github.token }}"), f"{job_name}: with no other token, the job's")
                self.assertRegex(env.get("ATTEST_PROBE", ""), r"^repos/\$\{\{ github\.repository \}\}/attestations/sha256:[0-9a-f]{64}$",
                                 f"{job_name}: the probe reads the attestations API, the refused write's own API")
                cap = int(env.get("GH_BUDGET_WAIT_MAX_SECONDS", "3600"))
                self.assertGreaterEqual(cap, 30 * 60, f"{job_name}: the backoffs outlast a limit that holds past 15 minutes")
            self.assertFalse(last.get("continue-on-error"), f"{job_name}: the last try must pass; nothing ships without provenance")
            token = first["with"].get("github-token")
            if token and "steps." in token:
                minted = token.split("steps.", 1)[1].split(".", 1)[0]
                mint = next(s for s in steps[: attests[0]] if s.get("id") == minted)
                self.assertTrue(mint.get("continue-on-error"), f"{job_name}: a failed mint falls back to the job's token")
                self.assertEqual(mint["with"].get("permission-attestations"), "write", f"{job_name}: the mint asks only for attestations")
                self.assertEqual([k for k in mint["with"] if k.startswith("permission-")], ["permission-attestations"])
            self.assertGreaterEqual(
                int(self.jobs[job_name]["timeout-minutes"]) * 60, 15 * 60 + cap + 5 * 60,
                f"{job_name}: the timeout must leave room for the work plus every second the backoffs may wait",
            )

    def step(self, name: str) -> str:
        for step in self.jobs["publish-tree"]["steps"]:
            if step.get("name") == name:
                return str(step["run"])
        raise AssertionError(f"publish-tree has no step {name!r}")

    def test_publish_tree_reads_from_r2_with_retries(self) -> None:
        script = self.step("Publish the complete tree with the trusted helper")
        fetch = re.search(r"^\s*fetch\(\) \{\n(.*?)\n\s*\}$", script, re.M | re.S)
        self.assertIsNotNone(fetch, "publish-tree defines fetch()")
        body = fetch.group(1)
        self.assertIn("scripts/ci/upload-r2-object.py", body, "fetch reads through the R2 API, as the uploads go")
        self.assertIn("--download-to", body)
        self.assertNotIn("curl", body, "files.cmux.com resets and stalls reads (run 40670486094, #26752)")
        uploader = (ROOT / "scripts/ci/upload-r2-object.py").read_text(encoding="utf-8")
        attempts = int(re.search(r'"CMUX_R2_UPLOAD_ATTEMPTS", "(\d+)"', uploader).group(1))
        delay = float(re.search(r'"CMUX_R2_UPLOAD_RETRY_DELAY", "([\d.]+)"', uploader).group(1))
        self.assertNotIn("CMUX_R2_UPLOAD_ATTEMPTS=", body, "fetch keeps the downloader's retries")
        self.assertGreaterEqual(attempts, 3, "a dropped read is read again")
        deadline = int(re.search(r"CMUX_R2_DOWNLOAD_ATTEMPT_SECONDS=(\d+)", body).group(1))
        self.assertGreaterEqual(deadline, 60, "a 100 MB companion needs time to read")
        one_fetch = attempts * deadline + sum(delay * n for n in range(1, attempts))
        # publish-tree-windows runs publish-tree's steps; both must outlast one fetch's full retry budget.
        for job_name in ("publish-tree", "publish-tree-windows"):
            self.assertGreater(
                int(self.jobs[job_name]["timeout-minutes"]) * 60, one_fetch,
                f"{job_name}: its timeout cuts one fetch's retries ({one_fetch:g} s) short",
            )

    def test_publish_tree_takes_only_a_404_for_an_absent_object(self) -> None:
        script = self.step("Publish the complete tree with the trusted helper")
        optional = re.search(r"^\s*fetch_optional\(\) \{\n(.*?)\n\s*\}$", script, re.M | re.S)
        self.assertIsNotNone(optional, "publish-tree defines fetch_optional()")
        self.assertRegex(optional.group(1), r"22\) return 1 ;;", "a 404 (exit 22) reads as absent")
        self.assertRegex(optional.group(1), r'exit "\$status"', "any other failure fails the step")
        self.assertRegex(script, r'if fetch_optional "\$base/source\.json" tree/source\.json; then',
                         "source.json decides a first publication")
        self.assertNotRegex(script, r"\bfetch \"[^\n]*2>/dev/null",
                            "a failed read hidden behind 2>/dev/null passes for an absent object")

    # Plays one planned answer per curl call: (curl exit, HTTP code, bytes it
    # writes). It honours -o, -C - (resume from the file's size, appending) and
    # -w '%{http_code}', and logs each URL with the offset it resumed from.
    FAKE_CURL = r"""#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
out = args[args.index("-o") + 1]
url = next(a for a in args if a.startswith("https://"))
resume = "-C" in args and args[args.index("-C") + 1] == "-"
offset = os.path.getsize(out) if resume and os.path.exists(out) else 0
log = os.environ["FAKE_LOG"]
calls = open(log).read().splitlines() if os.path.exists(log) else []
open(log, "a").write(f"{url} {offset}\n")
plan = json.loads(os.environ["FAKE_PLAN"])
status, code, size = plan[len(calls)] if len(calls) < len(plan) else (0, 200, -1)
payload = bytes(range(256)) * 4
body = payload[offset:] if size < 0 else payload[offset:offset + size]
if status == 0 or (status != 22 and status != 33):
    with open(out, "ab" if offset else "wb") as f:
        f.write(body)
sys.stdout.write(str(code))
sys.exit(status)
"""

    def run_get(self, plan: list[tuple[int, int, int]]) -> tuple[int, list[tuple[str, int]], bytes | None, str]:
        script = self.step("Verify the tree publication")
        get = re.search(r"^get\(\) \{\n.*?^\}\n", script, re.M | re.S)
        self.assertIsNotNone(get, "the verification defines get()")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "curl").write_text(self.FAKE_CURL)
            (root / "sleep").write_text("#!/bin/sh\nexit 0\n")
            for name in ("curl", "sleep"):
                (root / name).chmod(0o755)
            out = root / "out"
            out.write_bytes(b"stale bytes of an earlier read")
            log = root / "log"
            result = subprocess.run(
                ["bash", "-c", f'set -euo pipefail\n{get.group(0)}\nstatus=0\nget https://files.example/x "{out}" || status=$?\nexit "$status"'],
                env={**os.environ, "PATH": f"{root}:{os.environ['PATH']}", "FAKE_LOG": str(log),
                     "FAKE_PLAN": json.dumps(plan), "GITHUB_RUN_ID": "7"},
                capture_output=True, text=True, stdin=subprocess.DEVNULL
            )
            reads = [(line.rsplit(" ", 1)[0], int(line.rsplit(" ", 1)[1])) for line in log.read_text().splitlines()]
            self.assertEqual(len({url for url, _ in reads}), len(reads), "every read again goes to a fresh URL")
            return result.returncode, reads, out.read_bytes() if out.exists() else None, result.stderr

    PAYLOAD = bytes(range(256)) * 4

    def test_verification_resumes_a_reset_read_from_a_fresh_url(self) -> None:
        """Run 40670486094: an HTTP/2 reset (curl exit 92) part way through a companion."""
        code, reads, body, err = self.run_get([(92, 200, 600)])
        self.assertEqual(code, 0, err)
        self.assertEqual([offset for _, offset in reads], [0, 600], "the second read asks only for the rest")
        self.assertEqual(body, self.PAYLOAD)

    def test_verification_takes_only_a_404_for_absent(self) -> None:
        code, reads, body, err = self.run_get([(22, 404, 0)])
        self.assertEqual((code, len(reads), body), (22, 1, None), err)
        for http in (403, 410):
            with self.subTest(http=http):
                code, reads, _, err = self.run_get([(22, http, 0)])
                self.assertEqual((code, len(reads)), (1, 1), err)
        # A 5xx or 429 that outlasts curl's own retries is read again, never "absent".
        for http in (500, 503, 429):
            with self.subTest(http=http):
                code, reads, body, err = self.run_get([(22, http, 0), (0, 200, -1)])
                self.assertEqual((code, len(reads), body), (0, 2, self.PAYLOAD), err)
        code, reads, _, err = self.run_get([(22, 503, 0)] * 5)
        self.assertEqual((code, len(reads)), (1, 3), err)

    def test_verification_keeps_reading_a_trickle_that_makes_progress(self) -> None:
        """files.cmux.com has served 4-35 KB/s (#26752): a read cut at its limit
        that brought bytes is progress, so a slow edge is not three strikes."""
        code, reads, body, err = self.run_get([(28, 200, 100)] * 8)
        self.assertEqual(code, 0, err)
        self.assertEqual([offset for _, offset in reads], list(range(0, 900, 100)))
        self.assertEqual(body, self.PAYLOAD)

    def test_verification_fails_after_three_reads_with_no_new_byte(self) -> None:
        code, reads, _, err = self.run_get([(92, 200, 0)] * 5)
        self.assertEqual((code, len(reads)), (1, 3), err)

    def test_verification_starts_over_when_the_server_will_not_resume(self) -> None:
        code, reads, body, err = self.run_get([(92, 200, 600), (33, 200, 0), (0, 200, -1)])
        self.assertEqual(code, 0, err)
        self.assertEqual([offset for _, offset in reads], [0, 600, 0])
        self.assertEqual(body, self.PAYLOAD)

    def test_every_verification_read_goes_through_get(self) -> None:
        script = self.step("Verify the tree publication")
        code = [line for line in script.splitlines() if not line.lstrip().startswith("#")]
        self.assertEqual(sum(bool(re.search(r"\bcurl -", line)) for line in code), 1, "every read goes through get()")



# Jobs whose GitHub calls ask for the next step of a published tree. On 2026-11-16 run 43797999732's
# image roll dispatch was refused "HTTP 403: API rate limit exceeded for installation" in publish and
# again in request-image-roll: every workflow's github.token shares one hourly budget, so no Cloud
# image rolled. Each of these jobs mints the cmux-bot App's token (its own limit) and its gh calls go
# through scripts/ci/gh_budget_wait.sh, which moves a refused call to GH_TOKEN_SPARE at once.
SPARE_DISPATCHERS = ("request-image-roll", "request-nightly-next", "request-team-signed-tree")
# Bare dispatches on github.token alone, each with a backup above: publish's roll asks before
# verify-publish (request-image-roll asks when it did not), and the tick ask is an early one
# (request-nightly-next asks, and the tick's workflow_run trigger fires at the run's end).
BARE_DISPATCH_OK = {
    ("publish", "Request the Cloud VM image roll"),
    ("publish-windows", "Request the Cloud VM image roll"),
    ("publish-tree", "Ask the nightly-next tick to promote this commit"),
    ("publish-tree-windows", "Ask the nightly-next tick to promote this commit"),
}
MINT = "actions/create-github-app-token@"


class DispatchesHaveASpareToken(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = load()["jobs"]

    def test_each_request_job_moves_a_refused_call_to_the_bot_token(self) -> None:
        for name in SPARE_DISPATCHERS:
            job = self.jobs[name]
            self.assertEqual(job.get("environment", {}).get("name"), "ci-routing-agent", name)
            steps = job["steps"]
            mints = [s for s in steps if str(s.get("uses", "")).startswith(MINT)]
            self.assertEqual(len(mints), 1, name)
            self.assertEqual(mints[0].get("id"), "cmux-bot-token", name)
            self.assertEqual(mints[0]["with"].get("permission-actions"), "write", name)
            self.assertIs(mints[0].get("continue-on-error"), True, name)
            callers = [s for s in steps if "GH_TOKEN" in (s.get("env") or {})]
            self.assertTrue(callers, name)
            installed = any("gh_budget_wait.sh --install" in str(s.get("run", "")) for s in steps)
            for step in callers:
                env = step["env"]
                self.assertEqual(env.get("GH_TOKEN_SPARE"), "${{ steps.cmux-bot-token.outputs.token }}", (name, step.get("name")))
                self.assertTrue(installed or "gh_budget_wait.sh workflow run" in str(step.get("run", "")), (name, step.get("name")))
                # A wait (only when the spare is refused too) ends inside the job's own limit.
                self.assertLess(int(env["GH_BUDGET_WAIT_MAX_SECONDS"]), int(job["timeout-minutes"]) * 60 - 60, name)

    def test_no_other_dispatch_rides_on_the_shared_token_alone(self) -> None:
        bare = set()
        for name, job in self.jobs.items():
            for step in job.get("steps", []):
                run = str(step.get("run", ""))
                if "gh workflow run" in run and "GH_TOKEN_SPARE" not in (step.get("env") or {}):
                    bare.add((name, step.get("name")))
        self.assertEqual(bare - BARE_DISPATCH_OK, set(),
                         "mint the cmux-bot App token and pass GH_TOKEN_SPARE, as request-image-roll does")


class ReusedTreeAsksForTheImageRoll(unittest.TestCase):
    """2026-11-28 10:21-11:20Z: every feat-cmux-next window run reused a tree its PR run had published, so
    publish (and with it both roll asks) skipped and production's Cloud image fell 39 commits behind."""

    def test_a_push_whose_tree_is_already_published_asks_for_the_roll(self) -> None:
        job = load()["jobs"]["request-image-roll"]
        self.assertIn("adopt-commit-manifest", job["needs"])
        cond = job["if"]
        self.assertIn("needs.publish.result == 'skipped'", cond)
        self.assertIn("needs.adopt-commit-manifest.result == 'success'", cond)
        self.assertIn('["present","adopted"]', cond)
        # publish's own ask still has its fallback.
        self.assertIn("needs.verify-publish.result == 'success' && needs.publish.outputs.image_roll_requested != 'true'", cond)


if __name__ == "__main__":
    result = unittest.main(exit=False, verbosity=2).result
    sys.exit(0 if result.wasSuccessful() else 1)
