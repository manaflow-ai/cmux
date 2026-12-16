#!/usr/bin/env python3
"""The short-timeout ratchet's refusal names the offending line and where the reason comment must sit.

cmux#74226 put `// timeout: <reason>` above the enclosing `tokio::time::timeout(` call, two lines above the
Duration::from_millis(...) line; the check accepts the reason only on that line or the comment block right above it,
and the old message ("add a reason") did not say so, so it stayed red for hours. Message text and line numbers only:
what is accepted or refused is unchanged.

Run: python3 -I cmux/tests/test_short_timeout_placement_msg.py -v
"""
from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import check_short_timeouts as cst  # noqa: E402

MISPLACED = """fn f() {
    // timeout: waits for the peer
    let r = tokio::time::timeout(
        std::time::Duration::from_millis(50),
        fut,
    );
}
"""
PLACED = MISPLACED.replace(
    "        std::time::Duration::from_millis(50),",
    "        // timeout: waits for the peer\n        std::time::Duration::from_millis(50),",
)


def run(src: str) -> tuple[dict[str, int], list[str]]:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        (root / "cmux-tui/crates/acpmux/src").mkdir(parents=True)
        (root / "cmux-tui/crates/acpmux/src/a.rs").write_text(src)
        lines = cst.scan_tree_lines(root)
        found = {k: len(v) for k, v in lines.items()}
        return found, cst.problems(found, {"allow": {}}, lines)


class PlacementMessage(unittest.TestCase):
    def test_misplaced_reason_is_still_refused_and_message_teaches_placement(self) -> None:
        found, errors = run(MISPLACED)
        self.assertEqual(found, {"cmux-tui/crates/acpmux/src/a.rs:rust-duration": 1})
        self.assertEqual(len(errors), 1)
        self.assertIn("line(s) 4", errors[0])
        self.assertIn("on that line or in the unbroken comment block directly above it", errors[0])

    def test_reason_on_the_line_is_accepted(self) -> None:
        found, errors = run(PLACED)
        self.assertEqual(found, {})
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
