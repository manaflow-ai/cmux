"""A script's time bound kills the whole process group, never just the process it exec'd.

`perl -e 'alarm N; exec @ARGV'` kills only the exec'd process; whatever it started (git fetch's
git-remote-https, a shell's children) is reparented to launchd and outlives the step. A nightly failed on
exactly that (run 48627729652, "Refuse stray processes before the source adoption").
"""
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
ROOTS = ['scripts']
# scripts/ci is cmux-infra's copy (cmux/scripts/ci there); its guard is cmux-infra's tools/test_alarm_reaps_its_group.py.
SKIP = ['/node_modules/', 'scripts/ci/']
EXEC_ONLY = re.compile(r"alarm (?:shift|\d+|%d|\$t); exec @ARGV")
# Quote-free and backslash-free, so it pastes unchanged into shell single quotes, Python strings and JS templates.
GROUP_BOUND = '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)'


def _files():
    for r in ROOTS:
        for p in sorted((ROOT / r).rglob("*")):
            rel = p.relative_to(ROOT).as_posix()
            if p.is_file() and p.suffix not in (".md", ".json", ".png") and not any(s in rel for s in SKIP):
                yield p


class AlarmReapsItsGroup(unittest.TestCase):
    def test_no_script_bounds_a_command_with_an_exec_only_alarm(self):
        hits = []
        for p in _files():
            try:
                text = p.read_text(encoding="utf-8")
            except (UnicodeDecodeError, OSError):
                continue
            hits += [f"{p.relative_to(ROOT)}:{n}" for n, line in enumerate(text.splitlines(), 1)
                     if EXEC_ONLY.search(line)]
        self.assertEqual(hits, [], "an exec-only alarm leaves the command's children running; use GROUP_BOUND")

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
