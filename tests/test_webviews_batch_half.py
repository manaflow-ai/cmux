import json
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import webviews_batch_half as h  # noqa: E402

MATRIX = [{"shard": n, "extra": "x"} for n in range(1, 13)]


def test_two_runs_cover_every_shard_and_keep_shard_one():
    even = {e["shard"] for e in h.halve(MATRIX, 10)}
    odd = {e["shard"] for e in h.halve(MATRIX, 11)}
    assert 1 in even and 1 in odd
    assert even | odd == set(range(1, 13))
    assert len(even) == 7 and len(odd) == 6


def test_bad_matrix_prints_nothing():
    for bad in ("", "{}", "[{\"x\": 1}]", "[]"):
        r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_batch_half.py"), "--run-number", "3",
                            "--matrix", bad], capture_output=True, text=True, stdin=subprocess.DEVNULL)
        assert r.returncode != 0 and r.stdout == ""


def test_cli_prints_compact_json():
    r = subprocess.run([sys.executable, str(ROOT / "scripts/ci/webviews_batch_half.py"), "--run-number", "4",
                        "--matrix", json.dumps(MATRIX)], capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
    assert [e["shard"] for e in json.loads(r.stdout)] == [1, 2, 4, 6, 8, 10, 12]


def test_ci_web_wires_the_half_for_batch_only():
    wf = (ROOT / ".github/workflows/ci-web.yml").read_text()
    assert "CI_BATCH_REACT_HALF: ${{ vars.CI_BATCH_REACT_HALF || '1' }}" in wf
    assert '[ "$GITHUB_EVENT_NAME" = workflow_dispatch ] && [ -z "$CALL_ONLY" ]' in wf


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
