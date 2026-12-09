#!/usr/bin/env python3
"""The cmux-tui build queue has depth one: one build in flight, and the first push after it ends builds the tip.

On 2026-12-01 a change merged to feat-cmux-next at 10:09Z (da98c7f0663a) was in no tryable build 50 minutes later,
and neither were the four merges after it: `cmux app try <sha>` needs cmux-tui/<sha>/mac-live.json, and each of
their cmux-tui-artifacts.yml runs ended green with tree-preflight and every build skipped. base-coalesce.yml gave the
10:00Z wall-clock window to its first push and dropped every later push of the hour, whether or not a build was
running, so the channel sat 100 commits behind the tip; the 08:00Z and 09:00Z builds meanwhile overlapped on the
same builders.

The rule since (`until_done: true`): a push runs when no run of the key is in flight. A run that claims the queue
records `-s-EPOCH-RUNID`; the caller's coalesce-ended job records `-e-EPOCH-RUNID` when its builds and tree
publication are over, whatever their result. A claim older than HOLD minutes with no end marker (a run that died)
no longer holds the queue. This test runs base-coalesce.yml's own scripts under bash and checks how
.github/workflows/cmux-tui-artifacts.yml calls them.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
COALESCE = ROOT / ".github" / "workflows" / "base-coalesce.yml"
ARTIFACTS = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"

KEY = "cmux-tui-artifacts"
SHA = "da98c7f0663a8077ee254e0460e49817bdb87165"
LAST = "7af45d4e6dd0" + "0" * 28
RUN = "46623774919"
T0 = 1_796_119_200  # the claim's second; only differences matter


def jobs(path: Path) -> dict:
    return yaml.safe_load(path.read_text())["jobs"]


def step(job: str, name: str) -> dict:
    for s in jobs(COALESCE)[job]["steps"]:
        if s.get("name") == name:
            return s
    raise AssertionError(f"base-coalesce.yml's {job} job has no step {name!r}")


def run_step(job: str, name: str, **env: str) -> tuple[dict[str, str], str]:
    with tempfile.TemporaryDirectory() as tmp:
        out = Path(tmp) / "out"
        out.touch()
        full = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"), "KEY": KEY, "HOLD_MINUTES": "60", "GITHUB_SHA": SHA,
            "GITHUB_RUN_ID": RUN, "GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary"),
            **env,
        }
        done = subprocess.run(["bash", "-c", step(job, name)["run"]], cwd=tmp, env=full, check=True,
                              capture_output=True, text=True)
        return dict(line.split("=", 1) for line in out.read_text().splitlines() if "=" in line), done.stdout


def decide(*, until_done: str = "1", in_flight: str = "", ended: str = "", claimed: str = "", own_hit: str = "",
           now: int = T0) -> dict[str, str]:
    got, _ = run_step(
        "coalesce", "Decide", ON="1", DIRECT="0", UNTIL_DONE=until_done, IN_FLIGHT=in_flight, ENDED=ended,
        CLAIMED=claimed, OWN_HIT=own_hit, LAST_KEY=f"base-coalesce-{KEY}-t-{LAST}", RETRY="", RETRIED="", ROUND="",
        WINDOW="498922", NOW=str(now))
    return got


def in_flight(started_key: str, *, now: int, hold: str = "60") -> str:
    got, _ = run_step("coalesce", "Is that run still inside its bound?", STARTED=started_key, NOW=str(now),
                      HOLD_MINUTES=hold)
    return got.get("id", "")


class Queue:
    """The Actions cache entries the steps read and write, and the steps run in the job's order."""

    def __init__(self) -> None:
        self.started: list[str] = []  # newest last
        self.ended: set[str] = set()

    def push(self, now: int) -> dict[str, str]:
        flight = in_flight(f"base-coalesce-{KEY}-s-{self.started[-1]}", now=now) if self.started else ""
        got = decide(in_flight=flight, ended="true" if flight in self.ended else "", now=now)
        if got.get("flight"):
            self.started.append(got["flight"])
        return got

    def end(self, flight: str) -> None:
        got, _ = run_step("mark", "Name the run that ended", FLIGHT=flight)
        self.ended.add(got["key"])


class OneBuildInFlight(unittest.TestCase):
    def test_a_push_with_nothing_in_flight_builds_and_claims_the_queue(self) -> None:
        got = decide()
        self.assertEqual((got["run"], got["save"], got["save_window"]), ("true", "true", "false"))
        self.assertEqual(got["flight"], f"{T0}-{RUN}", "the claim names its second and its run")
        self.assertEqual(got["base"], LAST, "it covers every commit since the last tip that ran")

    def test_a_push_during_a_build_builds_nothing(self) -> None:
        got = decide(in_flight=f"{T0 - 540}-46622000000")
        self.assertEqual(got["run"], "false")
        self.assertEqual(got["save"], "false", "it claims nothing, so it never marks the queue ended")
        self.assertNotIn("flight", got)

    def test_the_first_push_after_the_build_ends_builds_the_tip(self) -> None:
        got = decide(in_flight=f"{T0 - 540}-46622000000", ended="true")
        self.assertEqual(got["run"], "true")
        self.assertEqual(got["flight"], f"{T0}-{RUN}")

    def test_five_merges_during_one_build_then_the_tip(self) -> None:
        """2026-12-01 10:00-11:00Z replayed: the build ends 40 min in and the next merge builds, in the same hour."""
        queue = Queue()
        first = queue.push(T0)
        self.assertEqual(first["run"], "true")
        for minute in (9, 12, 15, 19, 23):  # da98c7f0663a and the four merges after it
            self.assertEqual(queue.push(T0 + minute * 60)["run"], "false", f"merge at +{minute} min")
        queue.end(first["flight"])
        second = queue.push(T0 + 41 * 60)
        self.assertEqual(second["run"], "true", "the first push after the build ended builds, inside the old window")
        self.assertEqual(queue.push(T0 + 42 * 60)["run"], "false", "and it holds the queue in turn")
        queue.end(second["flight"])
        self.assertEqual(queue.push(T0 + 43 * 60)["run"], "true", "a build that ended at once frees the queue at once")

    def test_the_wall_clock_window_dropped_that_push(self) -> None:
        """The rule this replaces: inside a claimed window a push ran nothing, with no build in flight."""
        self.assertEqual(decide(until_done="0", claimed="true")["run"], "false")

    def test_a_run_that_died_holds_the_queue_no_longer_than_the_bound(self) -> None:
        started = f"base-coalesce-{KEY}-s-{T0}-46622000000"
        self.assertEqual(in_flight(started, now=T0 + 59 * 60), f"{T0}-46622000000")
        self.assertEqual(in_flight(started, now=T0 + 60 * 60), "", "past HOLD minutes with no end marker")
        self.assertEqual(in_flight(started, now=T0 + 20 * 60, hold="15"), "")
        self.assertEqual(in_flight(started, now=T0 - 5), "", "a start in the future is not a claim")
        queue = Queue()
        self.assertEqual(queue.push(T0)["run"], "true")
        self.assertEqual(queue.push(T0 + 30 * 60)["run"], "false")
        self.assertEqual(queue.push(T0 + 61 * 60)["run"], "true", "no end marker ever came: the bound frees the queue")

    def test_an_unreadable_start_record_holds_nothing(self) -> None:
        for key in (f"base-coalesce-{KEY}-s-none", f"base-coalesce-{KEY}-s-", f"base-coalesce-{KEY}-s-abc-1"):
            self.assertEqual(in_flight(key, now=T0), "", key)

    def test_a_run_that_claimed_nothing_marks_nothing(self) -> None:
        got, said = run_step("mark", "Name the run that ended", FLIGHT="")
        self.assertNotIn("key", got)
        self.assertIn("nothing to mark", said)


class Wiring(unittest.TestCase):
    def test_the_queue_steps_fail_open_and_the_window_steps_stand_down(self) -> None:
        for name in ("Find the newest run that claimed the queue", "Is that run still inside its bound?",
                     "Has that run ended?", "Record that this run claimed the queue"):
            self.assertTrue(step("coalesce", name).get("continue-on-error"), f"{name}: a failed lookup runs the push")
        self.assertIn("env.UNTIL_DONE != '1'", step("coalesce", "Has this window's run started?")["if"])
        self.assertIn("env.UNTIL_DONE == '1'", step("coalesce", "Find the newest run that claimed the queue")["if"])
        self.assertTrue(step("coalesce", "Find the newest run that claimed the queue")["with"]["lookup-only"])
        self.assertIn("-e-${{ steps.flight.outputs.id }}", step("coalesce", "Has that run ended?")["with"]["key"])
        self.assertIn("-e-${{ steps.ended.outputs.key }}", step("mark", "Save the ended marker")["with"]["key"])
        self.assertIn("-s-${{ steps.decide.outputs.flight }}",
                      step("coalesce", "Record that this run claimed the queue")["with"]["key"])
        coalesce, mark = jobs(COALESCE)["coalesce"], jobs(COALESCE)["mark"]
        self.assertIn("!inputs.mark_ended", coalesce["if"], "the caller's end job never decides a push")
        self.assertIn("inputs.mark_ended", mark["if"])

    def test_cmux_tui_artifacts_builds_one_at_a_time_and_frees_the_queue_when_the_tree_is_out(self) -> None:
        all_jobs = jobs(ARTIFACTS)
        self.assertIn("NEXT_TUI_ARTIFACTS_UNTIL_DONE", str(all_jobs["coalesce"]["with"]["until_done"]))
        self.assertIn("!= '0'", str(all_jobs["coalesce"]["with"]["until_done"]), "on unless the variable turns it off")
        ended = all_jobs["coalesce-ended"]
        self.assertTrue(str(ended["if"]).replace("${{", "").strip().startswith("always()"),
                        "a red, cancelled or skipped build frees the queue too")
        self.assertIn("needs.coalesce.outputs.flight != ''", ended["if"])
        self.assertEqual(ended["with"]["mark_ended"], True)
        self.assertEqual(ended["with"]["flight"], "${{ needs.coalesce.outputs.flight }}")
        self.assertEqual(ended["with"]["key"], all_jobs["coalesce"]["with"]["key"])
        for need in ("coalesce", "build", "build-linux", "publish-tree"):
            self.assertIn(need, ended["needs"], f"the queue is held until {need} is over")
        for late in ("cmux-next-daemon-tests", "point-mac-live-channel", "point-feat-channel", "build-windows"):
            self.assertNotIn(late, ended["needs"], f"{late} takes no builder: the next build does not wait for it")
        self.assertIn("needs.coalesce.outputs.run != 'false'", all_jobs["tree-preflight"]["if"],
                      "a push that did not claim the queue still builds nothing")


if __name__ == "__main__":
    unittest.main()
