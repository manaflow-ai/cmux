"""A package that leaves scripts/ci/swift-linux-packages.txt takes its rows of swift-linux-targets.txt with it.

2026-12-13: cmux-infra#7386 deleted `Packages/iOS/CmuxConversation` from swift-linux-packages.txt and left its four rows
(CmuxConversationCore, CmuxConversationCoreTests, CmuxConversationGeometry, CmuxConversationGeometryTests) in
swift-linux-targets.txt. No cmux-infra check reads the two lists together (`swift_linux_targets.py --verify` needs a
Swift toolchain and runs only in cmux's "Swift targets on Linux (ratchet)" job), so it merged green, and every
cmux feat-cmux-next push went red on that ratchet from 803ddc2b4d until #7547 put the row back.

This test needs no toolchain. It compares the packages listed at the change's base (HEAD^1, the pull request's base in
ci.yml's merge-commit checkout; SWIFT_LINUX_LISTS_BASE names another) with the packages listed now, and fails when a
package that left the list still has target rows. Keep the package listed, or, when it truly leaves Linux, remove its
rows too (the floor in swift-linux-targets-floor.txt then says whether the count may drop).
"""

from __future__ import annotations

import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CI = "cmux/scripts/ci"
PACKAGES = f"{CI}/swift-linux-packages.txt"
TARGETS = f"{CI}/swift-linux-targets.txt"


def rows(text: str) -> list[list[str]]:
    return [line.split() for line in text.splitlines() if line.strip() and not line.lstrip().startswith("#")]


def packages(text: str) -> set[str]:
    return {r[0] for r in rows(text)}


def orphaned(base_packages: str, head_packages: str, head_targets: str) -> list[str]:
    """The target rows whose package was listed at the base, is not listed now, and still has rows."""
    gone = packages(base_packages) - packages(head_packages)
    return sorted(f"{r[0]}  {r[1]}" for r in rows(head_targets) if len(r) >= 2 and r[0] in gone)


def at_base(path: str) -> str | None:
    base = os.environ.get("SWIFT_LINUX_LISTS_BASE", "HEAD^1")
    try:
        p = subprocess.run(["git", "show", f"{base}:{path}"], cwd=ROOT, capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return p.stdout if p.returncode == 0 else None


# The lists as #7386 left them: the package row gone, its target rows kept.
BASE = (
    "# DIR  TESTS  ENV\n"
    "Packages/iOS/CmuxConversation  CmuxConversationCoreTests,CmuxConversationGeometryTests  CMUX_SWIFTPM_TARGET_LINUX=1\n"
    "Packages/Shared/CmuxPushRegistration  CmuxPushRegistrationTests  -\n"
)
HEAD = "# DIR  TESTS  ENV\nPackages/Shared/CmuxPushRegistration  CmuxPushRegistrationTests  -\n"
TARGET_ROWS = (
    "# PACKAGE_DIR TARGET\n"
    "Packages/Shared/CmuxAgentBrands  CmuxAgentBrands\n"
    "Packages/iOS/CmuxConversation  CmuxConversationCore\n"
    "Packages/iOS/CmuxConversation  CmuxConversationCoreTests\n"
    "Packages/Shared/CmuxPushRegistration  CmuxPushRegistration\n"
)


class OrphanedRows(unittest.TestCase):
    def test_a_delisted_package_with_target_rows_is_named(self):
        self.assertEqual(
            orphaned(BASE, HEAD, TARGET_ROWS),
            ["Packages/iOS/CmuxConversation  CmuxConversationCore",
             "Packages/iOS/CmuxConversation  CmuxConversationCoreTests"],
        )

    def test_a_delisted_package_whose_rows_went_too_passes(self):
        kept = "".join(l + "\n" for l in TARGET_ROWS.splitlines() if "CmuxConversation" not in l)
        self.assertEqual(orphaned(BASE, HEAD, kept), [])

    def test_rows_of_a_package_never_in_the_list_are_not_this_tests_business(self):
        # CmuxAgentBrands builds in a portable group of cmux's workflow, not from this list.
        self.assertEqual(orphaned(BASE, BASE, TARGET_ROWS), [])


class TheTreeAgainstItsBase(unittest.TestCase):
    def test_no_package_left_the_list_with_its_target_rows(self):
        base = at_base(PACKAGES)
        if base is None:
            self.skipTest("no base commit to compare with (a shallow checkout of one commit)")
        bad = orphaned(base, (ROOT / PACKAGES).read_text(), (ROOT / TARGETS).read_text())
        self.assertEqual(
            bad, [],
            f"{PACKAGES} dropped a package whose rows are still in {TARGETS}; cmux's ratchet "
            "(swift_linux_targets.py --verify) fails on every one of them. Keep the package listed, or remove its rows "
            "too:\n  " + "\n  ".join(bad),
        )


if __name__ == "__main__":
    unittest.main(verbosity=2)
