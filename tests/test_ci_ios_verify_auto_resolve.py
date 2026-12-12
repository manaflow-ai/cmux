"""cmux ios verify (auto)'s "Check the pull request" step, run against a fake `gh`: an unread pull request is never a
skip. Run 46211984867 (#65985 at 9285c3b1, 2026-11-29 01:37Z) read a rate-limit error body, took its "{" for the PR's
state, skipped "#65985 is {" and ended green with nothing verified. The step now reads with each token in TOKENS until
one gives the PR's four fields. When every token's hour is spent it waits for the soonest reset (/rate_limit, bounded at
15 min and by the job's deadline) and reads once more: run 46423364923 (2026-11-30 13:01Z) went red with all three
spent, and the reruns that turned it green counted as flakes. It fails (red, rerunnable) when still no token answers."""

import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-ios-verify-auto.yml"
DOC = yaml.safe_load(WORKFLOW.read_text())
STEP = next(s for s in DOC["jobs"]["verify-fleet"]["steps"] if s.get("name") == "Check the pull request")
SHA = "9285c3b10024eb5e7053dd071f4f37aa9a139c41"

# Each token's answer: "spent" prints the rate-limit body GitHub returns (stdout) and exits 1; "ok" the PR's fields.
# "later" is spent until the step has slept past the reset. /rate_limit answers the reset epoch in RESET_IN seconds
# for a spent token (nothing when RESET_IN is unset), and is not a PR read.
FAKE_GH = """#!/usr/bin/env bash
if [[ "$2" == rate_limit ]]; then
  echo "$GH_TOKEN" >> "$FAKE_DIR/limits"
  [[ -n "${RESET_IN:-}" ]] && echo $(( $(date +%s) + RESET_IN ))
  exit 0
fi
echo "$GH_TOKEN" >> "$FAKE_DIR/tokens"
answer="$(cat "$FAKE_DIR/answer-$GH_TOKEN" 2>/dev/null || echo spent)"
[[ "$answer" == later && -s "$FAKE_DIR/slept-long" ]] && answer=ok
case "$answer" in
  ok) printf 'open\\t%s\\tfeat-cmux-next\\tmanaflow-ai/cmux\\n' "$SHA_AT"; exit 0 ;;
  *) echo '{"message":"API rate limit exceeded for installation."}'; echo "gh: API rate limit exceeded" >&2; exit 1 ;;
esac
"""


SLEEP = """#!/usr/bin/env bash
echo "$1" >> "$FAKE_DIR/sleeps"
[[ "$1" -gt 60 ]] && echo "$1" > "$FAKE_DIR/slept-long"
exit 0
"""


class ResolveTest(unittest.TestCase):
    def run_step(self, answers, head=SHA, reset_in=None, job_left=150 * 60):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / "bin").mkdir()
            for name, body in (("gh", FAKE_GH), ("sleep", SLEEP)):
                path = tmp / "bin" / name
                path.write_text(body)
                path.chmod(path.stat().st_mode | stat.S_IXUSR)
            for token, answer in answers.items():
                (tmp / f"answer-{token}").write_text(answer)
            out, summary = tmp / "out", tmp / "summary"
            out.write_text("")
            summary.write_text("")
            env = dict(os.environ, PATH=f"{tmp / 'bin'}:{os.environ['PATH']}", FAKE_DIR=str(tmp), SHA_AT=head,
                       GITHUB_OUTPUT=str(out), GITHUB_STEP_SUMMARY=str(summary), REPO="manaflow-ai/cmux",
                       PR="65985", SHA=SHA, TOKENS=" ".join(answers), GH_TOKEN="job",
                       IOS_VERIFY_READ_TRIES=STEP["env"]["IOS_VERIFY_READ_TRIES"])
            env.pop("RESET_IN", None)
            if reset_in is not None:
                env["RESET_IN"] = str(reset_in)
            import time
            env["JOB_END_EPOCH"] = str(int(time.time()) + job_left)
            proc = subprocess.run(["bash", "-e", "-c", STEP["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.sleeps = [int(x) for x in (tmp / "sleeps").read_text().split()] if (tmp / "sleeps").exists() else []
            return proc, out.read_text(), summary.read_text(), (tmp / "tokens").read_text().split()

    def test_a_spent_job_token_reads_with_the_next_token(self):
        proc, out, summary, used = self.run_step({"job": "spent", "pool1": "ok"})
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("go=true", out)
        self.assertEqual(used, ["job", "pool1"])

    def test_no_token_answers_fails_and_never_skips(self):
        proc, out, summary, used = self.run_step({"job": "spent", "pool1": "spent"})
        self.assertEqual(proc.returncode, 1)
        self.assertIn("::error", proc.stdout)
        self.assertNotIn("go=", out)
        self.assertNotIn("skip", summary)
        self.assertEqual(len(used), 2 * int(STEP["env"]["IOS_VERIFY_READ_TRIES"]))

    def test_all_spent_waits_for_the_soonest_reset_then_reads(self):
        proc, out, summary, used = self.run_step({"job": "later", "pool1": "spent"}, reset_in=300)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("go=true", out)
        self.assertIn("waiting", proc.stdout)
        self.assertTrue(any(300 <= s <= 310 for s in self.sleeps), self.sleeps)

    def test_a_reset_past_15_min_is_not_waited_for(self):
        proc, out, _, _ = self.run_step({"job": "later", "pool1": "spent"}, reset_in=1800)
        self.assertEqual(proc.returncode, 1)
        self.assertNotIn("go=", out)
        self.assertFalse(any(s > 60 for s in self.sleeps), self.sleeps)

    def test_no_wait_when_the_job_deadline_is_near(self):
        proc, out, _, _ = self.run_step({"job": "later", "pool1": "spent"}, reset_in=300, job_left=20 * 60)
        self.assertEqual(proc.returncode, 1)
        self.assertFalse(any(s > 60 for s in self.sleeps), self.sleeps)

    def test_a_moved_head_still_skips(self):
        proc, out, summary, _ = self.run_step({"job": "ok"}, head="a" * 40)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("go=false", out)
        self.assertIn("moved to aaaaaaaaaaaa", summary)

    def test_a_dispatched_run_names_its_pr_and_head(self):
        self.assertIn("format('cmux ios verify #{0} at {1}', inputs.pr, inputs.sha)", DOC["run-name"])
        self.assertTrue(DOC["run-name"].rstrip().endswith("}}"), DOC["run-name"])  # never cut by a YAML comment

    def test_read_spare_token_is_first_and_uses_the_runner_proxy(self):
        tokens = STEP["env"]["TOKENS"]
        self.assertLess(tokens.index("steps.read-spare-token.outputs.token"), tokens.index("github.token"))
        spare = next(s for s in DOC["jobs"]["verify-fleet"]["steps"] if s.get("id") == "read-spare-token")
        self.assertEqual(spare["env"]["NODE_USE_ENV_PROXY"], "1")


if __name__ == "__main__":
    unittest.main()
