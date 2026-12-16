#!/usr/bin/env python3
"""R6 ratchet (CI v2 design, Removal rows): the five routers only shrink.

The routers pick which checks a change asks for; CI v2 step 11 (the scheduler's inputs) replaces them, and R6 deletes
them once nothing calls them. Until then none may grow and none may gain a calling workflow. Counted at cmux
feat-cmux-next, 2026-12-09: 6,000 lines, 5 files. A router that is gone leaves its row; the ratchet needs no edit
but the line below. Lower a number when a router shrinks; raising one is refused here."""
from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROUTERS = {  # name: (max lines, workflows that may name it)
    # cmux-next-dev-landing.yml names cmux_next_route and cmux_next_base_tier only in its push paths, the copy of
    # cmux-next.yml's it was split out of (tests/test_cmux_next_dev_landing_workflow.py); its jobs call no router.
    "cmux_next_route": (1753, {"cmux-next-fast-tier-batch.yml", "cmux-next.yml", "cmux-next-dev-landing.yml",
                               "cmux-tui-artifacts.yml", "fleet-test-compile.yml", "pr-pipeline.yml"}),
    "detect_ci_change_areas": (2532, {"ci.yml"}),
    "cmux_next_base_tier": (633, {"cmux-next-base-tier-kick.yml", "cmux-next.yml", "cmux-next-dev-landing.yml"}),
    "web_coalesce": (505, {"ci-guards.yml", "cmux-next-web.yml"}),
}

# Modules split out of a router to bring it under its number (cmux-infra lane/router-ratchet-split, 2026-12-13): each
# has a number of its own, so the router's logic cannot grow back through them.
PARTS = {  # router: {module: max lines}
    # swift_dependent_suites: the PR Swift shard's dependent suites (2026-12-14), called lazily, importing no router.
    "cmux_next_route": {"cmux_next_rust_inputs": 72, "swift_dependent_suites": 188},
    "detect_ci_change_areas": {"ci_source_refs": 415, "ci_package_closure": 282},
}
# The scripts that import a router, counted 2026-12-13 (tests excluded). A workflow that lists a router's file only in
# a checkout's sparse set, beside one of these, fetches it for that importer and calls no router: focused_tests.py
# picks the cmux-next test targets with cmux_next_route.route(), and #80529 generated the sparse sets from the
# scripts' imports, which made that import visible in ios-fast-verdict-dispatch.yml, pr-body-checks.yml,
# pr-checks.yml and pr-router.yml. A script may stop importing a router; a new importer is refused here.
IMPORTERS = {
    "cmux_next_route": {
        "scripts/ci/build_class.py", "scripts/ci/cmux_next_route_replay.py", "scripts/ci/compile_test_plan.py",
        "scripts/ci/focused_tests.py", "scripts/ci/job_input_fingerprint.py", "scripts/ci/mac_tiers.py",
        "scripts/ci/next_batch_groups.py", "scripts/ci/nightly_build_inputs.py", "scripts/cmux-next/ci_apply.py",
        "scripts/cmux-next/fast-tier.py", "scripts/cmux-next/gate-plan.py", "scripts/cmux-next/hot-apply.py",
        "scripts/cmux-next/hot_apply_ffi.py", "scripts/cmux-next/live_apply.py",
    },
    "detect_ci_change_areas": {"scripts/ci/nightly_build_inputs.py", "scripts/ci/web_validation.py"},
}


def lines(path: Path) -> int:
    return len(path.read_text(encoding="utf-8").splitlines()) if path.exists() else 0


def importers(name: str) -> set[str]:
    """The scripts outside tests/ directories that import `name`."""
    pattern = re.compile(rf"^[ \t]*(?:import|from)[ \t]+{name}\b|import_module\(.{name}\b"
                         rf"|spec_from_file_location\([^)]*\b{name}\b", re.M)
    return {p.relative_to(ROOT).as_posix() for p in (ROOT / "scripts").rglob("*.py")
            if "tests" not in p.relative_to(ROOT).parts and p.stem not in PARTS.get(name, {}) and p.stem != name
            and pattern.search(p.read_text(encoding="utf-8", errors="replace"))}


def sparse_sets(text: str) -> list[list[str]]:
    """The entries of each `sparse-checkout: |` block of a workflow, repeats kept (pr-router.yml lists the router
    twice in one block)."""
    blocks, block, indent = [], None, 0
    for line in text.splitlines():
        if block is not None:
            if line.strip() and len(line) - len(line.lstrip()) > indent:
                block.append(line.strip())
                continue
            blocks.append(block)
            block = None
        if re.match(r"\s*sparse-checkout:\s*\|", line):
            block, indent = [], len(line) - len(line.lstrip())
    return blocks + ([block] if block is not None else [])


def uncommented(text: str) -> str:
    """A workflow less its comment lines: a comment that names a router calls none (changed-tests.yml's note on
    detect_ci_change_areas.py's sparse-tree read, cmux#82289 run 49241326449)."""
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def fetched_for_an_importer(name: str, text: str) -> bool:
    """Whether every mention of `name` in a workflow is its file in a sparse set that also lists an importer."""
    path = f"scripts/ci/{name}.py"
    mentions = [line.strip() for line in text.splitlines() if re.search(rf"\b{name}\b", line)]
    sets = [entries for entries in sparse_sets(text) if path in entries]
    return (all(mention == path for mention in mentions) and len(mentions) == sum(e.count(path) for e in sets)
            and all(set(entries) & IMPORTERS.get(name, set()) for entries in sets))


def case_lists_missing_a_part(name: str, text: str) -> list[str]:
    """Each shell `case` pattern line of a workflow that names a router's file but leaves out one of its split
    modules: an edit to the module would route as an edit to no router (#82696)."""
    path = f"scripts/ci/{name}.py"
    missing = []
    for number, line in enumerate(text.splitlines(), 1):
        pattern = line.strip()
        if not pattern.endswith(")") or "|" not in pattern:
            continue
        alternatives = set(pattern[:-1].split("|"))
        if path not in alternatives:
            continue
        missing += [f"line {number}: scripts/ci/{part}.py" for part in PARTS.get(name, {})
                    if f"scripts/ci/{part}.py" not in alternatives]
    return missing


class RouterRatchetTest(unittest.TestCase):
    def test_no_router_grows(self):
        for name, (cap, _) in ROUTERS.items():
            with self.subTest(router=name):
                self.assertLessEqual(lines(ROOT / "scripts" / "ci" / f"{name}.py"), cap,
                                     f"{name}.py grew past {cap} lines; R6 deletes the routers, it does not grow them")

    def test_no_workflow_gains_a_router(self):
        for name, (_, allowed) in ROUTERS.items():
            with self.subTest(router=name):
                texts = {p.name: uncommented(p.read_text(encoding="utf-8"))
                         for p in (ROOT / ".github" / "workflows").glob("*.yml")}
                found = {workflow for workflow, text in texts.items()
                         if re.search(rf"\b{name}\b", text) and not fetched_for_an_importer(name, text)}
                self.assertFalse(found - allowed, f"{sorted(found - allowed)} newly call {name}; route through the "
                                                  "scheduler's inputs (CI v2 step 11), not a router")

    def test_no_split_module_grows(self):
        for name, parts in PARTS.items():
            for part, cap in parts.items():
                with self.subTest(router=name, module=part):
                    self.assertLessEqual(lines(ROOT / "scripts" / "ci" / f"{part}.py"), cap,
                                         f"{part}.py, split out of {name}.py, grew past {cap} lines")

    def test_no_script_gains_a_router_import(self):
        for name in ROUTERS:
            with self.subTest(router=name):
                found = importers(name) - IMPORTERS.get(name, set())
                self.assertFalse(found, f"{sorted(found)} newly import {name}; route through the scheduler's "
                                        "inputs (CI v2 step 11), not a router")

    def test_a_router_listed_twice_in_one_sparse_set_is_still_one_fetch(self):
        text = ("steps:\n  - with:\n      sparse-checkout: |\n        scripts/ci/focused_tests.py\n"
                "        scripts/ci/cmux_next_route.py\n        scripts/ci/cmux_next_route.py\n")
        self.assertTrue(fetched_for_an_importer("cmux_next_route", text))

    def test_a_sparse_set_mention_needs_its_importer(self):
        text = "steps:\n  - with:\n      sparse-checkout: |\n        scripts/ci/x.py\n        scripts/ci/cmux_next_route.py\n"
        self.assertFalse(fetched_for_an_importer("cmux_next_route", text))
        self.assertTrue(fetched_for_an_importer("cmux_next_route", text.replace("x.py", "focused_tests.py")))
        self.assertFalse(fetched_for_an_importer(
            "cmux_next_route", text.replace("x.py", "focused_tests.py") + "      run: python3 scripts/ci/cmux_next_route.py\n"))

    def test_a_comment_naming_a_router_calls_none(self):
        text = "      # (scripts/ci/detect_ci_change_areas.py) read this tree\n      run: python3 scripts/ci/x.py\n"
        self.assertNotRegex(uncommented(text), r"\bdetect_ci_change_areas\b")
        self.assertRegex(uncommented(text + "      run: python3 scripts/ci/detect_ci_change_areas.py\n"),
                         r"\bdetect_ci_change_areas\b")

    def test_a_case_list_naming_a_router_names_its_split_modules(self):
        for name in PARTS:
            for workflow in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
                with self.subTest(router=name, workflow=workflow.name):
                    missing = case_lists_missing_a_part(name, workflow.read_text(encoding="utf-8"))
                    self.assertFalse(missing, f"{workflow.name} routes {name}.py but not {missing}")

    def test_a_case_list_missing_a_split_module_is_found(self):
        line = "            scripts/ci/detect_ci_change_areas.py|scripts/ci/delta_since_green.py)\n"
        self.assertEqual(case_lists_missing_a_part("detect_ci_change_areas", line),
                         ["line 1: scripts/ci/ci_source_refs.py", "line 1: scripts/ci/ci_package_closure.py"])
        full = line.replace(".py|", ".py|scripts/ci/ci_source_refs.py|scripts/ci/ci_package_closure.py|", 1)
        self.assertEqual(case_lists_missing_a_part("detect_ci_change_areas", full), [])
        self.assertEqual(case_lists_missing_a_part("detect_ci_change_areas", "  python3 scripts/ci/detect_ci_change_areas.py \\\n"), [])


if __name__ == "__main__":
    unittest.main()
