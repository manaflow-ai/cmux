"""scripts/ci/merged_before_compile.py: a feat-cmux-next merge that did not wait for its compile gate is acted on.

The fixture is cmux#69330 (2026-11-30): merged at 05:50:14Z while `compile (changed cmux-tui crates)` (started
05:49:34Z) was running; it failed at 06:10:01Z and the base stopped compiling for about 3.5 h. Now the merging lane
is paged on the pull request, and with no ack in 15 min a revert pull request opens. A green compile does nothing.
"""

import importlib.util
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-merged-before-compile.yml"
spec = importlib.util.spec_from_file_location("merged_before_compile", ROOT / "scripts/ci/merged_before_compile.py")
mbc = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules["merged_before_compile"] = mbc
spec.loader.exec_module(mbc)

MERGED = "2026-11-30T05:50:14Z"
PAGED = "2026-11-30T06:10:30Z"
RUST = "compile (changed cmux-tui crates)"
SWIFT = "compile (Swift app, build fleet)"
BOT = "cmux-bot[bot]"
OWNER = '<!-- pr-owner {"id": "local_1234abcd", "host": "lane-host", "at": "2026-11-30T04:56Z"} -->\nOwned by x'


def run(name, status, conclusion, started, completed, id_=1, url=""):
    return {"name": name, "status": status, "conclusion": conclusion, "started_at": started,
            "completed_at": completed, "id": id_, "html_url": url}


PR = {"number": 69330, "merged": True, "merged_at": MERGED, "merge_commit_sha": "8178b4d6486" + "0" * 29,
      "head": {"sha": "44ca0fd0a4f", "ref": "lane/capy-antigravity"}, "user": {"login": "austinywang"},
      "merged_by": {"login": "austinywang"}}


class Clock:
    def __init__(self):
        self.t = 0.0

    def now(self):
        return self.t

    def sleep(self, s):
        self.t += s


class FakeGitHub:
    """Check runs per read (the last repeats), comments, open PRs, and every write it was asked for."""

    def __init__(self, runs_seq, comments=(), open_prs=(), ack_after=None, revert_url="https://pr/70000"):
        self.bot, self.runs_seq, self.reads = BOT, list(runs_seq), 0
        self.base_comments, self.open = list(comments), list(open_prs)
        self.ack_after, self.revert_url = ack_after, revert_url
        self.posted, self.reverts = [], []

    def check_runs(self, sha):
        self.reads += 1
        return self.runs_seq[min(self.reads, len(self.runs_seq)) - 1]

    def comments(self, number):
        out = list(self.base_comments) + [{"user": {"login": BOT}, "body": b, "created_at": PAGED} for b in self.posted]
        if self.ack_after is not None and self.clock.t >= self.ack_after:
            out.append({"user": {"login": "lane-agent"}, "body": "ack, fixing forward", "created_at": "2026-11-30T06:15Z"})
        return out

    def open_prs(self):
        return self.open

    def comment(self, number, body):
        self.posted.append(body)
        return PAGED

    def revert(self, number, merge_sha, title, body):
        self.reverts.append((number, merge_sha, title, body))
        return self.revert_url


def drive(gh, **kw):
    clock = Clock()
    gh.clock = clock
    logs = []
    what = mbc.act(PR, gh, wait_s=2700, poll_s=60, now=clock.now, sleep=clock.sleep, log=logs.append, **kw)
    return what, clock, logs


RUNNING = [run(RUST, "in_progress", None, "2026-11-30T05:49:34Z", None, 141659536478),
           run(SWIFT, "completed", "success", "2026-11-30T05:48:40Z", "2026-11-30T05:49:50Z", 2)]
FAILED = [run(RUST, "completed", "failure", "2026-11-30T05:49:34Z", "2026-11-30T06:10:01Z", 141659536478, "https://job"),
          RUNNING[1]]
PASSED = [run(RUST, "completed", "success", "2026-11-30T05:49:34Z", "2026-11-30T06:10:01Z", 141659536478),
          RUNNING[1]]


class LateCompiles(unittest.TestCase):
    def test_cmux_69330_running_at_merge(self):
        self.assertEqual(mbc.late_compiles(RUNNING, MERGED), {RUST: "running"})

    def test_completed_after_merge_counts_as_running_at_merge(self):
        late = mbc.late_compiles(FAILED, MERGED)
        self.assertEqual(late, {RUST: "running"})
        self.assertEqual(mbc.ended_red(FAILED, late), {RUST: "https://job"})

    def test_red_before_merge(self):
        runs = [run(RUST, "completed", "failure", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z")]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {RUST: "red"})

    def test_newest_rerun_decides(self):
        runs = [run(RUST, "completed", "failure", "2026-11-30T05:00:00Z", "2026-11-30T05:10:00Z", 1),
                run(RUST, "completed", "success", "2026-11-30T05:20:00Z", "2026-11-30T05:40:00Z", 2)]
        self.assertEqual(mbc.late_compiles(runs, MERGED), {})


class Lane(unittest.TestCase):
    def test_owner_claim_and_branch(self):
        lane = mbc.lane_of("lane/capy-antigravity", [{"body": OWNER}])
        self.assertEqual(lane, {"lane": "capy-antigravity", "owner": "local_1234abcd", "host": "lane-host"})

    def test_branch_only(self):
        self.assertEqual(mbc.lane_of("lane/x", []), {"lane": "x"})

    def test_ack_rules(self):
        bot_ack = [{"user": {"login": BOT}, "body": "ack", "created_at": "2026-11-30T06:20Z"}]
        self.assertEqual(mbc.acked(bot_ack, [], 69330, PAGED, BOT), "")
        early = [{"user": {"login": "a"}, "body": "ack", "created_at": "2026-11-30T05:00Z"}]
        self.assertEqual(mbc.acked(early, [], 69330, PAGED, BOT), "")
        fix = [{"number": 69482, "title": "fix: restore methods #69330 calls", "body": ""}]
        self.assertEqual(mbc.acked([], fix, 69330, PAGED, BOT), "#69482 names #69330")
        self.assertEqual(mbc.acked([], [{"number": 693301, "title": "#693301", "body": ""}], 69330, PAGED, BOT), "")


class Acts(unittest.TestCase):
    def test_page_is_sent_naming_the_lane(self):
        gh = FakeGitHub([RUNNING, RUNNING, FAILED], comments=[{"body": OWNER}], ack_after=0)
        what, _, _ = drive(gh)
        self.assertEqual(what, "acked")
        self.assertEqual(len(gh.posted), 1)
        page = gh.posted[0]
        self.assertIn(mbc.PAGE_MARKER, page)
        self.assertIn('"owner": "local_1234abcd"', page)
        self.assertIn("Page for lane `capy-antigravity`", page)
        self.assertIn(f"`{RUST}` (still running at the merge): https://job", page)
        self.assertEqual(page.count("@austinywang"), 1)
        self.assertEqual(gh.reverts, [])

    def test_revert_pr_opens_after_15_min_with_no_ack(self):
        gh = FakeGitHub([RUNNING, FAILED])
        what, clock, _ = drive(gh)
        self.assertEqual(what, "reverted")
        self.assertEqual(len(gh.reverts), 1)
        number, sha, title, body = gh.reverts[0]
        self.assertEqual((number, sha), (69330, PR["merge_commit_sha"]))
        self.assertIn("Revert #69330", title)
        self.assertIn("did not ack the page within 15 min", body)
        # the full 15 min for an ack before the revert
        self.assertGreaterEqual(clock.t, 15 * 60)
        self.assertIn("https://pr/70000", gh.posted[-1])

    def test_ack_before_15_min_stops_the_revert(self):
        gh = FakeGitHub([RUNNING, FAILED], ack_after=60 + 5 * 60)
        what, clock, _ = drive(gh)
        self.assertEqual(what, "acked")
        self.assertEqual(gh.reverts, [])
        self.assertLess(clock.t, 60 + 15 * 60)

    def test_revert_that_does_not_apply_says_fix_forward(self):
        gh = FakeGitHub([RUNNING, FAILED], revert_url="")
        what, _, _ = drive(gh)
        self.assertEqual(what, "revert-failed")
        self.assertIn("fix forward now", gh.posted[-1])

    def test_nothing_happens_on_a_green_compile(self):
        for seq in ([PASSED], [RUNNING, PASSED]):
            gh = FakeGitHub(seq)
            what, _, _ = drive(gh)
            self.assertIn(what, ("green", "late-green"))
            self.assertEqual((gh.posted, gh.reverts), ([], []))
        gh = FakeGitHub([[run(RUST, "completed", "success", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z")]])
        self.assertEqual(drive(gh)[0], "green")
        self.assertEqual(gh.reads, 1)


class Gate(unittest.TestCase):
    """--gate: the warm-pool read that keeps a green merge off a one-job secret JIT VM (2026-12-01: 136 VMs in 6 h)."""

    def gate(self, gh, pr=PR):
        import tempfile
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
            rc = mbc.gate(pr, gh, output=out.name)
            return rc, out.read()

    def test_green_compiles_say_need_false_in_one_read(self):
        gh = FakeGitHub([[run(RUST, "completed", "success", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z")]])
        self.assertEqual(self.gate(gh), (0, "need=false\n"))
        self.assertEqual((gh.reads, gh.posted, gh.reverts), (1, [], []))

    def test_a_compile_running_at_the_merge_says_need_true(self):
        for seq in (RUNNING, FAILED, PASSED):  # cmux#69330: running at the merge, whatever it ended as
            self.assertEqual(self.gate(FakeGitHub([seq])), (0, "need=true\n"))

    def test_a_failed_read_writes_nothing_so_the_check_runs(self):
        class Broken(FakeGitHub):
            def check_runs(self, sha):
                raise RuntimeError("gh api: HTTP 502")
        self.assertEqual(self.gate(Broken([[]])), (0, ""))

    def test_the_gate_agrees_with_act(self):
        for seq in ([PASSED], [RUNNING, PASSED], [FAILED],
                    [[run(RUST, "completed", "success", "2026-11-30T05:30:00Z", "2026-11-30T05:45:00Z")]]):
            _, out = self.gate(FakeGitHub(seq))
            what, _, _ = drive(FakeGitHub(seq), ack_wait_s=0)
            self.assertEqual(out == "need=false\n", what == "green", (out, what))

    def test_workflow_gates_check_on_the_warm_pool(self):
        text = WORKFLOW.read_text()
        gate = text.split("\n  gate:\n", 1)[1].split("\n  check:\n", 1)[0]
        self.assertIn("'cmux-linux'", gate)
        self.assertNotIn("secret", gate.split("runs-on:", 1)[1].split("\n", 1)[0])
        self.assertNotIn("secrets.", gate)  # no App key on a persistent runner
        self.assertIn("merged_before_compile.py --gate", gate)
        check = text.split("\n  check:\n", 1)[1]
        self.assertIn("needs: gate", check)
        self.assertIn("needs.gate.outputs.need != 'false'", check)
        self.assertIn("!cancelled()", check)


class Workflow(unittest.TestCase):
    def test_runs_on_merges_and_can_page_and_revert(self):
        text = WORKFLOW.read_text()
        self.assertIn("types: [closed]", text)
        self.assertIn("branches: [feat-cmux-next]", text)
        self.assertIn("github.event.pull_request.merged == true", text)
        self.assertIn("pull-requests: write", text)
        self.assertIn("contents: write", text)
        self.assertIn("MERGED_COMPILE_ACK_WAIT_S: '900'", text)
        self.assertIn("scripts/ci/merged_before_compile.py", text)
        # a revert opened with GITHUB_TOKEN would start no CI
        self.assertIn("create-github-app-token", text)


if __name__ == "__main__":
    unittest.main()
