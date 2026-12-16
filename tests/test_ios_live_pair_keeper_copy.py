#!/usr/bin/env python3
"""The pairs' keeper copy (bin/pair-host.sh) follows the supervisor's, so no keeper stays on a frozen copy.

A pair host's pair 1, 2026-12-01 to 2026-12-14: the pair's launchd hold ran bin/pair-host.sh, a copy pair-install
wrote on 2026-12-01. Only pair-install replaces it, and pair-install runs only after a pair-up that built. That copy had
no submodule_at_gitlink (cmux#81741), so every pair-up it started failed ("pair 1: not built (failed at ...)" every
5 min) and the copy was never replaced. The supervisor (bin/supervise-host.sh) is the copy every take keeps at the
newest supervisor_version; its supervise pass now puts itself in the keeper's place when the keeper's is older.
Runs host.sh's own supervise with the disk cap fixture of test_ios_live_build_slots (fake df, lsof, launchctl).
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as bs  # noqa: E402

HOST_SH = bs.HOST_SH


class PairKeeperFollowsSupervisor(unittest.TestCase):
    setUp = bs.IosLiveDiskCap.setUp
    host = bs.IosLiveDiskCap.host
    supervise = bs.IosLiveDiskCap.supervise

    def keeper(self, text: str) -> Path:
        k = self.root / "bin" / "pair-host.sh"
        k.parent.mkdir(parents=True, exist_ok=True)
        k.write_text(text)
        return k

    def test_a_frozen_keeper_copy_is_replaced_by_the_supervisor_s(self) -> None:
        # A 2026-12-01 copy: an older supervisor_version, no submodule_at_gitlink.
        k = self.keeper("#!/usr/bin/env bash\nsupervisor_version=1\necho old keeper\n")
        out = self.supervise(200)
        self.assertEqual(k.read_bytes(), HOST_SH.read_bytes(), out)
        self.assertIn("submodule_at_gitlink", k.read_text())
        self.assertIn("pair keeper bin/pair-host.sh: version 1 ->", out)
        self.assertFalse(k.with_name("pair-host.sh.tmp").exists())

    def test_a_keeper_copy_with_no_version_is_replaced(self) -> None:
        k = self.keeper("#!/usr/bin/env bash\necho older still\n")
        out = self.supervise(200)
        self.assertEqual(k.read_bytes(), HOST_SH.read_bytes(), out)

    def test_a_newer_keeper_copy_is_kept(self) -> None:
        newer = "#!/usr/bin/env bash\nsupervisor_version=999\n"
        k = self.keeper(newer)
        out = self.supervise(200)
        self.assertEqual(k.read_text(), newer, out)
        self.assertNotIn("pair keeper", out)

    def test_no_pair_no_keeper_copy(self) -> None:
        out = self.supervise(200)
        self.assertFalse((self.root / "bin" / "pair-host.sh").exists(), out)


if __name__ == "__main__":
    unittest.main()
