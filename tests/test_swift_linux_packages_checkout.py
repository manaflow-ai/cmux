#!/usr/bin/env python3
"""Every package group of Swift packages on Linux but `shared` builds from a full checkout.

cmux#82199 appended the ci-infra-lay action to the checkout's sparse list as
`"${{ matrix.group == 'shared' && env.SHARED_SPARSE_CHECKOUT || '' }}\\n.github/actions/ci-infra-lay"`. The empty
branch had meant "no sparse list, the whole tree"; with the action appended it became a cone-mode sparse set of that
one directory, so every non-shared group's `swift build` stopped at "Could not find Package.swift" and handed every
package to the Mac fallback (feat-cmux-next run 49111515620). The mac-fallback job's fork branch (`VIA_STEP` 0, which
runs ./scripts/select-ci-xcode.sh) has the same shape.

This renders each checkout step for each matrix group (and each VIA_STEP) and reads which tree it leaves.
Run: python3 tests/test_swift_linux_packages_checkout.py
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/swift-linux-packages.yml"
LAY = ".github/actions/ci-infra-lay"
sys.path.insert(0, str(ROOT / "scripts/ci"))
from pr_test_lanes import UNKNOWN, Expression, evaluate, load_yaml  # noqa: E402
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402


def render(raw: object, context: dict[str, object]) -> str:
    """A `with:` value with each `${{ }}` replaced by its value; UNKNOWN fails loudly."""

    def one(match: gh_expressions.Match) -> str:
        value = Expression(match.group(1), context).evaluate()
        if value is UNKNOWN:
            raise AssertionError(f"cannot evaluate {match.group(0)!r} for {context}")
        return "" if value is None else str(value)

    return gh_expressions.EXPRESSION.sub(one, str(raw or ""))


def first_checkout(job: dict, context: dict[str, object]) -> dict:
    """The checkout step this context runs first (a retry runs only after it failed)."""
    for step in job["steps"]:
        if not str(step.get("uses", "")).startswith("actions/checkout@"):
            continue
        if evaluate(step.get("if"), context) is True:
            return step
    raise AssertionError(f"no checkout runs for {context}")


def patterns(step: dict, context: dict[str, object]) -> list[str]:
    return [p.strip() for p in render((step.get("with") or {}).get("sparse-checkout"), context).splitlines() if p.strip()]


class SwiftLinuxPackagesCheckout(unittest.TestCase):
    def setUp(self) -> None:
        self.doc = load_yaml(WORKFLOW)

    def test_every_group_but_shared_checks_out_the_whole_tree(self) -> None:
        job = self.doc["jobs"]["swift-linux-packages"]
        groups = [row["group"] for row in job["strategy"]["matrix"]["include"]]
        self.assertIn("shared", groups)
        for group in groups:
            context = {"matrix.group": group, "env.REACHED": "1",
                       "env.SHARED_SPARSE_CHECKOUT": workflow_jobs.effective_env(self.doc, job)["SHARED_SPARSE_CHECKOUT"],
                       "steps.checkout.outcome": "success", "steps.checkout-shared.outcome": "success"}
            got = patterns(first_checkout(job, context), context)
            with self.subTest(group=group):
                if group == "shared":
                    self.assertIn("/Packages/Shared/CmuxSentryTelemetry/", got)
                    self.assertTrue(any(p.strip("/") == LAY for p in got), got)
                else:
                    self.assertEqual(got, [], f"{group} gets a sparse checkout {got}: its swift build finds no "
                                     "Package.swift (run 49111515620)")

    def test_mac_fallback_forks_check_out_the_whole_tree(self) -> None:
        job = self.doc["jobs"]["mac-fallback"]
        fleet = {"env.VIA_STEP": "1"}
        got = patterns(first_checkout(job, fleet), fleet)
        # The local actions the fork branch runs are listed too (test_ci_sparse_checkout_imports.py's sibling check).
        self.assertEqual(sorted(p.strip("/") for p in got), sorted(["scripts/ci", "scripts/select-ci-xcode.sh", LAY,
                                                                  ".github/actions/cache-restore",
                                                                  ".github/actions/setup-cmux-tui-rust",
                                                                  ".github/actions/runner-cargo-home"]))
        fork = {"env.VIA_STEP": "0"}
        step = first_checkout(job, fork)
        got = patterns(step, fork)
        whole = got == [] or ("/*" in got and str(step["with"].get("sparse-checkout-cone-mode")).lower() == "false")
        self.assertTrue(whole, f"a fork's fallback runs ./scripts/select-ci-xcode.sh and swift test on the whole "
                        f"tree, not {got}")


if __name__ == "__main__":
    unittest.main()
