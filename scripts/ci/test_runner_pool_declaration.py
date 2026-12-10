#!/usr/bin/env python3
"""Focused regression harness for runner-pool declaration reconciliation."""

from __future__ import annotations

import unittest

from check_runner_pool_declaration import should_defer


class RunnerPoolDeclarationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.declared = {
            "linux": {"members": ["cmux-linux"]},
            "overflow_linux_s": {"members": ["blacksmith-2vcpu-ubuntu-2404"]},
        }

    def test_new_pool_defers_while_live_value_is_missing(self) -> None:
        self.assertTrue(
            should_defer(
                changed={"overflow_linux_s"},
                declared=self.declared,
                live={"linux": "cmux-linux"},
                declaration_time=1_000,
                now=1_100,
                grace_seconds=1_200,
            )
        )

    def test_reconciled_live_value_runs_the_check(self) -> None:
        self.assertFalse(
            should_defer(
                changed={"overflow_linux_s"},
                declared=self.declared,
                live={
                    "linux": "cmux-linux",
                    "overflow_linux_s": "blacksmith-2vcpu-ubuntu-2404",
                },
                declaration_time=1_000,
                now=1_100,
                grace_seconds=1_200,
            )
        )

    def test_stale_value_after_grace_fails_the_check(self) -> None:
        self.assertFalse(
            should_defer(
                changed={"overflow_linux_s"},
                declared=self.declared,
                live={"linux": "cmux-linux"},
                declaration_time=1_000,
                now=2_201,
                grace_seconds=1_200,
            )
        )

    def test_member_change_defers_until_old_member_is_replaced(self) -> None:
        declared = {"linux": {"members": ["new-linux"]}}
        self.assertTrue(
            should_defer(
                changed={"linux"},
                declared=declared,
                live={"linux": "old-linux"},
                declaration_time=1_000,
                now=1_100,
                grace_seconds=1_200,
            )
        )


if __name__ == "__main__":
    unittest.main()
