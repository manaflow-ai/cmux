"""cloud-journey-prod pins the cmux-tui build identity from its checkout.

Without CMUX_TUI_BUILD_COMMIT, crates/cmux-build-identity/build.rs reads git state, and a gate fetch can leave
it unresolvable: "could not determine the cmux-tui source revision" (runs 46208847580 and 46234700257; the
second after a stale squash, #66489, silently dropped #66198's pin). Every cmux-tui build step in the
workflow must carry the pin from a checkout step id that exists.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOW = Path(__file__).resolve().parents[1] / ".github" / "workflows" / "cloud-journey-prod.yml"


def _build_steps(text: str) -> list[str]:
    steps = re.split(r"\n      - ", text)
    return [s for s in steps if "cargo build -p cmux-tui" in s]


class CloudJourneyProdBuildCommit(unittest.TestCase):
    def test_every_cmux_tui_build_pins_the_checkout_commit(self) -> None:
        text = WORKFLOW.read_text()
        steps = _build_steps(text)
        self.assertGreaterEqual(len(steps), 2, "expected the journey and preclaim cmux-tui builds")
        ids = set(re.findall(r"^\s+id: (\S+)", text, re.M))
        for step in steps:
            m = re.search(r"CMUX_TUI_BUILD_COMMIT: \$\{\{ steps\.([\w-]+)\.outputs\.commit \}\}", step)
            self.assertIsNotNone(m, "a cmux-tui build step lost its CMUX_TUI_BUILD_COMMIT pin:\n" + step[:300])
            self.assertIn(m.group(1), ids, f"CMUX_TUI_BUILD_COMMIT reads steps.{m.group(1)}, which no step defines")

    def test_gate_fetch_skips_submodules(self) -> None:
        text = WORKFLOW.read_text()
        self.assertIn("fetch --quiet --no-tags --no-recurse-submodules --filter=tree:0", text)


if __name__ == "__main__":
    unittest.main()
