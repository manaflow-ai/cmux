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


# cmux#71827 (2026-12-01): merged at 10:49:30Z. The fast gate's Swift test-target compile only hands off (its check run
# went green at 10:49:38Z); the controller posts the real verdict as the commit status cmux-next/test-compile: queued
# 10:49:31Z, failed 11:49:10Z ("A test target this change reaches does not compile"). CmuxNextAgentPaneTests stopped
# compiling and no CmuxNext suite ran on any head; the check runs alone said green, so nothing paged.
MERGED_71827 = "2026-12-01T10:49:30Z"
PR_71827 = dict(PR, number=71827, merged_at=MERGED_71827, head={"sha": "9adc27c27cd", "ref": "cloud-spare-warm"})
HANDOFF = [run("compile (Swift test targets, build fleet)", "completed", "success", "2026-12-01T10:49:21Z",
               "2026-12-01T10:49:38Z", 142583064952)]


def status(state, created, id_, url="https://gh-events.cmux.com/compile-checks/v1/9adc27c"):
    return {"context": "cmux-next/test-compile", "state": state, "created_at": created, "updated_at": created,
            "id": id_, "target_url": url}


QUEUED = [status("pending", "2026-12-01T10:49:31Z", 1)]
TEST_RED = [status("failure", "2026-12-01T11:49:10Z", 3), status("pending", "2026-12-01T11:39:18Z", 2)] + QUEUED
TEST_GREEN = [status("success", "2026-12-01T11:49:10Z", 3)] + QUEUED


class StatusGitHub(FakeGitHub):
    """FakeGitHub whose commit statuses advance per read too (cmux-next/test-compile is a status, not a run)."""

    def __init__(self, runs_seq, statuses_seq, **kw):
        super().__init__(runs_seq, **kw)
        self.statuses_seq, self.status_reads = list(statuses_seq), 0

    def statuses(self, sha):
        self.status_reads += 1
        return self.statuses_seq[min(self.status_reads, len(self.statuses_seq)) - 1]


class TestCompileStatus(unittest.TestCase):
    def drive(self, gh, **kw):
        clock = Clock()
        gh.clock = clock
        return mbc.act(PR_71827, gh, wait_s=90 * 60, poll_s=60, now=clock.now, sleep=clock.sleep,
                       log=lambda _: None, **kw), clock

    def test_cmux_71827_a_red_test_compile_status_after_a_handed_off_run_is_paged(self):
        # 60 reads of the queued status (an hour), then the failure
        gh = StatusGitHub([HANDOFF], [QUEUED] * 60 + [TEST_RED], ack_after=0)
        what, clock = self.drive(gh)
        self.assertEqual(what, "acked")
        self.assertEqual(len(gh.posted), 1)
        self.assertIn("`cmux-next/test-compile` (still running at the merge)", gh.posted[0])
        self.assertIn("https://gh-events.cmux.com/compile-checks/v1/9adc27c", gh.posted[0])
        self.assertGreaterEqual(clock.t, 59 * 60)  # waited for the late verdict, past the old 45 min

    def test_a_green_test_compile_status_pages_nobody(self):
        gh = StatusGitHub([HANDOFF], [QUEUED, TEST_GREEN])
        what, _ = self.drive(gh)
        self.assertEqual(what, "late-green")
        self.assertEqual((gh.posted, gh.reverts), ([], []))

    def test_a_test_compile_green_before_the_merge_needs_no_wait(self):
        early = [status("success", "2026-12-01T10:40:00Z", 9)]
        ok = [run("compile (Swift test targets, build fleet)", "completed", "success", "2026-12-01T10:30:00Z",
                  "2026-12-01T10:31:00Z")]
        gh = StatusGitHub([ok], [early])
        self.assertEqual(self.drive(gh)[0], "green")

    def test_the_gate_reads_a_queued_test_compile_status_as_late(self):
        ok = [run("compile (Swift test targets, build fleet)", "completed", "success", "2026-12-01T10:30:00Z",
                  "2026-12-01T10:31:00Z")]
        import tempfile
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
            mbc.gate(PR_71827, StatusGitHub([ok], [QUEUED]), output=out.name)
            self.assertEqual(out.read(), "need=true\n")

    def test_the_workflow_may_read_statuses_and_outwaits_the_test_compile(self):
        text = WORKFLOW.read_text()
        for job in text.split("\n  check:\n", 1):
            self.assertIn("statuses: read", job)
        wait = int(text.split("MERGED_COMPILE_WAIT_S: '", 1)[1].split("'", 1)[0])
        self.assertGreaterEqual(wait, 75 * 60)  # #71827's verdict came 60 min after its merge
        check = text.split("\n  check:\n", 1)[1]
        timeout = int(check.split("timeout-minutes: ", 1)[1].split("\n", 1)[0])
        self.assertGreater(timeout * 60, wait + 900)  # the wait plus the 15 min ack window fit the job


# cmux#73303 (2026-12-03): merged at 03:33:36Z while its head's commit status `compile (changed Swift and Rust)` was
# still pending: "No compile passed at this head yet (cheap tier)". Its compile check runs were skipped (only
# `compile preflight / web bundle build` ran), so act read "green" and posted nothing. #73209 had merged beside it, and
# the merge left CloudMoveCore with two `pick` parameters: feat-cmux-next stopped compiling until #73355. The pull
# request now gets one warning comment that it merged with that compile status pending.
MERGED_73303 = "2026-12-03T03:33:36Z"
PR_73303 = dict(PR, number=73303, merged_at=MERGED_73303, merge_commit_sha="5777c33fef968beb96a600b754bdc869508e6a8f",
                head={"sha": "259c573e342e604c814ffcd814c22349abb75e05", "ref": "austin/cloud-size-matrix"})
CHEAP_TIER = ("No compile passed at this head yet (cheap tier); this check runs when ready-to-land (or full-ci) is "
              "added at this head")
PREFLIGHT_73303 = [run("compile preflight / web bundle build", "completed", "success", "2026-12-03T02:57:34Z",
                       "2026-12-03T02:59:46Z", 143988456867)]


def compile_status(state, created, id_, description=CHEAP_TIER):
    return {"context": "compile (changed Swift and Rust)", "state": state, "created_at": created,
            "updated_at": created, "id": id_, "description": description, "target_url": ""}


PENDING_73303 = [compile_status("pending", "2026-12-03T02:54:46Z", 60512517063)]


class PendingCompileStatusWarns(unittest.TestCase):
    def drive(self, gh, pr=PR_73303):
        clock = Clock()
        gh.clock = clock
        return mbc.act(pr, gh, wait_s=90 * 60, poll_s=60, now=clock.now, sleep=clock.sleep, log=lambda _: None)

    def test_cmux_73303_a_compile_status_pending_at_the_merge_posts_one_warning(self):
        gh = StatusGitHub([PREFLIGHT_73303], [PENDING_73303])
        self.assertEqual(self.drive(gh), "warned")
        self.assertEqual(len(gh.posted), 1)
        warning = gh.posted[0]
        self.assertIn(mbc.WARN_MARKER, warning)
        self.assertIn("#73303", warning)
        self.assertIn(MERGED_73303, warning)
        self.assertIn("`compile (changed Swift and Rust)`", warning)
        self.assertIn("still pending", warning)
        self.assertIn("No compile passed at this head yet (cheap tier)", warning)
        self.assertIn("@austinywang", warning)
        self.assertEqual(gh.reverts, [])

    def test_the_warning_is_posted_once(self):
        gh = StatusGitHub([PREFLIGHT_73303], [PENDING_73303],
                          comments=[{"user": {"login": BOT}, "body": f"{mbc.WARN_MARKER}\nwarned before"}])
        self.assertEqual(self.drive(gh), "warned")
        self.assertEqual(gh.posted, [])

    def test_a_compile_status_green_before_the_merge_warns_nobody(self):
        green = [compile_status("success", "2026-12-03T03:20:00Z", 2, "compiled")] + PENDING_73303
        gh = StatusGitHub([PREFLIGHT_73303], [green])
        self.assertEqual(self.drive(gh), "green")
        self.assertEqual(gh.posted, [])

    def test_a_status_first_posted_after_the_merge_is_not_pending_at_it(self):
        later = [compile_status("pending", "2026-12-03T03:40:00Z", 3)]
        gh = StatusGitHub([PREFLIGHT_73303], [later])
        self.assertEqual(self.drive(gh), "green")
        self.assertEqual(gh.posted, [])

    def test_a_late_compile_still_pages_after_the_warning(self):
        gh = StatusGitHub([RUNNING, FAILED], [PENDING_73303], ack_after=0)
        pr = dict(PR_73303, merged_at=MERGED)
        pending = [compile_status("pending", "2026-11-30T05:40:00Z", 4)]
        gh.statuses_seq = [pending]
        self.assertEqual(self.drive(gh, pr), "acked")
        self.assertEqual(len(gh.posted), 2)
        self.assertIn(mbc.WARN_MARKER, gh.posted[0])
        self.assertIn(mbc.PAGE_MARKER, gh.posted[1])

    def test_the_gate_starts_the_check_job_for_the_warning(self):
        import tempfile
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
            mbc.gate(PR_73303, StatusGitHub([PREFLIGHT_73303], [PENDING_73303]), output=out.name)
            self.assertEqual(out.read(), "need=true\n")

    def test_main_exits_0_on_a_warning(self):
        self.assertEqual(mbc.exit_code("warned"), 0)
        self.assertEqual(mbc.exit_code("reverted"), 1)


# cmux#74123 (2026-12-04): merged 03:22:20Z with `cmux-next/compile` pending; it failed at 03:22:50Z (the NIGHTLY
# Release compile broke). The pending-status warning alone followed nothing, so no page and no revert came.
MERGED_74123 = "2026-12-04T03:22:20Z"
PR_74123 = dict(PR, number=74123, merged_at=MERGED_74123, head={"sha": "b2d20accaf9", "ref": "cu-preview"})


def swift_status(state, created, id_):
    return {"context": "cmux-next/compile", "state": state, "created_at": created, "updated_at": created, "id": id_,
            "target_url": "https://gh-events.cmux.com/compile-checks/v1/b2d20ac"}


class SwiftReleaseCompileStatus(unittest.TestCase):
    PENDING = swift_status("pending", "2026-12-04T03:16:44Z", 1)
    RED = swift_status("failure", "2026-12-04T03:22:50Z", 2)

    def drive(self, gh):
        clock = Clock()
        gh.clock = clock
        return mbc.act(PR_74123, gh, wait_s=90 * 60, poll_s=60, now=clock.now, sleep=clock.sleep,
                       log=lambda _: None)

    def test_cmux_74123_a_swift_compile_red_30s_after_the_merge_is_paged(self):
        gh = StatusGitHub([[]], [[self.PENDING], [self.PENDING, self.RED]], ack_after=0)
        self.assertEqual(self.drive(gh), "acked")
        self.assertIn("`cmux-next/compile`", gh.posted[0])

    def test_a_swift_compile_green_after_the_merge_pages_nobody(self):
        ok = swift_status("success", "2026-12-04T03:22:50Z", 2)
        gh = StatusGitHub([[]], [[self.PENDING], [self.PENDING, ok]])
        self.assertEqual(self.drive(gh), "late-green")
        self.assertEqual((gh.posted, gh.reverts), ([], []))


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


# cmux#74898 (2026-12-05): merged in the GitHub UI at 21:12:43Z with every compile green: `cmux-next/compile` pending
# 20:32:48Z, green 21:11:15Z; `compile (changed Swift and Rust)` pending 20:36:17Z, green 21:12:17Z. cmux#75012 merged
# at 21:07:32Z in between; both added `SessionExposureError` to CmuxNextMobile. The merged result's
# `nightly-golden/compile` went red at 21:29:24Z on f66c3826756a, the next commit with a verdict; nothing paged #74898
# and the fix forward (#75227) merged at 23:14:56Z. Leo, 2026-12-06: "how did we not catch this compile break".
MERGED_74898 = "2026-12-05T21:12:43Z"
MERGE_74898 = "27c4f93d2794" + "0" * 28
PARENT_74898 = "10b707178a8b" + "0" * 28
BASE_THEN = "a" * 40  # the feat-cmux-next tip at 20:32Z
NEXT_74898 = "f66c3826756a" + "0" * 28
SUPERVISOR = "Packages/macOS/CmuxNext/Sources/CmuxNextMobile/MobileHost/MobileHostSupervisor.swift"
REDECL = ("Packages/macOS/CmuxNext/Sources/CmuxNextMobile/MobileHost/MobileHostSupervisor+SessionExposure.swift:5:17: "
          "error: invalid redeclaration of 'SessionExposureError'")
PR_74898 = dict(PR, number=74898, merged_at=MERGED_74898, merge_commit_sha=MERGE_74898,
                head={"sha": "23219ac03f86", "ref": "ios-mac-folders-allow"}, user={"login": "azooz2003-bit"},
                merged_by={"login": "azooz2003-bit"})


def st(context, state, created, id_, desc="", url="https://ci/run"):
    return {"context": context, "state": state, "created_at": created, "updated_at": created, "id": id_,
            "description": desc, "target_url": url}


HEAD_74898 = [st("cmux-next/compile", "pending", "2026-12-05T20:32:48Z", 1),
              st("compile (changed Swift and Rust)", "pending", "2026-12-05T20:36:17Z", 2),
              st("cmux-next/compile", "success", "2026-12-05T21:11:15Z", 3),
              st("compile (changed Swift and Rust)", "success", "2026-12-05T21:12:17Z", 4)]
GOLDEN_RED = [st("nightly-golden/compile", "failure", "2026-12-05T21:29:24Z", 9, REDECL, "https://golden/run")]
GOLDEN_GREEN = [st("nightly-golden/compile", "success", "2026-12-05T21:29:24Z", 9)]


class StaleGitHub(StatusGitHub):
    """The 12-05 base: #75012 (sharing CmuxNextMobile) landed between #74898's compile start and its merge."""

    def __init__(self, base_files, golden_seq, merge_files=(SUPERVISOR, "cmux-next-ios/PROTOCOL.md"), **kw):
        super().__init__([[]], [HEAD_74898], **kw)
        self.base_files, self.merge_files, self.golden_seq, self.golden_reads = base_files, merge_files, golden_seq, 0
        self.until = None

    def statuses(self, sha):
        if sha == NEXT_74898:
            self.golden_reads += 1
            return self.golden_seq[min(self.golden_reads, len(self.golden_seq)) - 1]
        if sha == MERGE_74898:
            return []
        return super().statuses(sha)

    def commit(self, sha):
        return {"sha": sha, "parents": [{"sha": PARENT_74898}], "files": [{"filename": f} for f in self.merge_files]}

    def commit_before(self, ref, until):
        self.until = until
        return BASE_THEN

    def compare(self, base, head):
        if head == "feat-cmux-next":
            return {"commits": [{"sha": NEXT_74898}]}
        return {"files": [{"filename": f} for f in self.base_files],
                "commits": [{"sha": "7ee9afc51b34", "commit": {"message": "mobile: a Mac says why (#75012)"}}]}


class StaleBaseCompile(unittest.TestCase):
    def drive(self, gh, **kw):
        clock = Clock()
        gh.clock = clock
        logs = []
        return mbc.act(PR_74898, gh, wait_s=80 * 60, poll_s=60, now=clock.now, sleep=clock.sleep, log=logs.append,
                       **kw), clock, logs

    def test_compile_units(self):
        self.assertEqual(mbc.compile_unit(SUPERVISOR), "Packages/macOS/CmuxNext/Sources/CmuxNextMobile/")
        self.assertEqual(mbc.compile_unit("cmux-next-ios/rust/crates/cmux-mobile-host/src/control.rs"),
                         "cmux-next-ios/rust/crates/cmux-mobile-host/")
        self.assertEqual(mbc.compile_unit("cmux-tui/foo/src/lib.rs"), "cmux-tui/foo/")
        self.assertEqual(mbc.compiled_units(["docs/x.md", "cmux-next-ios/PROTOCOL.md"]), set())

    def test_green_compile_start_is_the_oldest_pending_before_green(self):
        self.assertEqual(mbc.green_compile_start([], HEAD_74898, MERGED_74898), "2026-12-05T20:32:48Z")

    def test_cmux_74898_a_green_compile_on_a_stale_base_is_paged_when_the_merged_result_is_red(self):
        gh = StaleGitHub([SUPERVISOR], [[]] * 16 + [GOLDEN_RED])  # the golden verdict 17 min after the merge
        what, clock, _ = self.drive(gh)
        self.assertEqual(gh.until, "2026-12-05T20:32:48Z")
        self.assertEqual(what, "reverted")
        self.assertIn(mbc.STALE_MARKER, gh.posted[0])  # the warning, before any verdict
        self.assertIn("#75012", gh.posted[0])
        self.assertIn("`Packages/macOS/CmuxNext/Sources/CmuxNextMobile/`", gh.posted[0])
        self.assertIn(mbc.PAGE_MARKER, gh.posted[1])
        self.assertIn("invalid redeclaration of 'SessionExposureError'", gh.posted[1])
        self.assertIn("https://golden/run", gh.posted[1])
        self.assertEqual(gh.reverts[0][1], MERGE_74898)
        self.assertLessEqual(clock.t, (16 + 15 + 1) * 60)  # page at the verdict, revert 15 min later

    def test_before_this_fix_the_same_merge_read_green(self):
        # the bug: every compile green at the merge ended in one read, nothing posted
        self.assertEqual(mbc.late_compiles(mbc.status_runs(HEAD_74898), MERGED_74898), {})

    def test_the_gate_starts_the_check_job_for_a_stale_base(self):
        import tempfile
        with tempfile.NamedTemporaryFile("r", suffix=".out") as out:
            mbc.gate(PR_74898, StaleGitHub([SUPERVISOR], [GOLDEN_RED]), output=out.name)
            self.assertEqual(out.read(), "need=true\n")

    def test_a_merged_result_that_compiles_ends_green_after_the_warning(self):
        gh = StaleGitHub([SUPERVISOR], [GOLDEN_GREEN])
        what, _, _ = self.drive(gh)
        self.assertEqual((what, len(gh.posted), gh.reverts), ("stale-green", 1, []))

    def test_a_base_merge_in_other_modules_is_not_stale(self):
        gh = StaleGitHub(["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Row.swift", "docs/a.md"], [GOLDEN_RED])
        what, _, _ = self.drive(gh)
        self.assertEqual((what, gh.posted), ("green", []))

    def test_a_red_in_another_module_does_not_page(self):
        other = [st("nightly-golden/compile", "failure", "2026-12-05T21:29:24Z", 9,
                    "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Row.swift:1:1: error: x")]
        gh = StaleGitHub([SUPERVISOR], [other])
        what, _, _ = self.drive(gh)
        self.assertEqual((what, len(gh.posted), gh.reverts), ("stale-unknown", 1, []))

    def test_an_ack_or_a_fix_naming_the_pr_stops_the_revert(self):
        fix = {"number": 75227, "title": "Mac: one SessionExposureError (base red: #74898 and #75012 both added it)"}
        gh = StaleGitHub([SUPERVISOR], [GOLDEN_RED], open_prs=[fix])
        self.assertEqual(self.drive(gh)[0], "acked")

    def test_the_warning_is_posted_once(self):
        gh = StaleGitHub([SUPERVISOR], [GOLDEN_GREEN], comments=[{"user": {"login": BOT}, "body": mbc.STALE_MARKER,
                                                                  "created_at": MERGED_74898}])
        self.assertEqual((self.drive(gh)[0], gh.posted), ("stale-green", []))


if __name__ == "__main__":
    unittest.main()
