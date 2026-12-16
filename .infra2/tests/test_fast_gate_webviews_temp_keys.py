"""Webviews checks compare a failing check's output with the base's; a temp path's random part never makes a finding new.

`fast_gate_webviews_checks.key` already drops a `mktemp -d` dir's `.XXXXXX` suffix (cmux#54186, run 46043766720).
Three other temp names reach the same comparison with a random part it kept:
- Python's tempfile names (`/tmp/tmpk3j_x9ab`), which a check's helper prints when it
  fails inside one;
- a GitHub-hosted runner's `$RUNNER_TEMP/<uuid>` dirs (`/home/runner/work/_temp/eb5d63b3-9d0e-...`);
- an Oxlint diagnostic or a workflow-command finding whose path lies under a temp dir: those are keyed by their own
  parser, which unrooted them but never dropped the temp suffix, so a base diagnostic in a mktemp dir read as new.
Each case: two runs that differ only by the temp name compare equal; a different finding still counts as new.
Run: python3 cmux/tests/test_fast_gate_webviews_temp_keys.py -v
"""
from __future__ import annotations

import sys
import unittest
import contextlib
import io
import os
import threading
import time
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_webviews_checks as checks  # noqa: E402


class TempKeys(unittest.TestCase):
    def test_python_tempfile_names_key_alike(self):
        def red(name: str) -> str:
            return f"Error: ENOENT: no such file or directory, open '/tmp/{name}/out.json'\n"
        self.assertEqual(checks.added(red("tmpk3j_x9ab"), red("tmpq81zzr0c")), [])
        mac = "/private/var/folders/xy/abc123/T"
        self.assertEqual(checks.added(f"open {mac}/tmpk3j_x9ab/a\n", f"open {mac}/tmp0a9b8c7d/a\n"), [])

    def test_runner_temp_uuid_dirs_key_alike(self):
        def red(uuid: str) -> str:
            return f"failed to read /home/runner/work/_temp/{uuid}/report.json\n"
        self.assertEqual(checks.added(red("eb5d63b3-9d0e-4488-8fff-e5c3d64f3eb8"),
                                      red("70924a2b-998f-4bba-b202-a5b9bfba79d2")), [])

    def test_a_diagnostic_under_a_temp_dir_keys_alike(self):
        def diag(suffix: str) -> str:
            return ("  x typescript(TS2307): Cannot find module 'happy-dom'.\n"
                    f"   ,-[/tmp/web-check.{suffix}/src/a.ts:3:1]\n"
                    "  3 | import 'happy-dom'\n"
                    "    `----\n")
        self.assertEqual(checks.added(diag("QNX9SC"), diag("a1B2c3")), [])

    def test_a_different_finding_is_still_new(self):
        base = "failed to read /home/runner/work/_temp/eb5d63b3-9d0e-4488-8fff-e5c3d64f3eb8/report.json\n"
        merge = base.replace("eb5d63b3", "11111111") + "Error: open '/tmp/tmpk3j_x9ab/other.json'\n"
        self.assertEqual(checks.added(merge, base), ["Error: open '/tmp/tmpk3j_x9ab/other.json'"])
        # A real directory that only looks like a temp root keeps its whole name.
        self.assertEqual(checks.added("read /srv/tmpk3j_x9ab/a\n", "read /srv/tmpq81zzr0c/a\n"),
                         ["read /srv/tmpk3j_x9ab/a"])



class ParallelBaseReruns(unittest.TestCase):
    """Failing checks run their base comparisons in parallel and produce byte-identical output and
    verdicts to serial execution (WEBVIEWS_CHECKS_JOBS=1)."""

    def test_parallel_base_reruns_overlap_and_match_serial_output(self):
        selected = [
            "check:effect-cleanup",
            "check:browser-lanes",
            "check:fixed-waits",
            "check:design-tokens",
        ]
        merge_outputs = {
            "check:effect-cleanup": (1, "src/a.ts:10: base lint error\n"),
            "check:browser-lanes": (1, "src/b.ts:20: base lane error\nsrc/b.ts:25: pr new error\n"),
            "check:fixed-waits": (0, ""),
            "check:design-tokens": (1, "src/c.ts:5: base token error\n"),
        }
        base_outputs = {
            "check:effect-cleanup": (1, "src/a.ts:10: base lint error\n"),
            "check:browser-lanes": (1, "src/b.ts:20: base lane error\n"),
            "check:design-tokens": (1, "src/c.ts:5: base token error\n"),
        }

        def run_with(jobs: str, delay_s: float):
            active = 0
            max_base_active = 0
            lock = threading.Lock()
            base_root = Path("/tmp/fake-base-tree/webviews")

            class FakeBase:
                def __init__(self, repo, base):
                    self.calls = 0

                def webviews(self):
                    self.calls += 1
                    return base_root

                def close(self):
                    pass

            def fake_run(webviews_dir: Path, check: str, fixit: bool = False):
                nonlocal active, max_base_active
                if webviews_dir == base_root:
                    with lock:
                        active += 1
                        max_base_active = max(max_base_active, active)
                    time.sleep(delay_s)
                    with lock:
                        active -= 1
                    return base_outputs[check]
                return merge_outputs[check]

            buf = io.StringIO()
            t0 = time.monotonic()
            with mock.patch.dict(os.environ, {"WEBVIEWS_CHECKS_JOBS": jobs}), \
                 mock.patch.object(checks, "BaseTree", FakeBase), \
                 mock.patch.object(checks, "run_check", side_effect=fake_run), \
                 mock.patch.object(checks, "crash_retried", side_effect=lambda w, c, rc, out, f=False: (rc, out, False)), \
                 mock.patch.object(Path, "is_file", return_value=True), \
                 contextlib.redirect_stdout(buf):
                rc = checks.main(["--base", "deadbeefcafe0123456789", "--no-install",
                                  *[arg for c in selected for arg in ("--only", c)]])
            return rc, buf.getvalue(), time.monotonic() - t0, max_base_active

        rc_serial, out_serial, dt_serial, conc_serial = run_with("1", 0.12)
        rc_parallel, out_parallel, dt_parallel, conc_parallel = run_with("4", 0.12)

        self.assertEqual(rc_serial, 1)
        self.assertEqual(rc_parallel, rc_serial)
        self.assertEqual(out_parallel, out_serial, "parallel base reruns must preserve exact stdout and verdict order")
        self.assertEqual(conc_serial, 1)
        self.assertGreaterEqual(conc_parallel, 2, "failing base checks must execute concurrently")
        self.assertLess(dt_parallel, dt_serial * 0.7,
                        f"expected parallel ({dt_parallel:.3f}s) faster than serial ({dt_serial:.3f}s)")

if __name__ == "__main__":
    unittest.main()
