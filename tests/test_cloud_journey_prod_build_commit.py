"""cloud-journey-prod pins the cmux-tui build identity from its checkout.

Without CMUX_TUI_BUILD_COMMIT, crates/cmux-build-identity/build.rs reads git state, and a gate fetch can leave
it unresolvable: "could not determine the cmux-tui source revision" (runs 46208847580 and 46234700257; the
second after a stale squash, #66489, silently dropped #66198's pin). Every cmux-tui build step in the
workflow must carry the pin from a checkout step id that exists.

Every treeless (--filter=tree:0) git fetch in a workflow runs in a fresh, empty bare repository (git -C or --git-dir
after git init --bare), never in the checkout: a filtered fetch into a repository that already holds objects
repacks its "local links", and git 2.56.1 aborted that on both of the gate's tries ("BUG:
builtin/pack-objects.c:5098: should_include_obj should only be called on existing objects", run 46272230052).
The gate's REST fallback goes through scripts/ci/gh-spare, so a rate-limited job token (403) is not the end.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"
WORKFLOW = WORKFLOWS / "cloud-journey-prod.yml"
# Treeless fetches allowed in the checkout, with why.
FILTERED_FETCH_IN_CHECKOUT_OK = {
    # Lazy `rev-parse SHA:backend/db/migrations` reads need the checkout as the promisor; a failed fetch falls
    # back to the full plan (exit 0), so the bug costs time, not a wrong answer.
    "backend-migrations.yml",
}


def _filtered_fetches(text: str) -> list[str]:
    """Each logical shell line (backslash continuations joined) that runs a treeless git fetch."""
    joined = re.sub(r"\\\n\s*", " ", text)
    return [ln.strip() for ln in joined.splitlines() if re.search(r"\bfetch\b.*--filter=tree:0", ln) and "git" in ln]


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

    def test_filtered_fetches_run_in_a_fresh_bare_repository(self) -> None:
        bad = []
        for wf in sorted(WORKFLOWS.glob("*.y*ml")):
            if wf.name in FILTERED_FETCH_IN_CHECKOUT_OK:
                continue
            text = wf.read_text()
            for line in _filtered_fetches(text):
                if not re.search(r"git (-C|--git-dir)", line) or not re.search(r"git init\b[^\n]*--bare", text):
                    bad.append(f"{wf.name}: {line[:200]}")
        self.assertEqual(bad, [], "a treeless git fetch runs in a repository with objects (git 2.56.1 BUG, "
                         "run 46272230052); fetch into a fresh `git init --bare` repo with git -C instead")

    def test_gate_rest_fallback_uses_spare_tokens(self) -> None:
        text = WORKFLOW.read_text()
        gate = next(s for s in re.split(r"\n      - ", text) if s.startswith("name: The journey commit is on feat-cmux-next"))
        self.assertIn("scripts/ci/gh-spare", gate)
        self.assertIn("GH_SPARE_TOKENS: ${{ steps.gate-spare.outputs.cmux-bot }}", gate)
        self.assertIsNotNone(re.search(r"^\s+id: gate-spare$", text, re.M), "no step mints the gate's spare tokens")
        self.assertNotIn("curl", gate, "the gate's REST fallback asks with the job token alone")


if __name__ == "__main__":
    unittest.main()
