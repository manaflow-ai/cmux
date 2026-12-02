#!/usr/bin/env python3
"""ios_verify reads a step's artifact for as long as bytes arrive, says why when it cannot, and never drops the post.

cmux#62161: a read with no bound hung the post. cmux#66163 (2026-11-29): a fixed 240 s bound cut a 500+ MB read that
was moving, the screens went silently missing, and then `gh pr view` died of SIGPIPE (-13) and lost the result."""
from __future__ import annotations

import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import ios_verify  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]


def evidence(names: list[str]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for n in names:
            zf.writestr(n, b"x")
    return buf.getvalue()


class FetchReadTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        poll = mock.patch.object(ios_verify, "FETCH_POLL_S", 0.1)
        poll.start()
        self.addCleanup(poll.stop)
        wait = mock.patch.object(ios_verify, "FETCH_RETRY_WAIT_S", 0.5)
        wait.start()
        self.addCleanup(wait.stop)

    def client(self, body: str) -> None:
        """A `cmux-ci` on PATH that runs BODY (bash); $3 is the output path."""
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        exe = bin_dir / "cmux-ci"
        exe.write_text("#!/usr/bin/env bash\n" + body)
        exe.chmod(0o755)
        env = mock.patch.dict(os.environ, {"PATH": f"{bin_dir}:{os.environ['PATH']}"})
        env.start()
        self.addCleanup(env.stop)

    def test_a_slow_read_that_keeps_moving_is_not_cut(self) -> None:
        (self.tmp / "z.zip").write_bytes(evidence(["a-attachments/one.png", "ui-video-small.mp4", "build.log"]))
        # 2.4 s of steady bytes against a 1 s stall bound: the old fixed bound would have cut it.
        self.client('d=$(dirname "$3"); for i in 1 2 3 4 5 6; do echo -n x >> "$d/.fleet-download-t"; sleep 0.4; done\n'
                    f'rm "$d/.fleet-download-t"; cp {self.tmp}/z.zip "$3"\n')
        got, why = ios_verify.fetch_read("s1", self.tmp / "s1", timeout=60, stall=1)
        self.assertIsNone(why)
        self.assertEqual(sorted(p.name for p in got), ["one.png", "ui-video-small.mp4"])

    def test_a_stalled_read_stops_and_says_why(self) -> None:
        self.client('echo -n abc > "$(dirname "$3")/.fleet-download-t"; sleep 30\n')
        got, why = ios_verify.fetch_read("s2", self.tmp / "s2", timeout=60, stall=1)
        self.assertEqual(got, [])
        self.assertIn("no byte for 1 s", why)
        self.assertEqual(list((self.tmp / "s2").iterdir()), [])

    def test_the_ceiling_still_holds(self) -> None:
        self.client('d=$(dirname "$3"); while :; do echo -n x >> "$d/.fleet-download-t"; sleep 0.1; done\n')
        got, why = ios_verify.fetch_read("s3", self.tmp / "s3", timeout=1, stall=30)
        self.assertEqual(got, [])
        self.assertIn("still reading after 1 s", why)

    def test_a_failed_read_says_its_error(self) -> None:
        self.client('echo "cmux-ci: controller HTTP 503: the controller is starting; retry" >&2; exit 69\n')
        with mock.patch.object(ios_verify, "FETCH_TRIES", 1):
            got, why = ios_verify.fetch_read("s4", self.tmp / "s4", timeout=10, stall=5)
        self.assertEqual(got, [])
        self.assertIn("exited 69", why)
        self.assertIn("HTTP 503", why)

    def test_a_read_the_client_gave_up_on_is_tried_again(self) -> None:
        (self.tmp / "z.zip").write_bytes(evidence(["one.png"]))
        self.client(f'n={self.tmp}/tries; echo x >> "$n"; [[ $(wc -l < "$n") -ge 2 ]] || '
                    '{ echo "controller HTTP 503" >&2; exit 69; }\n'
                    f'cp {self.tmp}/z.zip "$3"\n')
        got, why = ios_verify.fetch_read("s5", self.tmp / "s5", timeout=60, stall=5)
        self.assertIsNone(why)
        self.assertEqual([p.name for p in got], ["one.png"])

    def test_a_retry_that_stalls_keeps_the_first_error(self) -> None:
        self.client(f'n={self.tmp}/tries; echo x >> "$n"; [[ $(wc -l < "$n") -ge 2 ]] || '
                    '{ echo "controller unavailable (infra)" >&2; exit 69; }\n'
                    'echo -n abc > "$(dirname "$3")/.fleet-download-t"; sleep 30\n')
        with mock.patch.object(ios_verify, "FETCH_TRIES", 2):
            got, why = ios_verify.fetch_read("s6", self.tmp / "s6", timeout=60, stall=1)
        self.assertEqual(got, [])
        self.assertIn("controller unavailable (infra)", why)
        self.assertIn("read again: no byte for 1 s", why)

    def test_a_retry_waits_out_a_short_outage(self) -> None:
        stamps = self.tmp / "stamps"
        self.client(f'date +%s.%N >> {stamps}; echo "controller unavailable (infra)" >&2; exit 69\n')
        got, why = ios_verify.fetch_read("s7", self.tmp / "s7", timeout=60, stall=5)
        t = [float(x) for x in stamps.read_text().split()]
        self.assertEqual(len(t), 3)
        self.assertGreaterEqual(t[1] - t[0], 0.45)
        self.assertGreaterEqual(t[2] - t[1], 0.95)  # the wait grows with each try
        self.assertIn("controller unavailable", why)

    def test_the_defaults_are_progress_bounds(self) -> None:
        self.assertGreaterEqual(ios_verify.FETCH_TIMEOUT_S, 1800)
        self.assertLess(ios_verify.FETCH_STALL_S, ios_verify.FETCH_TIMEOUT_S)


class UnreadInSummaryTest(unittest.TestCase):
    def test_summary_names_the_unread_step_and_the_rerun(self) -> None:
        rec = {"head_sha": "a" * 40, "verdict": "pass", "selection": {"flows": []}, "timing": {}, "runs": [],
               "captures": [], "baseline": None,
               "unread": [{"what": "step s1 (sim 1/1: test)", "why": "no byte for 180 s at 12.0 MB",
                           "rerun": "python3 scripts/ci/ios_verify.py --pr 1 --from-step s1"}]}
        md = ios_verify.summary_md(rec)
        self.assertIn("Screens not read from step s1", md)
        self.assertIn("--from-step s1", md)


class SlimTest(unittest.TestCase):
    def test_test_steps_ask_for_slim_only_when_the_head_takes_it(self) -> None:
        sel = {"ios": True, "flows": [], "kit": [], "ui": ["AppReviewGateUITests"]}
        with mock.patch.object(ios_verify.select_flows, "sim_args", return_value=["test ui=AppReviewGateUITests"]):
            self.assertEqual(ios_verify.plan(sel, [], ["w"], "never", slim=True)[0]["args"],
                             ["test", "ui=AppReviewGateUITests", "video", "slim"])
            self.assertEqual(ios_verify.plan(sel, [], ["w"], "never")[0]["args"],
                             ["test", "ui=AppReviewGateUITests", "video"])

    def test_this_trees_sim_script_takes_slim(self) -> None:
        self.assertIn("slim) ui_slim=1", (ROOT / ios_verify.SIM_SCRIPT).read_text())

    def test_a_step_run_without_slim_still_counts_for_from_step(self) -> None:
        step = {"name": "sim 1/1", "mode": "test", "worker": None, "args": ["test", "ui=X", "video", "slim"]}
        job = {"ref": "h" * 40, "script": ios_verify.SIM_SCRIPT, "args": ["test", "ui=X", "video"], "state": "done",
               "exit_code": 0}
        with mock.patch.object(ios_verify.subprocess, "run",
                               return_value=subprocess.CompletedProcess([], 0, json.dumps(job), "")):
            got = ios_verify.finished_step(step, "h" * 40, ["abc"])
        self.assertEqual(got["result"], "pass")


class GhRetryTest(unittest.TestCase):
    def test_a_gh_call_killed_by_sigpipe_is_tried_again(self) -> None:
        answers = [subprocess.CompletedProcess([], -13, "", ""), subprocess.CompletedProcess([], 0, "{}", "")]
        with mock.patch.object(ios_verify.subprocess, "run", side_effect=answers) as run, \
                mock.patch.object(ios_verify, "GH_BACKOFF_S", 0):
            self.assertEqual(ios_verify.sh("gh", "pr", "view"), "{}")
        self.assertEqual(run.call_count, 2)

    def test_a_real_gh_error_is_not_retried(self) -> None:
        answers = [subprocess.CompletedProcess([], 1, "", "no pull requests found")]
        with mock.patch.object(ios_verify.subprocess, "run", side_effect=answers) as run, \
                self.assertRaises(SystemExit):
            ios_verify.sh("gh", "pr", "view")
        self.assertEqual(run.call_count, 1)


class SpoolTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        sp = mock.patch.object(ios_verify, "SPOOL", self.tmp / "spool")
        sp.start()
        self.addCleanup(sp.stop)

    def test_a_failed_post_is_kept_and_posted_by_the_next_run(self) -> None:
        d = ios_verify.spool("o/r", 7, "c" * 40, {"verdict": "pass"}, "the body")
        posted = []

        def ok(repo, number, head, record, body, work):
            posted.append((repo, number, head, body))
            return True

        def broken(*a):
            raise SystemExit("ios verify: gh pr comment failed (-13): ")

        with mock.patch.object(ios_verify, "post_proof", broken):
            ios_verify.flush_spool()
        self.assertTrue((d / "post.json").is_file(), "a post that failed again stays kept")
        with mock.patch.object(ios_verify, "post_proof", ok), \
                mock.patch.object(ios_verify, "rerun_gate", return_value="reran") as rerun:
            ios_verify.flush_spool()
        rerun.assert_called_once_with("o/r", "c" * 40)
        self.assertEqual(posted, [("o/r", 7, "c" * 40, "the body")])
        self.assertFalse(d.exists())

    def test_publish_uses_a_fresh_token_and_refreshes_the_gate(self) -> None:
        d = self.tmp / "staged"
        head = "c" * 40
        record = {"verdict": "pass", "captures": []}
        ios_verify.save_post(d, "o/r", 7, head, record, "the body")

        def gh(cmd, **kw):
            env = kw.get("env") or os.environ
            if env.get("GH_TOKEN") != "fresh":
                return subprocess.CompletedProcess(cmd, 1, "", "HTTP 401: Bad credentials")
            out = json.dumps({"headRefOid": head, "body": ""}) if cmd[2] == "view" else ""
            return subprocess.CompletedProcess(cmd, 0, out, "")

        with mock.patch.dict(os.environ, {"GH_TOKEN": "fresh", "CMUX_IOS_VERIFY_POST_TOKEN": ""}), \
                mock.patch.object(ios_verify.subprocess, "run", side_effect=gh) as run, \
                mock.patch.object(ios_verify, "rerun_gate", return_value="reran") as rerun:
            self.assertEqual(ios_verify.main(["--publish", str(d)]), 0)
        self.assertEqual([call.args[0][2] for call in run.call_args_list], ["view", "comment", "view"])
        rerun.assert_called_once_with("o/r", head)
        self.assertFalse(d.exists())

    def test_mint_failure_preserves_the_completed_proof(self) -> None:
        d = self.tmp / "staged"
        head = "c" * 40
        ios_verify.save_post(d, "o/r", 7, head, {"verdict": "pass"}, "the body")
        with mock.patch.dict(os.environ, {"GH_TOKEN": ""}), \
                mock.patch.object(ios_verify, "post_proof") as post, \
                self.assertRaisesRegex(SystemExit, "no posting token was minted.*\\n.*proof kept"):
            ios_verify.main(["--publish", str(d)])
        post.assert_not_called()
        kept = ios_verify.SPOOL / ("o-r-7-" + head[:12])
        self.assertEqual((kept / "comment.md").read_text(), "the body")
        self.assertEqual(json.loads((kept / "post.json").read_text())["head"], head)


class PostTokenTest(unittest.TestCase):
    """The CI pool's tokens are read-only: every automatic post was refused (run 46250069353, addComment)."""

    def test_the_writes_go_out_on_the_post_token_and_reads_do_not(self) -> None:
        calls = []

        def run(cmd, **kw):
            calls.append((list(cmd[1:3]), (kw.get("env") or {}).get("GH_TOKEN")))
            out = json.dumps({"headRefOid": "h" * 40, "body": ""}) if list(cmd[1:3]) == ["pr", "view"] else ""
            return subprocess.CompletedProcess(cmd, 0, out, "")

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.dict(os.environ, {"GH_TOKEN": "read", "CMUX_IOS_VERIFY_POST_TOKEN": "write"}), \
                mock.patch.object(ios_verify.subprocess, "run", side_effect=run):
            ios_verify.post_proof("o/r", 7, "h" * 40, {"verdict": "pass", "captures": []}, "body", Path(tmp))
        writes = [tok for verb, tok in calls if verb[1] in ("comment", "edit")]
        reads = [tok for verb, tok in calls if verb[1] == "view"]
        self.assertTrue(writes)
        self.assertEqual(set(writes), {"write"})
        self.assertNotIn("write", reads)

    def test_the_heads_scripts_never_see_the_post_token(self) -> None:
        self.assertIn("CMUX_IOS_VERIFY_POST_TOKEN", ios_verify.SCRUBBED)

    def test_the_workflow_mints_the_write_token_after_the_proof_is_ready(self) -> None:
        wf = (ROOT / ".github/workflows/cmux-next-ios-verify-auto.yml").read_text()
        verify_start = wf.index("- name: Run cmux ios verify\n")
        mint_start = wf.index("- name: Mint the cmux-bot post token")
        publish_start = wf.index("- name: Publish the iOS verification record")
        self.assertLess(verify_start, mint_start)
        self.assertLess(mint_start, publish_start)

        verify = wf[verify_start:mint_start]
        self.assertIn("--defer-post", verify)
        self.assertNotIn("steps.post-token.outputs.token", verify)
        mint = wf[mint_start:publish_start]
        self.assertIn("steps.verify.outputs.publish != ''", mint)
        self.assertIn("CMUX_BOT_APP_ID", mint)
        self.assertIn("permission-actions: write", mint)
        self.assertIn("permission-issues: write", mint)
        self.assertIn("permission-pull-requests: write", mint)
        publish = wf[publish_start:].split("\n      - name:", 1)[0]
        self.assertIn("GH_TOKEN: ${{ steps.post-token.outputs.token }}", publish)
        self.assertIn('--publish "$RUNNER_TEMP/ios-verify-post"', publish)


if __name__ == "__main__":
    unittest.main()
