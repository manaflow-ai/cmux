import json
import subprocess
import sys
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / "cmux/scripts/ci/fleet_replay_gate.py"
WORKFLOW = ROOT / ".github/workflows/fleet-replay-gate.yml"


# cmux-infra's own workflow and tree: in cmux's copy (scripts/ci/tests) ROOT is above the checkout and none of it is
# there (cmux#81557's changed-test run, 2026-12-12: FileNotFoundError on .github/workflows/fleet-replay-gate.yml).
@unittest.skipUnless(WORKFLOW.is_file(), "cmux-infra's fleet-replay-gate.yml: runs in cmux-infra, not in cmux's copy")
class FleetReplayGateTests(unittest.TestCase):
    def test_workflow_has_non_empty_runner_fallback(self):
        workflow = (ROOT / ".github/workflows/fleet-replay-gate.yml").read_text(encoding="utf-8")
        self.assertIn("runs-on: ${{ vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}", workflow)

    def test_fixture_records_queue_and_label_starvation(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "side", "--tree", str(ROOT)],
            check=True,
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL,
        )
        metrics = json.loads(result.stdout)
        self.assertEqual(metrics["queue_depth"], 2_988)
        self.assertEqual(metrics["old_replay_queue_depth"], 2_980)
        self.assertEqual(metrics["oldest_label_starvation_s"], 7_200)

    def test_compare_prints_cmux_ci_bounds(self):
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "compare", "--base", "HEAD", "--head", "HEAD"],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL,
        )
        self.assertIn("wait p95 <= base*1.10+60s", result.stdout)
        self.assertIn("PASS: no regression past the fleet-replay bounds", result.stdout)



def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> None:
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_FLEET_REPLAY_GATE_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        unittest.main()
        return
    loader = unittest.defaultTestLoader
    items: list[tuple[str, str]] = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        unittest.main()
        return
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")


if __name__ == "__main__":
    _run_parallel_main()
