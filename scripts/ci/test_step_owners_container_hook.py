"""step_owners places a log of a job run through a custom container implementation (the ctl pool's runner-hook.sh):
the hook prints its own `Run '/path/hook.sh'` header for "Initialize containers" and "Stop containers" and again
after each step's own header (container_hook). hq#53134 at 0c09e4e0 (run 48787926062, job 149993014533, 2026-12-11):
polling-guard failed "Every remote action pinned to a commit SHA" on the base's unpinned `actions/checkout@v4`, its
section ending "Executing the custom container implementation failed. Please contact your self hosted runner
administrator.", and base_red_excuse.py refused it own_red ("its log does not map one to one onto its steps"): about
two headers per step. The rows below are that log's headers and stamps, each section cut to a few lines."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import failed_steps_log as fsl  # noqa: E402

HOOK = "##[group]Run '/opt/cmux-runner-slots-ctl-linux/bin/runner-hook.sh'"
CHECKOUT = "actions/checkout@de0fac2e4500dabe0009e67214ff5f5447ce83dd"
CUSTOM_FAILED = ("##[error]Executing the custom container implementation failed. Please contact your self hosted "
                 "runner administrator.")


def step(n, name, conclusion, start, end):
    return {"number": n, "name": name, "status": "completed", "conclusion": conclusion,
            "started_at": f"2026-12-11T13:{start}Z", "completed_at": f"2026-12-11T13:{end}Z"}


def job_149993014533():
    return {"steps": [
        step(1, "Set up job", "success", "01:34", "01:37"),
        step(2, "Initialize containers", "success", "01:37", "10:20"),
        step(3, f"Run {CHECKOUT}", "success", "10:20", "10:53"),
        step(17, "Action pin tests", "success", "11:21", "11:22"),
        step(18, "Every remote action pinned to a commit SHA", "failure", "11:22", "11:24"),
        step(19, "unittest.main() is each test file's last statement", "success", "11:24", "11:31"),
        step(28, f"Post Run {CHECKOUT}", "success", "13:38", "13:38"),
        step(29, "Stop containers", "success", "13:38", "13:39"),
        step(30, "Complete job", "success", "13:39", "13:39"),
    ]}


def hook_call(stamp):
    return [(stamp, HOOK), (stamp, "shell: /usr/bin/bash --noprofile --norc -e -o pipefail {0}"),
            (stamp, "##[endgroup]")]


def rows(hook=HOOK):
    out = [("01:34.7562233", "##[group]GITHUB_TOKEN Permissions"), ("01:35.3842718", "Complete job name: polling-guard"),
           ("01:37.8863419", hook), ("01:38.1471047", "cmux runner-hook: asked the controller for a machine"),
           ("10:20.7718368", f"##[group]Run {CHECKOUT}"), ("10:20.7718999", "with:"),
           *hook_call("10:20.8010817"), ("10:22.8268913", "##[group]Getting Git version info"),
           ("10:53.1463072", "##[group]Removing auth"),
           ("11:21.7676498", "##[group]Run python3 tools/agent-guards/test_action_pins.py"),
           *hook_call("11:21.7794808"), ("11:22.0755181", "OK"),
           ("11:22.0859540", "##[group]Run python3 tools/agent-guards/action_pins.py --root ."),
           *hook_call("11:22.0976907"),
           ("11:24.9371987", ".github/workflows/fleet-reconciler-replay.yml:37: `actions/checkout@v4` is not pinned"
                             " to a commit SHA (OWNER/REPO@<40 hex> # vX.Y.Z)"),
           ("11:24.9461614", "##[error]Process completed with exit code 1."),
           ("11:24.9664745", CUSTOM_FAILED),
           ("11:24.9701891", "##[group]Run python3 tools/agent-guards/test_unittest_main_last.py"),
           *hook_call("11:24.9855059"), ("11:31.6000000", "OK"),
           ("13:38.2350539", "Post job cleanup."), *hook_call("13:38.2444524"),
           ("13:38.8898495", "git version 2.56.1"),
           *hook_call("13:38.9149991"), ("13:39.1000000", "cmux runner-hook: released the machine")]
    return out


def log(hook=HOOK):
    return "".join(f"2026-12-11T13:{stamp}Z {text}\n" for stamp, text in rows(hook))


def statuses(owned):
    return {status for _, _, status in owned}


class ContainerHookJob(unittest.TestCase):
    """Detector for hq#53134: a custom container implementation's per-step hook header is its step's, not a step."""

    def test_the_hook_job_is_placed_and_only_the_failed_step_is_failed(self):
        owned = fsl.step_owners(job_149993014533(), log(), step_names=fsl.STEP_NAMES_UNKNOWN)
        failed = [line for line, _, status in owned if status == fsl.FAILED]
        self.assertNotIn(fsl.AMBIGUOUS, statuses(owned))
        self.assertTrue(any("fleet-reconciler-replay.yml:37" in line for line in failed), failed)
        self.assertTrue(any("custom container implementation failed" in line for line in failed), failed)
        self.assertFalse(any("test_unittest_main_last" in line or "test_action_pins" in line for line in failed))

    def test_failed_steps_log_keeps_the_red_step(self):
        text = fsl.failed_steps_log(job_149993014533(), log(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertIn("fleet-reconciler-replay.yml:37", text)
        self.assertNotIn("test_unittest_main_last", text)

    def test_the_hook_is_found_only_in_initialize_containers(self):
        job = job_149993014533()
        job["steps"][1]["name"] = "Initialize the cache"
        owned = fsl.step_owners(job, log(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_a_silent_step_with_only_a_hook_call_places_nothing(self):
        job = job_149993014533()
        texts = rows()
        cut = texts.index(("11:24.9701891", "##[group]Run python3 tools/agent-guards/test_unittest_main_last.py"))
        silent = texts[:cut] + texts[cut + 1:]
        owned = fsl.step_owners(job, "".join(f"2026-12-11T13:{s}Z {t}\n" for s, t in silent),
                                step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_the_failure_given_to_the_wrong_step_places_nothing(self):
        job = job_149993014533()
        job["steps"][4]["conclusion"], job["steps"][5]["conclusion"] = "success", "failure"
        owned = fsl.step_owners(job, log(), step_names=fsl.STEP_NAMES_UNKNOWN)
        self.assertEqual({fsl.AMBIGUOUS}, statuses(owned))

    def test_step_starts_skips_each_steps_hook_call(self):
        texts = fsl.lines_of(log())
        heads = [texts[n] for n in fsl.step_starts(texts, HOOK)]
        self.assertEqual(7, len(heads))  # the printing steps: every one but "Set up job" and "Complete job"
        self.assertEqual([HOOK, HOOK], [heads[0], heads[-1]])
        self.assertEqual(12, len(fsl.step_starts(texts)))  # without the hook: five steps print two headers each


if __name__ == "__main__":
    unittest.main()
