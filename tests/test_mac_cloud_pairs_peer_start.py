"""scripts/ci/mac_cloud_pairs.py's `machine add` is the daemon's first local client; 100 ms later the daemon's
peer-start gate (cmux-tui daemon.rs) starts its saved peers again, lazily, replacing the added peer with one parked
until used, which `machine status` does not wake. 2026-12-16, cmux-ci jobs fbea81ae, 6f2c74d9 and 46e5cd8a: forward
cells read `idle` for 30 s and went red.

The fake acpmux below parks an added peer the way that gate does, unless the daemon was started with the daemon's
switch for peers saved before its start (ACPMUX_PEER_DIAL_AT_START). Real child processes, the real run_cell."""
from __future__ import annotations

import importlib.util
from pathlib import Path
import sys
import tempfile
import types
import unittest
from unittest import mock

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/mac_cloud_pairs.py"
# protocol_skew_check imports the cmux repo's scripts/cmux-next/git_batch, which this tree lays beside it only in
# a cmux checkout; nothing here reads git.
try:
    import git_batch  # noqa: F401
except ImportError:
    sys.modules["git_batch"] = types.ModuleType("git_batch")
SPEC = importlib.util.spec_from_file_location("mac_cloud_pairs", SCRIPT)
pairs = importlib.util.module_from_spec(SPEC)
sys.modules["mac_cloud_pairs"] = pairs
SPEC.loader.exec_module(pairs)

FAKE = """#!/bin/sh
home="$ACPMUX_HOME"; mkdir -p "$home"
case "$1 $2" in
  "daemon run")
    if [ -n "$ACPMUX_PEER_DIAL_AT_START" ]; then touch "$home/dial-at-start"; fi
    echo '{"ready":true,"listen":"127.0.0.1:9"}'; exec sleep 30 ;;
  "machine add") if [ ! -f "$home/dial-at-start" ]; then touch "$home/parked"; fi; exit 0 ;;
  "machine status") if [ -f "$home/parked" ]; then exit 1; fi
    echo '[{"name":"cloud","state":"connected","reachable":true,"build":"b"}]' ;;
  "machine ls") if [ -f "$home/parked" ]; then s=idle; else s=connected; touch "$home/listed"; fi
    echo "{\\"peers\\":[{\\"name\\":\\"cloud\\",\\"state\\":\\"$s\\",\\"remoteBuild\\":\\"b\\"}]}" ;;
esac
"""


# The gate's replacement dialing after `ls` read the first link connected: the first `machine status` reads
# `reconnecting` (2026-12-16, cmux-ci job 5e6ef0d3), the next the machine back.
REPLACED = FAKE.replace('''  "machine status") if [ -f "$home/parked" ]; then exit 1; fi
''', '''  "machine status") if [ -f "$home/listed" ] && [ ! -f "$home/replaced" ]; then touch "$home/replaced"
      echo '[{"name":"cloud","state":"reconnecting","reachable":false}]'; exit 0; fi
''')


class AddBeforeThePeerStartGate(unittest.TestCase):
    def cell(self, tmp: str, fake: str = FAKE):
        sides = []
        for role in ("client", "server"):
            folder = Path(tmp) / role
            folder.mkdir()
            script = folder / "acpmux"
            script.write_text(fake)
            script.chmod(0o755)
            sides.append(pairs.Side(role, "f" * 40, binary=str(script)))
        return pairs.Cell("forward", sides[0], sides[1])

    def test_the_daemons_start_with_the_switch_that_dials_a_peer_added_before_the_gate(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pairs, "LINK_S", 3):
            cell = pairs.run_cell(self.cell(tmp), str(Path(tmp) / "w"), 0)
        self.assertTrue(cell.ok, cell.reason)
        self.assertEqual(cell.remote_build, "b")

    def test_a_read_back_of_the_dropped_first_link_is_asked_again_inside_the_budget(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pairs, "LINK_S", 3):
            cell = pairs.run_cell(self.cell(tmp, REPLACED), str(Path(tmp) / "w"), 0)
        self.assertTrue(cell.ok, cell.reason)
        self.assertIsNotNone(cell.link_ms)

    def test_a_read_back_that_never_comes_is_red_and_named(self):
        never = REPLACED.replace('if [ -f "$home/listed" ] && [ ! -f "$home/replaced" ]', 'if true')
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pairs, "LINK_S", 2):
            cell = pairs.run_cell(self.cell(tmp, never), str(Path(tmp) / "w"), 0)
        self.assertFalse(cell.ok)
        self.assertFalse(cell.unjudged)
        self.assertIn("did not read the Cloud machine back in 2 s", cell.reason)
        self.assertIn("reconnecting", cell.reason)

    def test_without_the_switch_the_added_peer_stays_parked_and_the_cell_is_red(self):
        # The model above, checked: the parked peer is what the 2026-12-16 reds were, and it stays red, not unjudged.
        real_init = pairs.Daemon.__init__

        def without_switch(self, *args, **kwargs):
            with mock.patch("subprocess.Popen", side_effect=lambda argv, env, **kw: ORIGINAL_POPEN(
                    argv, env={k: v for k, v in env.items() if k != pairs.DIAL_AT_START}, **kw)):
                real_init(self, *args, **kwargs)

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(pairs, "LINK_S", 3), \
                mock.patch.object(pairs.Daemon, "__init__", without_switch):
            cell = pairs.run_cell(self.cell(tmp), str(Path(tmp) / "w"), 0)
        self.assertFalse(cell.ok)
        self.assertFalse(cell.unjudged)
        self.assertIn("last state idle", cell.reason)


ORIGINAL_POPEN = pairs.subprocess.Popen



def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_MAC_CLOUD_PAIRS_PEER_START_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
