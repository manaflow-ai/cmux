#!/usr/bin/env python3
"""scripts/ci/backend_push_scope.py, and backend.yml's push.paths holding every source its push jobs build from
(hq#44000: journey-staging built cmux-tui, which push.paths left out, so the compile fix re-ran nothing for 2.5 h)."""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import backend_push_scope as S  # noqa: E402

WORKER = ["backend/**", "clients/ts/**", ".github/workflows/backend.yml"]


class Decide(unittest.TestCase):
    def test_a_worker_change_always_runs(self):
        run, why = S.decide(["backend/apps/api/src/a.ts", "cmux-tui/src/x.rs"], WORKER, "success")
        self.assertTrue(run, why)

    def test_a_journey_only_push_after_a_green_run_skips(self):
        run, why = S.decide(["cmux-tui/src/x.rs", "ghostty-next"], WORKER, "success")
        self.assertFalse(run, why)

    def test_a_journey_only_push_after_a_red_run_runs(self):
        # hosted#1677: cmux#69482 fixed the journey in cmux-tui after a red run; this is the run that proves it.
        for last in ("failure", "timed_out", None):
            run, why = S.decide(["cmux-tui/crates/acpmux/src/lib.rs"], WORKER, last)
            self.assertTrue(run, f"{last}: {why}")

    def test_unknown_or_capped_file_lists_run(self):
        self.assertTrue(S.decide(None, WORKER, "success")[0])
        self.assertTrue(S.decide([], WORKER, "success")[0])
        self.assertTrue(S.decide(["cmux-tui/a"] * S.COMPARE_FILE_CAP, WORKER, "success")[0])
        self.assertTrue(S.decide(["cmux-tui/a"], None, "success")[0])

    def test_an_unmapped_pattern_counts_every_file_as_a_worker_input(self):
        self.assertTrue(S.decide(["cmux-tui/a"], ["backend/*.ts"], "success")[0])


def admits(patterns: list[str], path: str) -> bool:
    return any(path == p or (p.endswith("/**") and (path + "/").startswith(p[:-2])) for p in patterns)


class PushPathsCoverBuildSources(unittest.TestCase):
    """Every directory a backend.yml push job works in, every local action it uses, every submodule it initializes
    and every repo script it runs starts a push run. A source left out is a fix that re-runs nothing."""

    def test_push_paths_hold_every_build_source(self):
        document = yaml.safe_load((ROOT / ".github/workflows/backend.yml").read_text())
        on = document.get(True) or document.get("on")
        patterns = on["push"]["paths"]
        missing: dict[str, set[str]] = {}
        for name, job in document["jobs"].items():
            sources: list[str] = []
            default = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
            if default:
                sources.append(default)
            for step in job.get("steps") or []:
                directory = step.get("working-directory")
                if directory and "$" not in directory and directory != ".":
                    sources.append(directory)
                uses = step.get("uses", "")
                if uses.startswith("./"):
                    sources.append(uses[2:] + "/action.yml")
                run = step.get("run") or ""
                for submodules in re.findall(r"git submodule update --init[^\n]*?((?:\s+[\w.-]+)+)\s*$", run, re.M):
                    sources += [s for s in submodules.split() if (ROOT / s).is_dir()]
                sources += re.findall(r"(?:bash|python3|source|bun)\s+(?:\"?\$GITHUB_WORKSPACE/)?((?:scripts|\.github)/[\w./-]+\.(?:sh|py|ts|mjs))", run)
            for source in sources:
                if (ROOT / source).exists() and not admits(patterns, source):
                    missing.setdefault(source, set()).add(name)
        self.assertEqual({}, missing, "add these to backend.yml on.push.paths (hq#44000)")


if __name__ == "__main__":
    unittest.main()
