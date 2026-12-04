"""cmux-next-base-linux.yml's routed step names as red only the steps that failed on both passes.

Run 46298104797 (11-29 20:09Z) failed 20 steps on the first pass and 11 on the `--only` re-run, yet its
`Failed twice on this tip` line named all 20: nine timeouts under the first pass's load read as red. The test runs the
step's own script with a stub `ci/run` that fails a chosen set of steps on each pass.
"""
from __future__ import annotations

import os
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-base-linux.yml"


def routed_step_script() -> str:
    wf = yaml.safe_load(WORKFLOW.read_text())
    for job in wf["jobs"].values():
        for step in job.get("steps", []):
            run = step.get("run") or ""
            if "Failed twice on this tip" in run:
                return run
    raise AssertionError("no step in cmux-next-base-linux.yml prints 'Failed twice on this tip'")


def run_step(first: list[str], second: list[str] | None, *, second_setup: bool = False) -> tuple[int, str, str]:
    """first/second: the steps each pass fails (second None: the second pass passes)."""
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp)
        (work / "ci").mkdir()
        lines_first = "".join(f"echo '::error title=x::step {s} exited 1; see its log group'\n" for s in first)
        lines_second = "".join(f"echo '::error title=x::step {s} ran past its 300 s; see its log group'\n"
                               for s in (second or []))
        if second_setup:
            lines_second += "echo '::error title=x::step setup (rust) ran past its 180 s'\n"
        stub = work / "ci" / "run"
        stub.write_text(textwrap.dedent("""\
            #!/usr/bin/env bash
            if [[ " $* " == *" --only "* || -e "$RUNNER_TEMP/ran-once" ]]; then
            {second}  exit {second_rc}
            fi
            touch "$RUNNER_TEMP/ran-once"
            {first}exit {first_rc}
            """).format(first=lines_first, first_rc=1 if first else 0,
                        second=lines_second, second_rc=0 if second is None and not second_setup else 1))
        stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
        temp = work / "runner-temp"
        temp.mkdir()
        summary = work / "summary.md"
        env = dict(os.environ, RUNNER_TEMP=str(temp), GITHUB_STEP_SUMMARY=str(summary), TABLE_JOB="linux")
        env.pop("PATHS_FILE", None)
        proc = subprocess.run(["bash", "-e", "-c", routed_step_script()], cwd=work, env=env,
                              capture_output=True, text=True, timeout=60)
        return proc.returncode, proc.stdout, summary.read_text() if summary.exists() else ""


def line(out: str, prefix: str) -> str:
    found = [l for l in out.splitlines() if l.startswith(prefix)]
    return found[-1] if found else ""


class FailedTwiceNamesOnlyRepeatReds(unittest.TestCase):
    def test_steps_that_pass_again_are_flaky_not_red(self) -> None:
        rc, out, summary = run_step(["a-step", "b-step", "c-step"], ["b-step"])
        self.assertEqual(rc, 1)
        self.assertEqual(line(out, "::error::Failed twice"), "::error::Failed twice on this tip: b-step")
        self.assertIn("so they are not red: a-step,c-step", out)
        self.assertIn("Failed once and passed when run again (flaky, not red): a-step,c-step", summary)

    def test_all_fail_again_names_all(self) -> None:
        rc, out, _ = run_step(["a-step", "b-step"], ["a-step", "b-step"])
        self.assertEqual(rc, 1)
        self.assertEqual(line(out, "::error::Failed twice"), "::error::Failed twice on this tip: a-step,b-step")
        self.assertNotIn("Flaky on the base", out)

    def test_second_pass_green_is_flaky(self) -> None:
        rc, out, _ = run_step(["a-step"], None)
        self.assertEqual(rc, 0)
        self.assertIn("passed when run again, so the base is not red: a-step", out)

    def test_second_pass_setup_failure_keeps_every_step(self) -> None:
        rc, out, _ = run_step(["a-step", "b-step"], [], second_setup=True)
        self.assertEqual(rc, 1)
        self.assertEqual(line(out, "::error::Failed twice"), "::error::Failed twice on this tip: a-step,b-step")

    def test_first_pass_green_exits_zero(self) -> None:
        rc, out, _ = run_step([], None)
        self.assertEqual(rc, 0)
        self.assertNotIn("Failed", out)


if __name__ == "__main__":
    unittest.main()
