#!/usr/bin/env python3
"""Every background helper a nightly job starts is joined or stopped before the job's next stray-process fence.

`background_build.py start` runs a helper in its own process group beside the steps after it. The fences
(`refuse_stray_processes.py`, before the Sparkle, notary and publication keys) refuse any process of the job that
outlived its step, by design. A helper that a later step joins only after a fence fails the job whenever it is
still running when the fence looks: run 49012428062 (2026-12-12) refused the Sparkle key because the advisory
size budget, started beside the launch smoke, was still downloading the previous DMG (5 processes:
background_build.py _supervise, verify-final-dmg-bundle-size-budget.sh, github-release-download.sh, curl).

This reads each job's steps in order, with the step scripts they call (one-job.sh by its case arm), and checks
that no helper is started and left unjoined when a fence runs. A join (even a bounded one) or a stop counts:
both leave nothing running past the step.
"""

from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

# tests/process_gone.py by path: `python3 -I` puts no script folder on sys.path.
_process_gone_spec = importlib.util.spec_from_file_location("process_gone", Path(__file__).resolve().parent / "process_gone.py")
process_gone = importlib.util.module_from_spec(_process_gone_spec)
_process_gone_spec.loader.exec_module(process_gone)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
STEPS_DIR = ROOT / "scripts/ci/nightly-steps"

FENCE = "refuse_stray_processes.py"
# `python3 ".../background_build.py" start --state DIR NAME -- ...`, `"$background_build" join --state DIR NAME`,
# `... stop --state DIR [NAME]`. The name stays on the subcommand's line.
HELPER = re.compile(r"background_build\S*[ \t]+(start|join|stop)[ \t]+--state[ \t]+\S+(?:[ \t]+(\"?\$?\{?[A-Za-z_][\w-]*\}?\"?))?")
STEP_SCRIPT = re.compile(
    r"(?:scripts/ci/|\$PUBLISH_TOOLING/ci/|\$\{PUBLISH_TOOLING\}/ci/|\$s\b)"
    r"(?:nightly-steps/)?([\w.-]+\.sh)\"?(?:[ \t]+\"?([A-Za-z][\w-]*)\"?)?"
)
FOR_LOOP = re.compile(r"for[ \t]+(\w+)[ \t]+in[ \t]+([^;\n]+);")


def case_arm(text: str, arm: str) -> str | None:
    """The body of `ARM)` up to its `;;` or the next arm, whichever comes first."""
    head = re.search(rf"^[ \t]*{re.escape(arm)}\)[ \t]*$", text, re.M)
    if not head:
        return None
    body = text[head.end():]
    end = re.search(r"^[ \t]*;;|^[ \t]*[A-Za-z][\w|-]*\)[ \t]*$", body, re.M)
    return body[: end.start()] if end else body


def step_text(run: str, seen: frozenset[tuple[str, str]] = frozenset()) -> str:
    """The step's run block, then the body of each nightly-steps script it calls (only the arm it names),
    and so on down: a step script that runs another one (sign-app-bundle-step.sh joins the Chromium fetch
    in sign-fetch-published-chromium.sh) hides nothing from the fences."""
    parts = [run]
    for script, arm in STEP_SCRIPT.findall(run):
        path = STEPS_DIR / script
        if (script, arm) in seen or not path.is_file():
            continue
        text = path.read_text()
        parts.append(step_text(case_arm(text, arm) or text if arm else text, seen | {(script, arm)}))
    return "\n".join(parts)


def helper_calls(text: str) -> list[tuple[str, set[str] | None]]:
    """(verb, names) in order; names None for a stop of every helper."""
    loops = {var: set(words.split()) for var, words in FOR_LOOP.findall(text)}
    calls = []
    for verb, raw in HELPER.findall(text):
        name = raw.strip('"')
        if not name or name in ("--", "\\"):
            calls.append((verb, None if verb == "stop" else set()))
        elif name.startswith("$"):
            var = name.strip("${}")
            calls.append((verb, loops.get(var, set())))
        else:
            calls.append((verb, {name}))
    return calls


def unjoined_at_fences(job: dict) -> list[tuple[int, str, set[str]]]:
    live: set[str] = set()
    found = []
    for index, step in enumerate(job.get("steps") or []):
        run = step.get("run") or ""
        if FENCE in run:
            if live:
                found.append((index, step.get("name", f"step {index}"), set(live)))
            continue
        for verb, names in helper_calls(step_text(run)):
            if verb == "start":
                live |= names or set()
            elif names is None:
                live.clear()
            else:
                live -= names
    return found


class HelpersJoinedBeforeStrayFenceTests(unittest.TestCase):
    def test_shadow_wait_reaps_a_stalled_client_before_the_next_fence(self):
        # Run 49525869914 timed out the whole action. Its tracked wait client was still
        # alive at the pre-Sparkle fence despite the client having a five-second deadline.
        action = yaml.safe_load((ROOT / ".github/actions/nightly-sign-shadow/action.yml").read_text())
        compare = next(step["run"] for step in action["runs"]["steps"] if "LIVE_APP" in step.get("env", {}))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "signer-shadow.json").write_text('{"id":"fixture"}')
            client = root / "client"
            client.write_text("""#!/usr/bin/env python3
import os, signal, sys, time
from pathlib import Path
assert sys.argv[1:5] == ["wait", "fixture", "--deadline", "1s"]
signal.signal(signal.SIGTERM, signal.SIG_IGN)
Path(os.environ["RUNNER_TEMP"], "pid").write_text(str(os.getpid()))
time.sleep(5)
sys.exit(1)
""")
            client.chmod(0o755)
            summary = root / "summary"
            env = dict(PATH=os.environ["PATH"], RUNNER_TEMP=directory, LIVE_APP=directory,
                       GITHUB_STEP_SUMMARY=str(summary), CMUX_CI_CLIENT=str(client), DEADLINE="1s")
            result = subprocess.run(["bash", "-c", compare], cwd=ROOT, env=env, timeout=10,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("not finished", summary.read_text())
            self.assertTrue(process_gone.died(int((root / "pid").read_text())), "the stalled wait client outlived the step")

    def test_no_helper_runs_into_a_stray_process_fence(self):
        jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
        fenced = [name for name, job in jobs.items() if FENCE in str(job.get("steps"))]
        self.assertIn("nightly-next-one", fenced)
        for name in fenced:
            with self.subTest(job=name):
                self.assertEqual(unjoined_at_fences(jobs[name]), [],
                                 "a background_build.py helper is still running at a stray-process fence; "
                                 "join or stop it in a step before the fence")

    def test_the_size_budget_is_not_a_background_helper_before_the_fence(self):
        # #81609 moved the size budget after publication; it must not be started beside the smoke again.
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["nightly-next-one"]["steps"]
        names = [s.get("name") for s in steps]
        self.assertNotIn("Start the bundle size budget", names)

    def test_the_lint_sees_a_helper_left_running(self):
        job = {"steps": [
            {"name": "start", "run": 'python3 "$X/background_build.py" start --state "$S" slow -- bash slow.sh'},
            {"name": "fence", "run": f'python3 "$X/{FENCE}"'},
            {"name": "late join", "run": 'python3 "$X/background_build.py" join --state "$S" slow'},
        ]}
        self.assertEqual(unjoined_at_fences(job), [(1, "fence", {"slow"})])
        job["steps"].insert(1, {"name": "join", "run": 'python3 "$X/background_build.py" join --state "$S" slow --timeout 9 \\\n'
                                                      '  || python3 "$X/background_build.py" stop --state "$S" slow'})
        self.assertEqual(unjoined_at_fences(job), [])
        # A stop of every helper clears them all; a looped join clears the loop's names.
        self.assertEqual(helper_calls('background_build.py stop --state "$S"\nfi'), [("stop", None)])
        self.assertEqual(helper_calls('for name in a b; do\n  background_build.py join --state "$S" "$name"\ndone'),
                         [("join", {"a", "b"})])
        # One arm of a step script, not the arm after it (the size budget's join arm follows deltas-join).
        script = "case $1 in\n  a)\n    echo a\n    ;;\n  b)\n    echo b\n    ;;\nesac\n"
        self.assertEqual(case_arm(script, "a").strip(), "echo a")
        self.assertEqual(case_arm(script.replace("    ;;\n  b)", "  b)"), "a").strip(), "echo a")


if __name__ == "__main__":
    unittest.main()
