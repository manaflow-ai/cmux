"""Every actions/checkout step carries its own timeout-minutes, so a hung clone fails in minutes, not at the job's bound.

A checkout with no bound of its own runs to the job's: job 142126895550 (`base web-browser`, cmux-next base linux) (2026-11-30 19:41Z) sat in
`Checkout the tip and its parent` for 85 min and ended cancelled with no step run. Bounded, it fails at 20 min, red
and named, and a rerun can pick another runner. A plain checkout gets 20 min, one with recursive submodules, full
history or LFS 45. A job whose own bound is already at or under 20 min needs none.
"""

from __future__ import annotations

import functools
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
PLAIN, HEAVY = 20, 45


@functools.lru_cache(maxsize=1)
def _cached_checkouts():
    rows = []
    for path in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
        doc = _safe_load_yaml(path.read_text()) or {}
        for job_name, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            for step in job.get("steps") or []:
                if isinstance(step, dict) and str(step.get("uses", "")).startswith("actions/checkout@"):
                    rows.append((path.name, job_name, job, step))
    return tuple(rows)


def checkouts():
    return _cached_checkouts()


class CheckoutStepsBoundedTest(unittest.TestCase):
    def test_every_checkout_is_bounded_below_its_job(self) -> None:
        missing = []
        for wf, job_name, job, step in checkouts():
            jt = job.get("timeout-minutes", 360)
            if isinstance(jt, int) and jt <= PLAIN:
                continue
            if "timeout-minutes" not in step:
                missing.append(f"{wf} {job_name}: {step.get('name') or step['uses']}")
        self.assertEqual(missing, [], "checkout steps with no timeout-minutes (give them one: a hung clone holds the "
                         "runner to the job's bound)")

    def test_a_plain_checkout_gets_no_more_than_the_heavy_bound(self) -> None:
        for wf, job_name, _job, step in checkouts():
            bound = step.get("timeout-minutes")
            if isinstance(bound, int):
                self.assertLessEqual(bound, 120, f"{wf} {job_name}: a checkout bound past 2 h bounds nothing")


class _NoDuplicateKeysLoader(_YAML_SAFE_LOADER):
    pass


def _mapping_without_duplicates(loader, node, deep=False):
    seen = set()
    for key_node, _ in node.value:
        key = loader.construct_object(key_node, deep=deep)
        if key in seen:
            raise yaml.constructor.ConstructorError(None, None, f"duplicate key {key!r}", key_node.start_mark)
        seen.add(key)
    return _YAML_SAFE_LOADER.construct_mapping(loader, node, deep)


_NoDuplicateKeysLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, _mapping_without_duplicates)


class NoDuplicateStepKeysTest(unittest.TestCase):
    # PyYAML keeps the last of a duplicated key, so the tests above pass on a step with timeout-minutes twice, but
    # GitHub refuses the workflow and it never starts (a step reached through an anchor got the key once per alias).
    def test_no_workflow_mapping_repeats_a_key(self) -> None:
        bad = []
        for path in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            try:
                yaml.load(path.read_text(), Loader=_NoDuplicateKeysLoader)
            except yaml.constructor.ConstructorError as e:
                bad.append(f"{path.name}: {e.problem} {e.problem_mark}")
        self.assertEqual(bad, [], "workflow files with a repeated key (GitHub will not start them)")


if __name__ == "__main__":
    unittest.main()
