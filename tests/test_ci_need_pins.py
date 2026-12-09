#!/usr/bin/env python3
"""Need pins name a need and the carrier label its pool maps to, and the -isolated needs map only to one-job vendor VMs.

Leo, 2026-12-09: "we need to make sure we still keep them [blacksmith and namespace], but just absorb them into our
traits/union. just deprecate the old gcp ones in favour of ours".

A job that may read no variable for its runner (a fork pull request's branch, a job holding a secret or App key, a
nightly publisher's last literal, a Linux pull-request gate) names its need as a pin,
`'cmux-need-mac26-6c-isolated' && 'blacksmith-6vcpu-macos-26'`: GitHub evaluates it to the label, so no variable can
move the job, and the need says what the job asks for. This test holds the pins to .github/runners.json's need pools
(`scripts/ci/need_pools.py pin --write` rewrites them when a pool's first member changes) and the -isolated pools to
the property those jobs need: a one-job machine that is not self-hosted.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import need_pools  # noqa: E402

WORKFLOWS = sorted([*(ROOT / ".github" / "workflows").glob("*.y*ml"), *(ROOT / ".github" / "actions").glob("**/action.y*ml")])
# Labels a reused machine registers: our owned runners and the persistent Linux pool's aliases.
SELF_HOSTED = re.compile(r"cmux-.*|glaeda-.*|self-hosted|.*-mini-.*")


class NeedPins(unittest.TestCase):
    def test_every_pin_names_its_needs_first_member(self) -> None:
        pools = need_pools.pools()
        bad = []
        for path in WORKFLOWS:
            for need, label in need_pools.pins(path.read_text(encoding="utf-8")):
                members = pools.get(need)
                if not members:
                    bad.append(f"{path.name}: {need} has no pool in .github/runners.json")
                elif label != members[0]:
                    bad.append(f"{path.name}: {need} pins {label}, its pool leads with {members[0]}")
        self.assertEqual(bad, [], "run scripts/ci/need_pools.py pin --write .github/workflows/*.yml")

    def test_the_tree_is_pinned(self) -> None:
        stale = [path.name for path in WORKFLOWS
                 if need_pools.pin(path.read_text(encoding="utf-8")) != path.read_text(encoding="utf-8")]
        self.assertEqual(stale, [], "run scripts/ci/need_pools.py pin --write .github/workflows/*.yml")

    def test_pins_are_used(self) -> None:
        count = sum(len(need_pools.pins(path.read_text(encoding="utf-8"))) for path in WORKFLOWS)
        self.assertGreater(count, 50)

    def test_isolated_needs_map_only_to_one_job_vendor_vms(self) -> None:
        isolated = {need: members for need, members in need_pools.pools().items() if need.endswith("-isolated")}
        self.assertTrue(isolated)
        for need, members in isolated.items():
            with self.subTest(need=need):
                self.assertTrue(members)
                for label in members:
                    self.assertNotIn(label, need_pools.POOL_REGISTERED, "the persistent Linux pool registers it")
                    self.assertFalse(SELF_HOSTED.fullmatch(label), "a self-hosted label")
                    self.assertIn(need_pools.carrier(label), ("blacksmith", "namespace"))

    def test_pin_rewrites_bare_and_compared_vendor_operands(self) -> None:
        line = ("    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                "vars.X == 'blacksmith-6vcpu-macos-26' && 'blacksmith-12vcpu-macos-26' || 'blacksmith-6vcpu-macos-15' }}\n")
        self.assertEqual(need_pools.pin(line), (
            "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
            "vars.X == ('cmux-need-mac26-6c-isolated' && 'blacksmith-6vcpu-macos-26') && "
            "'cmux-need-mac26-12c-isolated' && 'blacksmith-12vcpu-macos-26' || "
            "'cmux-need-mac15-6c-isolated' && 'blacksmith-6vcpu-macos-15' }}\n"))
        # A label the persistent Linux pool registers is pinned under its size need, never an -isolated one.
        self.assertEqual(need_pools.pin("    runs-on: ${{ a && 'blacksmith-4vcpu-ubuntu-2404' }}\n"),
                         "    runs-on: ${{ a && 'cmux-need-4c' && 'blacksmith-4vcpu-ubuntu-2404' }}\n")
        # Already pinned, report text and conditions stay as they are.
        for text in ("    runs-on: ${{ a || 'cmux-need-mac15-6c-isolated' && 'blacksmith-6vcpu-macos-15' }}\n",
                     "          echo \"${{ vars.A || 'blacksmith-6vcpu-macos-15' }}\"\n",
                     "    if: ${{ contains(x, 'blacksmith-6vcpu-macos-15') }}\n"):
            self.assertEqual(need_pools.pin(text), text)

    def test_unpin_and_asks(self) -> None:
        pinned = "${{ a || 'cmux-need-mac15-6c-isolated' && 'blacksmith-6vcpu-macos-15' }}"
        self.assertEqual(need_pools.unpin(pinned), "${{ a || 'blacksmith-6vcpu-macos-15' }}")
        self.assertEqual(need_pools.asks(pinned), "${{ a || 'cmux-need-mac15-6c-isolated' }}")
        # A pin whose label is not in its need's pool is left whole, so every check still sees the vendor label.
        wrong = "${{ a || 'cmux-need-mac15-6c-isolated' && 'blacksmith-4vcpu-ubuntu-2404' }}"
        self.assertEqual(need_pools.unpin(wrong), wrong)
        self.assertEqual(need_pools.asks(wrong), wrong)


if __name__ == "__main__":
    unittest.main()
