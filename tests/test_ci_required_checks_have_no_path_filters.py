#!/usr/bin/env python3
"""A workflow that produces a required check must run on every pull request.

GitHub waits for each required context on every pull request. A workflow with
`paths` or `paths-ignore` on its pull_request, pull_request_target or
merge_group trigger does not start at all when the filter misses, so its check
never reports and the pull request sits on "Expected - Waiting for status to be
reported" with nothing red to say why.

#17415 did exactly that: it scoped backend-migrations.yml to backend paths, and
that workflow produces the required `backend migrations applied`. Every pull
request that did not touch the backend became unmergeable until #17432 reverted
it. A required workflow that only needs to act on some changes has to start
anyway and pass early, the way backend-migrations.yml's gate does.

Each branch's ruleset requires its own contexts (tests/job_lists_routing.py,
the same set the fork-routing guard reads since #79957): feat-cmux-next's
requires none, and #49088 deleted main's CLA workflows here, so a required
context that matches no job is one this branch's ruleset requires, or a retired
main context a workflow here reports again. Every main context a job here still
reports (scripts/ci/required_status_checks.py, the mirror of main's ruleset) is
checked for path filters as well, so backend-migrations.yml stays guarded.
Contexts are matched to jobs by name through the same context_of() the timeout
guard uses. A context that matches no job fails here rather than quietly
guarding nothing.

Run with workflow files as arguments to check them in place of the same-named
files under .github/workflows/, for example a version from history.
"""

from __future__ import annotations

from functools import lru_cache
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

from test_ci_required_checks_are_bounded import context_of

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def load(path: Path) -> dict:
    parsed = yaml.load(path.read_text(encoding="utf-8"), Loader=_YAML_SAFE_LOADER)
    return parsed if isinstance(parsed, dict) else {}


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import required_status_checks as _required_status_checks  # noqa: E402
# main's ruleset (the mirror's "main" list): its contexts are checked for path filters wherever a job here reports one.
REQUIRED_CHECKS = _required_status_checks.REQUIRED_CHECKS_BY_BRANCH["main"]
# The fixtures below exercise the guard on backend-migrations.yml alone, so they check the one context its gate reports,
# which main requires (test_main_keeps_backend_migrations_applied); main's other contexts live in other workflows.
FIXTURE_CHECKS = ("backend migrations applied",)
import job_lists_routing  # noqa: E402

# The events a required check has to report on before a pull request can merge.
GATING_EVENTS = ("pull_request", "pull_request_target", "merge_group")
FILTERS = ("paths", "paths-ignore")


def events(workflow: dict) -> dict:
    # PyYAML resolves a bare `on:` key to the boolean True.
    on = workflow.get("on", workflow.get(True))
    if isinstance(on, dict):
        return on
    if isinstance(on, str):
        return {on: None}
    if isinstance(on, list):
        return dict.fromkeys(on)
    return {}


@lru_cache(maxsize=1)
def _default_required_checks() -> tuple[str, ...]:
    return job_lists_routing.required_checks()


def violations(workflows: dict[Path, dict], required: tuple[str, ...] | None = None) -> list[str]:
    # The contexts that must match a job: this branch's ruleset's, plus a retired one a workflow reports again.
    if required is None:
        required = _default_required_checks()
    # Path filters are refused for those and for every main context a job here reports.
    filtered = tuple(dict.fromkeys((*required, *REQUIRED_CHECKS)))
    owners: dict[str, set[Path]] = {}
    for path, workflow in workflows.items():
        for job_id, job in (workflow.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            try:
                context = context_of(job_id, job, path, workflow)
            except ValueError:
                # The timeout guard reports a malformed CLA route; here it is
                # enough that the job cannot be matched by name.
                continue
            if context in filtered:
                owners.setdefault(context, set()).add(path)

    failures = [
        f"required check {context!r} matches no job, so nothing here can guard it"
        for context in required
        if context not in owners
    ]
    for context in filtered:
        for path in sorted(owners.get(context, ())):
            triggers = events(workflows[path])
            for event in GATING_EVENTS:
                config = triggers.get(event)
                if not isinstance(config, dict):
                    continue
                for key in FILTERS:
                    if key in config:
                        failures.append(
                            f"{path.name} produces the required check {context!r} but "
                            f"filters `{event}` with `{key}`; pull requests outside "
                            "those paths never get the check and cannot merge"
                        )
    return failures


@lru_cache(maxsize=1)
def _base_workflows() -> dict[Path, dict]:
    return {WORKFLOWS / p.name: load(p) for p in sorted(WORKFLOWS.glob("*.y*ml"))}


def workflow_set(overrides: list[Path]) -> dict[Path, dict]:
    workflows = dict(_base_workflows())
    for override in overrides:
        workflows[WORKFLOWS / override.name] = load(override)
    return workflows


def main(argv: list[str]) -> int:
    failures = violations(workflow_set([Path(arg) for arg in argv]))
    if failures:
        print("required checks behind a paths filter:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print("required checks report on every pull request (no paths filters)")
    return 0


class PathFilterTests(unittest.TestCase):
    def check(self, document: dict) -> list[str]:
        # The fixtures edit backend-migrations.yml, so they require its context as main's ruleset does.
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "backend-migrations.yml"
            path.write_text(yaml.safe_dump(document), encoding="utf-8")
            return violations(workflow_set([path]), FIXTURE_CHECKS)

    def backend_migrations(self) -> dict:
        return load(WORKFLOWS / "backend-migrations.yml")

    def test_current_tree_passes(self) -> None:
        self.assertEqual(violations(workflow_set([])), [])

    def test_main_keeps_backend_migrations_applied(self) -> None:
        # The fixtures check the gate's context; main still requires it.
        self.assertLessEqual(set(FIXTURE_CHECKS), set(REQUIRED_CHECKS))

    def test_main_context_reported_here_keeps_its_filter_check(self) -> None:
        # Not required on this branch, but a job here reports it: a paths filter is still refused.
        document = self.backend_migrations()
        events(document)["pull_request"] = {"paths": ["backend/**"]}
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "backend-migrations.yml"
            path.write_text(yaml.safe_dump(document), encoding="utf-8")
            failures = violations(workflow_set([path]), ())
        self.assertTrue(any("`pull_request` with `paths`" in f for f in failures), failures)

    def test_retired_context_that_comes_back_must_match(self) -> None:
        # A retired main context is required here again once a job reports it, so it is checked by name.
        self.assertIn("matches no job", violations(workflow_set([]), ("CLA policy guard",))[0])

    def test_paths_on_pull_request_target_is_rejected(self) -> None:
        document = self.backend_migrations()
        events(document)["pull_request_target"]["paths"] = ["backend/**"]
        self.assertTrue(any("backend migrations applied" in f for f in self.check(document)))


    def test_paths_on_push_is_allowed(self) -> None:
        # push never gates a pull request, so web-complexity-trusted.yml's
        # push filter is fine.
        document = self.backend_migrations()
        events(document)["push"] = {"branches": ["main"], "paths": ["backend/**"]}
        self.assertEqual(self.check(document), [])

    def test_renamed_required_job_is_reported(self) -> None:
        document = self.backend_migrations()
        document["jobs"]["gate"]["name"] = "renamed"
        self.assertTrue(any("matches no job" in f for f in self.check(document)))


if __name__ == "__main__":
    if len(sys.argv) == 1:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(PathFilterTests)
        if not unittest.TextTestRunner().run(suite).wasSuccessful():
            sys.exit(1)
    sys.exit(main(sys.argv[1:]))
