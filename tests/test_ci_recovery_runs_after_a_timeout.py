#!/usr/bin/env python3
"""A job that recovers from a needed job's failure recovers from its timeout too.

GitHub ends a job that passes its `timeout-minutes` as `cancelled`, not `failure`, and the run ends
`failure`. A recovery written as "when X failed" (`needs.X.result == 'failure'`) is skipped then, and a
timeout is the failure a busy fleet produces most. On 2026-11-13 cmux-tui tree a8ff9bd1 was never
published for it: the macOS leg of artifacts run 43346255778 was cancelled by its 60 min timeout,
darwin-fallback-plan read only `failure`, and the nightly that waited for the tree gave up after 45 min
(run 43347371069).

This reads every job-level `if:` under .github/workflows. A job whose condition reads a needed job's
`failure` must also read that job's `cancelled` (`needs.X.result == 'cancelled'`, or
`contains(needs.*.result, 'cancelled')`), or be listed below:

- FAILURE_ONLY: a stopped job is no reason to run this one, with the reason.
- OPEN: the condition misses a timeout and is not fixed yet, with the issue that tracks it. Fix it,
  then remove the row; never add one.

A person's cancel is kept out with `!cancelled()` on the run, not by leaving `cancelled` out of the
condition.
"""

from __future__ import annotations

import functools
import re
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
READS_FAILURE = re.compile(r"needs\.([\w-]+)\.result\s*==\s*'failure'")
ANY_NEED_CANCELLED = re.compile(r"contains\(\s*needs\.\*\.result\s*,\s*'cancelled'\s*\)")

# (workflow, job, needed job): why a timeout of the needed job is no reason to run the job.
HEAD_FAIL_FAST = ("head fail-fast (#54837) cancels a head's other runs once a job judged it red; a timeout is a busy fleet and judged nothing")
FAILURE_ONLY = {
    ("auto-resume-nightly-notarization.yml", "poll-outer", "wait-and-staple"):
        "wait-and-staple's one long step has its own timeout-minutes below the job's, so a slow wait ends failure",
    ("auto-resume-nightly-notarization.yml", "poll-stapled", "staple-outer"):
        "staple-outer's one long step has its own timeout-minutes below the job's, so a slow wait ends failure",
    ("cmux-next-ios-kit.yml", "base-red-notice", "kit-tests"):
        "the notice names the new red tests from a finished kit job's log (ios_kit_base_red.py reads only "
        "success or failure); a stopped kit job named no test",
    ("cmux-next-web.yml", "web-bisect", "web"):
        "a bisect needs the red files a finished run names; a stopped run named none",
    ("cmux-next.yml", "release-compile-revert", "release-compile"):
        "a revert needs a compile that judged the merge; a stopped compile judged nothing",
    ("cmux-next.yml", "release-compile-revert", "release-compile-fast-admission"):
        "a revert needs a compile that judged the merge; a stopped admission judged nothing",
    ("cmux-next-fast-gates.yml", "fast-gates-fail-fast", "fast-gates"):
        HEAD_FAIL_FAST,
    ("cmux-next-fast-gates.yml", "compile-swift-fail-fast", "compile-swift"):
        HEAD_FAIL_FAST,
    ("cmux-next-fast-gates.yml", "compile-swift-tests-fail-fast", "compile-swift-tests"):
        HEAD_FAIL_FAST,
    ("cmux-next-fast-gates.yml", "compile-rust-fail-fast", "compile-rust"):
        HEAD_FAIL_FAST,
    ("cmux-next-fast-gates.yml", "cargo-locks-fail-fast", "cargo-locks"):
        HEAD_FAIL_FAST,
    ("cmux-next-fast-gates.yml", "compile-ts-fail-fast", "compile-ts"):
        HEAD_FAIL_FAST,
    ("cmux-tui-artifacts.yml", "linux-retry-plan", "build-linux"):
        "a build-linux that ends cancelled (no leg failed) is stop-linux-legs-on-compile-red cancelling the legs of a "
        "commit that does not compile, or a leg that ran out of time, which cmux_tui_artifacts_retry.py decides after "
        "the run; cmux_tui_linux_retry_plan.py reads a cancelled leg with no failed step as a lost runner, so planning "
        "on cancelled would build them again",
    ("cmux-next-guards.yml", "tooling-tests-fail-fast", "tooling-tests"):
        HEAD_FAIL_FAST,
    ("cmux-next.yml", "app-compile-fleet-fail-fast", "app-compile-fleet"):
        HEAD_FAIL_FAST,
    ("cmux-next.yml", "fast-tier-fail-fast", "fast-tier"):
        HEAD_FAIL_FAST,
    ("cmux-next.yml", "fast-tier-cargo-fail-fast", "fast-tier-cargo"):
        HEAD_FAIL_FAST,
    ("cmux-next.yml", "web-bundles-fail-fast", "web-bundles"):
        HEAD_FAIL_FAST,
    ("cmux-next.yml", "generated-files-fail-fast", "generated-files"):
        HEAD_FAIL_FAST,
    ("pr-router.yml", "pipeline-fail-fast", "pipeline"):
        HEAD_FAIL_FAST,
    ("cmux-next-ios-kit.yml", "base-red-notice", "kit-tests"):
        "the notice names the kit tests that failed (#55454); a stopped run named none",
}

# (workflow, job, needed job): the issue that tracks a condition that misses a timeout.
OPEN = {
    ("cmux-next.yml", "release-compile", "release-compile-fast"): "manaflow-ai/cmuxterm-hq#10291 item 2",
    ("nightly.yml", "prepare-nightly-variant", "prepare-nightly-variant-primary"): "manaflow-ai/cmuxterm-hq#10291 item 1",
}


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _scan_failure_only_sites(workflows: Path) -> list[tuple[str, str, str]]:
    found = []
    for path in sorted(workflows.glob("*.yml")):
        raw = path.read_text(encoding="utf-8")
        if "\\" not in raw and ("needs." not in raw or "failure" not in raw):
            continue
        document = yaml.load(raw, Loader=_YAML_LOADER) or {}
        for name, job in (document.get("jobs") or {}).items():
            condition = str(job.get("if", "")) if isinstance(job, dict) else ""
            if ANY_NEED_CANCELLED.search(condition):
                continue
            for needed in sorted(set(READS_FAILURE.findall(condition))):
                if not re.search(rf"needs\.{re.escape(needed)}\.result\s*==\s*'cancelled'", condition):
                    found.append((path.name, name, needed))
    return found


@functools.lru_cache(maxsize=1)
def _cached_default_sites() -> tuple[tuple[str, str, str], ...]:
    return tuple(_scan_failure_only_sites(WORKFLOWS))


def failure_only_sites(workflows: Path) -> list[tuple[str, str, str]]:
    """Every (workflow, job, needed job) whose job `if:` reads the needed job's failure and not its cancel."""
    if workflows == WORKFLOWS:
        return list(_cached_default_sites())
    return _scan_failure_only_sites(workflows)


class RecoveryRunsAfterATimeout(unittest.TestCase):
    def test_every_failure_only_condition_is_listed_with_its_reason(self) -> None:
        unlisted = [site for site in failure_only_sites(WORKFLOWS) if site not in FAILURE_ONLY and site not in OPEN]
        self.assertEqual(unlisted, [], "\n".join(
            f"{workflow} job {job}: its `if:` reads needs.{needed}.result == 'failure' and not 'cancelled', so a "
            f"{needed} that its timeout cancels skips {job}. Add `|| needs.{needed}.result == 'cancelled'` (and "
            "`!cancelled()` so a person's cancel starts nothing), or list it in FAILURE_ONLY with the reason "
            f"({Path(__file__).name})." for workflow, job, needed in unlisted))

    def test_no_row_outlives_its_condition(self) -> None:
        sites = set(failure_only_sites(WORKFLOWS))
        self.assertEqual(sorted(set(FAILURE_ONLY) - sites), [], "FAILURE_ONLY rows with no such condition: remove them")
        self.assertEqual(sorted(set(OPEN) - sites), [], "OPEN rows whose condition is fixed or gone: remove them")
        self.assertEqual(sorted(set(FAILURE_ONLY) & set(OPEN)), [])

    def test_the_tree_builds_fallback_runs_after_a_timeout_and_not_after_a_cancelled_run(self) -> None:
        document = yaml.load((WORKFLOWS / "cmux-tui-artifacts.yml").read_text(encoding="utf-8"), Loader=_YAML_LOADER)
        condition = document["jobs"]["darwin-fallback-plan"]["if"]
        self.assertIn("needs.build.result == 'failure' || needs.build.result == 'cancelled'", condition)
        self.assertIn("!cancelled()", condition)

    def test_the_reader_finds_each_shape(self) -> None:
        workflow = """
on: push
jobs:
  build: {runs-on: x, steps: [{run: "true"}]}
  only-failure:
    needs: build
    if: ${{ always() && needs.build.result == 'failure' }}
    runs-on: x
    steps: [{run: "true"}]
  folded:
    needs: build
    if: >-
      always() &&
      needs.build.result  ==  'failure'
    runs-on: x
    steps: [{run: "true"}]
  both:
    needs: build
    if: ${{ !cancelled() && (needs.build.result == 'failure' || needs.build.result == 'cancelled') }}
    runs-on: x
    steps: [{run: "true"}]
  any-need:
    needs: build
    if: always() && (contains(needs.*.result, 'cancelled') || needs.build.result == 'failure')
    runs-on: x
    steps: [{run: "true"}]
  another-jobs-cancel:
    needs: [build, both]
    if: ${{ always() && needs.build.result == 'failure' && needs.both.result == 'cancelled' }}
    runs-on: x
    steps: [{run: "true"}]
  no-condition:
    needs: build
    runs-on: x
    steps: [{run: "true"}]
"""
        with tempfile.TemporaryDirectory() as temp:
            (Path(temp) / "sample.yml").write_text(workflow, encoding="utf-8")
            self.assertEqual(failure_only_sites(Path(temp)), [
                ("sample.yml", "only-failure", "build"),
                ("sample.yml", "folded", "build"),
                ("sample.yml", "another-jobs-cancel", "build"),
            ])


if __name__ == "__main__":
    sys.exit(0 if unittest.main(exit=False).result.wasSuccessful() else 1)
