"""Keep bench discovery compatible with the path-routed regression suite."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "tests"))
import test_bench_claude_vs_acpmux as suite


def load_tests(loader, tests, pattern):
    return loader.loadTestsFromModule(suite)


if __name__ == "__main__":
    unittest.main()
