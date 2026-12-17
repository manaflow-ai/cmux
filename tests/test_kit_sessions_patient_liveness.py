#!/usr/bin/env python3
"""Kit tests make DaemonTerminalSession through DaemonTerminalSession.patient, whose liveness waits are an hour.

The session's liveness check closes an attach channel after a few wall-clock seconds without an answer. The kit runs
every suite at once on a loaded simulator, so a test that was not about liveness lost its channel mid-test and hung
(ios-fast on cmux#64037, manyUnansweredSendsStillGoOut). This fails a test file that makes a session directly, unless
it is listed below as a test of the liveness check itself.

    python3 tests/test_kit_sessions_patient_liveness.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Tests"
DIRECT = re.compile(r"\bDaemonTerminalSession\(")
# file -> how many direct constructions it may hold (tests of the liveness check, and the factory itself).
ALLOWED = {
    "CmuxMobileLiveTests/PatientLiveness.swift": 1,
    "CmuxMobileLiveTests/DaemonTerminalSessionTests.swift": 1,  # TerminalSelfRecoveryTests.session(_:_:)
    "CmuxMobileLiveTests/TerminalLivenessLinkTests.swift": 1,  # the liveness check against the link, on a test clock
}


class PatientLiveness(unittest.TestCase):
    def test_kit_tests_make_sessions_with_patient_liveness(self) -> None:
        self.assertTrue(TESTS.is_dir(), TESTS)
        hits = []
        for path in sorted(TESTS.rglob("*.swift")):
            rel = path.relative_to(TESTS).as_posix()
            count = sum(1 for line in path.read_text(encoding="utf-8").splitlines()
                        if DIRECT.search(line) and not line.lstrip().startswith("//"))
            if count > ALLOWED.get(rel, 0):
                hits.append(f"{rel}: {count} direct DaemonTerminalSession(...) (allowed {ALLOWED.get(rel, 0)})")
        self.assertEqual(hits, [], "make kit test sessions with DaemonTerminalSession.patient(...); "
                         "only a test of the liveness check itself takes the product's waits")


if __name__ == "__main__":
    unittest.main()
