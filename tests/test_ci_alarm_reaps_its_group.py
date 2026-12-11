"""A workflow's time bound kills the whole process group, never just the process it exec'd.

Run 48627729652 (nightly-next-one, 2026-12-10): the ci-infra overlay step bounded `git fetch` with
`perl -e 'alarm 50; exec @ARGV'`. SIGALRM killed that git, but the git fetch and git-remote-https it had started
were reparented to launchd and outlived the step; "Refuse stray processes before the source adoption" found the three
and failed the nightly, so NEXT did not publish. The bound now forks the command into its own process group and
kills the group on the alarm or on the runner's INT/TERM.
"""
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
EXEC_ONLY = re.compile(r"alarm[^;'\"]*;\s*exec @ARGV")
GROUP_BOUND = '$t=shift; defined($p=fork) or die "fork $!"; if(!$p){setpgrp; exec @ARGV or die "exec $ARGV[0] $!\\n"} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)'


class AlarmReapsItsGroup(unittest.TestCase):
    def test_no_workflow_bounds_a_command_with_an_exec_only_alarm(self):
        hits = [f"{p.relative_to(ROOT)}:{n}" for p in sorted(WORKFLOWS.glob("*.y*ml"))
                for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1) if EXEC_ONLY.search(line)]
        self.assertEqual(hits, [], "use the process-group bound (see this file's docstring)")

    def test_every_group_bound_in_the_workflows_is_this_one(self):
        uses = [line for p in sorted(WORKFLOWS.glob("*.y*ml"))
                for line in p.read_text(encoding="utf-8").splitlines() if "setpgrp" in line]
        self.assertTrue(uses)
        for line in uses:
            self.assertIn(GROUP_BOUND, line)

    def test_no_plain_run_scalar_holds_the_bound(self):
        # The bound has " : " in it, which ends a plain YAML scalar: `run: perl -e '...'` on one line made nightly.yml
        # unreadable. A step that uses the bound writes `run: |` and the command on the next line.
        hits = [f"{p.relative_to(ROOT)}:{n}" for p in sorted(WORKFLOWS.glob("*.y*ml"))
                for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1)
                if re.match(r"\s*(-\s+)?run:\s+perl -e '\$t=shift", line)]
        self.assertEqual(hits, [], "use `run: |` for a step that runs the bound")

    def test_the_bound_kills_a_grandchild_and_keeps_exit_codes(self):
        with tempfile.TemporaryDirectory() as d:
            pidfile = pathlib.Path(d) / "gc.pid"
            t0 = time.monotonic()
            rc = subprocess.run(["perl", "-e", GROUP_BOUND, "1", "bash", "-c",
                                 f"sleep 60 & echo $! > {pidfile}; wait"]).returncode
            self.assertLess(time.monotonic() - t0, 20)
            self.assertEqual(rc, 142)
            gc = int(pidfile.read_text())
            for _ in range(50):
                if subprocess.run(["kill", "-0", str(gc)], capture_output=True).returncode:
                    break
                time.sleep(0.1)
            else:
                self.fail(f"grandchild {gc} outlived the bound")
        self.assertEqual(subprocess.run(["perl", "-e", GROUP_BOUND, "5", "bash", "-c", "exit 3"]).returncode, 3)


if __name__ == "__main__":
    unittest.main()
