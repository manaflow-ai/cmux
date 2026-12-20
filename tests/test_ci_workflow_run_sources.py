#!/usr/bin/env python3
"""A `workflow_run` trigger spells a display name; pin it to the file behind it.

`on.workflow_run.workflows:` matches the triggering workflow's `name:`. That
name is presentation text. Renaming a workflow for clarity stops every consumer
of it from triggering, and nothing turns red: the consumer simply never runs
again.

The Actions API does carry stable identity. A workflow run object has `path`
(`.github/workflows/ci.yml`) and `workflow_id` next to the presentation `name`,
and a run can be located by file path through
`repos/:owner/:repo/actions/workflows/<file>/runs`. The trigger filter accepts
neither, so the name has to stay in the trigger. What changes is that the name
stops being the only copy: each consumer declares the file it means in
`env.SOURCE_WORKFLOW_PATHS`, and this test derives the expected names from
those files. Renaming a producer now fails this test on the pull request that
renames it.

Matching a *job* by display name has no stable alternative at all: the jobs API
reports `name` and never the YAML job id. Those matches are listed below so the
same derivation applies to them. The one in `update-homebrew.yml` is already
pinned by `tests/test_release_homebrew_gate.py` and is not repeated here.
"""

from __future__ import annotations

import functools
import importlib.util
import json
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
CI_SCRIPTS = ROOT / "scripts" / "ci"

# The declaration a `workflow_run` consumer carries: the workflow files whose
# `name:` its `workflows:` filter spells out, space separated.
DECLARATION = "SOURCE_WORKFLOW_PATHS"

# Consumers that match a job by display name. Each entry is
# (consumer, producer, job id); the expected display name is derived from the
# producer's job rather than written out a second time here.
PINNED_JOB_NAMES = (
    (
        ".github/workflows/ios-testflight.yml",
        ".github/workflows/ios-testflight.yml",
        "upload",
    ),
    # The nightly signing admission takes each variant's digest from this job.
    (
        "scripts/ci/nightly_sign_admit.py",
        ".github/workflows/nightly.yml",
        "prepare-nightly-variant",
    ),
)

# `repos/:owner/:repo/actions/workflows/<file>/runs` is the identity-based way
# to find another workflow's runs. The file still has to exist.
RUNS_BY_PATH = re.compile(r"actions/workflows/([A-Za-z0-9._-]+\.ya?ml)/runs")

# Workflows whose runs a lookup reads on main (`?branch=main`), where the file
# lives, while this branch carries no copy. Each entry says why. Only shrinks:
# an entry whose file is back in .github/workflows, or that no workflow looks
# up any more, fails until removed.
ON_MAIN_ONLY = {
    "seed-derived-data.yml": "main's DerivedData seed; #53395 deleted this branch's copy (it cannot fire off main), "
    "and cas-replay.yml's B1 reads main's newest seed run (#70986)",
}


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=512)
def _load_cached(path_str: str, mtime_ns: int, size: int) -> dict:
    del mtime_ns, size
    document = yaml.load(Path(path_str).read_text(encoding="utf-8"), Loader=_YAML_LOADER)
    return document if isinstance(document, dict) else {}


def load(path: Path) -> dict:
    st = path.stat()
    return _load_cached(str(path), st.st_mtime_ns, st.st_size)


def triggers(document: dict) -> dict:
    # PyYAML reads the bare key `on` as boolean True.
    on = document.get("on", document.get(True))
    return on if isinstance(on, dict) else {}


def display_name(path: Path, document: dict) -> str:
    name = document.get("name")
    # A workflow without `name:` is listed, and matched, by its path.
    return str(name) if name is not None else path.relative_to(ROOT).as_posix()


def as_list(value: object) -> list[str]:
    if isinstance(value, str):
        return [value]
    if isinstance(value, list):
        return [str(item) for item in value]
    return []


def check_workflow_run_sources(documents: dict[Path, dict], failures: list[str]) -> None:
    for path, document in documents.items():
        workflow_run = triggers(document).get("workflow_run")
        if not isinstance(workflow_run, dict):
            continue
        relative = path.relative_to(ROOT).as_posix()
        named = as_list(workflow_run.get("workflows"))
        environment = document.get("env")
        declared = str((environment or {}).get(DECLARATION, "")).split()

        if not declared:
            failures.append(
                f"{relative}: triggers on the display names {sorted(named)} and "
                f"declares no {DECLARATION}, so renaming any of those workflows "
                "stops this one from ever triggering and nothing reports it"
            )
            continue

        produced: list[str] = []
        for source in declared:
            source_path = ROOT / source
            if source_path not in documents:
                failures.append(
                    f"{relative}: {DECLARATION} names {source}, which is not a "
                    "workflow in .github/workflows"
                )
                continue
            produced.append(display_name(source_path, documents[source_path]))

        if sorted(produced) != sorted(named):
            failures.append(
                f"{relative}: the trigger matches {sorted(named)} but "
                f"{DECLARATION} resolves to {sorted(produced)}; the workflows "
                "this one means no longer carry the names it waits for"
            )


def check_pinned_job_names(documents: dict[Path, dict], failures: list[str]) -> None:
    for consumer, producer, job_id in PINNED_JOB_NAMES:
        producer_jobs = documents.get(ROOT / producer, {}).get("jobs") or {}
        job = producer_jobs.get(job_id)
        if not isinstance(job, dict):
            failures.append(
                f"{consumer}: matches a job of {producer} that no longer exists: {job_id}"
            )
            continue
        # The API name is the mapping key unless `name:` overrides it.
        name = str(job.get("name", job_id))
        text = (ROOT / consumer).read_text(encoding="utf-8")
        if f'"{name}"' not in text and f"'{name}'" not in text:
            failures.append(
                f"{consumer}: no longer matches {producer}'s {job_id} job, whose "
                f"display name is now {name!r}"
            )


def _module(name: str):
    if str(CI_SCRIPTS) not in sys.path:
        sys.path.insert(0, str(CI_SCRIPTS))
    import mac_grants
    # By name, never by path: a path load makes a second module object for a file other tests import
    # (test_script_module_loads).
    return {"mac_grants": mac_grants}[name]


def check_runs_lookups_by_path(documents: dict[Path, dict], failures: list[str]) -> None:
    known = {path.name for path in documents}
    looked_up: set[str] = set()
    for path in documents:
        text = path.read_text(encoding="utf-8")
        for filename in sorted(set(RUNS_BY_PATH.findall(text))):
            looked_up.add(filename)
            if filename not in known and filename not in ON_MAIN_ONLY:
                failures.append(
                    f"{path.relative_to(ROOT).as_posix()}: looks up runs of "
                    f"{filename}, which is not a workflow in .github/workflows"
                )
    for filename in sorted(ON_MAIN_ONLY):
        if filename in known:
            failures.append(f"ON_MAIN_ONLY names {filename}, which is a workflow here again: drop the entry")
        elif filename not in looked_up:
            failures.append(f"ON_MAIN_ONLY names {filename}, which no workflow looks up: drop the entry")


def test_pr_ci_does_not_cancel_independent_jobs() -> None:
    # GitHub has no job-cancel REST endpoint. A PR-wide watcher hides useful
    # sibling failures and spends a hosted runner polling for the entire run.
    assert not (WORKFLOWS / "ci-fail-fast.yml").exists()


def test_ci_failfast_keeps_failure_rollups_and_bounds_observed_tails() -> None:
    """Cancellation must skip rollups, while ordinary failures still report.

    Each rollup's `if:` holds `!cancelled()` (alone or with its other terms: ci-status also skips feat-cmux-next pull
    requests); ci.yml's `tests` and ci-macos.yml's `app-host-unit-tests` jobs are gone, so they are no longer listed.
    """
    for path, job_id in (
        (".github/workflows/ci.yml", "ci-status"),
        (".github/workflows/ci-guards.yml", "guard-status"),
        (".github/workflows/ci-macos.yml", "macos-status"),
        (".github/workflows/ci-web.yml", "web-status"),
        (".github/workflows/test-ios.yml", "ios-tests"),
    ):
        job = load(ROOT / path)["jobs"].get(job_id)
        assert job, f"{path} has no {job_id} job"
        assert "!cancelled()" in str(job.get("if") or ""), f"{path} {job_id} runs after a cancel: {job.get('if')!r}"

    swift = load(ROOT / ".github/workflows/ci-macos.yml")["jobs"].get("swift-package-tests")
    assert swift and swift.get("timeout-minutes") == 60, "ci-macos.yml swift-package-tests is bounded at 60 minutes"


def main() -> int:
    paths = sorted([*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")])
    documents = {path: load(path) for path in paths}

    failures: list[str] = []
    check_workflow_run_sources(documents, failures)
    check_pinned_job_names(documents, failures)
    check_runs_lookups_by_path(documents, failures)

    if failures:
        for failure in failures:
            print(f"FAIL: {failure}")
        return 1
    print(f"PASS: {len(documents)} workflows match the workflows they name by file, not by display text")
    return 0


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    if not unittest.main(argv=sys.argv[:1], exit=False).result.wasSuccessful():
        sys.exit(1)
    sys.exit(main())
