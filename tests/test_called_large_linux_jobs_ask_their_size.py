"""Large Linux builds the size table does not show under their own workflow and name ask for their size too.

The table measures a called workflow under its caller ("caller.yml|caller job / name"), so a check by file and name
misses it, and it recorded `lint (linux)` at 5 GiB while that job's build grew to 32 GiB (2026-12-26). On the shared
label alone a runner takes them however little disk is left.
"""
from __future__ import annotations

import json
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
LARGE_CLASSES, LARGE_DISK_GIB = {"l", "xl"}, 20
SHARED = re.compile(r"(?:^|[ '])cmux-linux(?:' }})?$")


def load(name: str) -> dict:
    return yaml.load((WORKFLOWS / name).read_text(encoding="utf-8"), Loader=LOADER) or {}


def called_large_on_shared(sizes: dict[str, dict], read=load) -> set[str]:
    """Called jobs the table measures large under their caller, whose runs-on ends on the shared label."""
    found = set()
    for key, row in sizes.items():
        file, _, name = key.removeprefix(".github/workflows/").partition("|")
        caller_job, slash, name = name.partition(" / ")
        if not slash or row.get("class") not in LARGE_CLASSES or (row.get("disk_gib") or 0) < LARGE_DISK_GIB:
            continue
        for job_id, body in (read(file).get("jobs") or {}).items():
            uses = str(body.get("uses", ""))
            if caller_job not in {job_id, body.get("name")} or not uses.startswith("./.github/workflows/"):
                continue
            called = uses.rsplit("/", 1)[1]
            for inner_id, inner in (read(called).get("jobs") or {}).items():
                stem = str(inner.get("name", inner_id)).split(" (")[0]
                runs_on = str(inner.get("runs-on", ""))
                if name.split(" (")[0] == stem and SHARED.search(runs_on) and "vars.CI_OVERFLOW_LINUX" not in runs_on:
                    found.add(f"{called}|{inner_id}")
    return found


class CalledLargeJobsAskForTheirSize(unittest.TestCase):
    def test_no_called_large_job_asks_for_the_shared_label_alone(self) -> None:
        sizes = json.loads((ROOT / ".github" / "job-size-classes.json").read_text(encoding="utf-8"))["jobs"]
        self.assertEqual(called_large_on_shared(sizes), set(), "ask for `cmux-linux-8vcpu`")

    def test_lint_and_the_session_move_tests_ask_for_their_size(self) -> None:
        lint = load("cmux-tui.yml")["jobs"]["lint"]["strategy"]["matrix"]["include"]
        self.assertEqual([leg["os"] for leg in lint if SHARED.search(leg["runner"])], [])
        self.assertNotRegex(load("session-move-tests.yml")["jobs"]["transfer-cli"]["runs-on"], SHARED)

    def test_a_called_large_job_on_the_shared_label_is_found(self) -> None:
        def found(runs_on: str, disk: float = 30.0) -> set[str]:
            files = {
                "a.yml": {"jobs": {"batch": {"uses": "./.github/workflows/b.yml"}}},
                "b.yml": {"jobs": {"x": {"name": "linux (${{ matrix.shard }})", "runs-on": runs_on}}},
            }
            return called_large_on_shared(
                {".github/workflows/a.yml|batch / linux (2/6)": {"class": "l", "disk_gib": disk}}, files.__getitem__
            )

        self.assertEqual(found("cmux-linux"), {"b.yml|x"})
        self.assertEqual(found("${{ github.fork && 'ubuntu-24.04' || 'cmux-linux' }}"), {"b.yml|x"})
        self.assertEqual(found("${{ github.fork && 'ubuntu-24.04' || 'cmux-linux-8vcpu' }}"), set())
        self.assertEqual(found("cmux-linux", disk=4.0), set())


if __name__ == "__main__":
    unittest.main()
