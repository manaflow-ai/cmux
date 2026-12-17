#!/usr/bin/env python3
"""The supervisor (bin/supervise-host.sh) follows the tip's host.sh, so no slot host keeps a frozen supervisor.

2026-12-14: supervisor_version 14 (the pairs' keeper copy follows the supervisor, cmux#83186) merged at 11:44Z, and
by 23:00Z no slot host ran it: only a slot-take whose client is newer replaced the supervisor, so every host nobody
took kept 11, 12 or 13, and a pair host's pair 1 kept its 2026-12-01 keeper copy. The supervise pass now reads
scripts/ios-live/host.sh at the fleet mirror's tip and installs it when its supervisor_version is higher.
Runs host.sh's own supervise with the disk cap fixture of test_ios_live_build_slots, against a scratch mirror.
"""
from __future__ import annotations

import os
import subprocess
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import test_ios_live_build_slots as bs  # noqa: E402

HOST_SH = bs.HOST_SH
BRANCH = "feat-cmux-next"


class SupervisorFollowsTip(unittest.TestCase):
    setUp_cap = bs.IosLiveDiskCap.setUp
    host = bs.IosLiveDiskCap.host
    supervise_cap = bs.IosLiveDiskCap.supervise

    def setUp(self) -> None:
        self.setUp_cap()
        self.mirror_dir = self.tmp / "mirror"
        self.mirror_dir.mkdir()
        self.env["CMUX_CI_STEP_GLAEDA_MIRROR_DIR"] = str(self.mirror_dir)
        self.env["IOS_LIVE_FILL"] = "0"

    def tip(self, text: str | None) -> None:
        """A bare cmux.git whose BRANCH holds scripts/ios-live/host.sh = text (no branch when text is None)."""
        bare = self.mirror_dir / "cmux.git"
        subprocess.run(["git", "init", "-q", "--bare", str(bare)], check=True)
        if text is None:
            return
        work = self.tmp / "tipwork"
        subprocess.run(["git", "init", "-q", "-b", BRANCH, str(work)], check=True)
        f = work / "scripts" / "ios-live" / "host.sh"
        f.parent.mkdir(parents=True)
        f.write_text(text)
        g = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                 GIT_COMMITTER_EMAIL="t@t")
        subprocess.run(["git", "-C", str(work), "add", "-A"], check=True, env=g)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "-m", "tip"], check=True, env=g)
        subprocess.run(["git", "-C", str(work), "push", "-q", str(bare), f"{BRANCH}:refs/heads/{BRANCH}"], check=True,
                       env=g)

    def installed(self, text: str) -> Path:
        b = self.root / "bin" / "supervise-host.sh"
        b.parent.mkdir(parents=True, exist_ok=True)
        b.write_text(text)
        return b

    def test_a_frozen_supervisor_is_replaced_by_the_tip_s(self) -> None:
        newer = "#!/usr/bin/env bash\nsupervisor_version=999\necho tip supervisor\n"
        self.tip(newer)
        b = self.installed("#!/usr/bin/env bash\nsupervisor_version=13\necho frozen\n")
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), newer, out)
        self.assertIn("supervisor bin/supervise-host.sh: version 13 -> 999", out)
        self.assertEqual([p.name for p in b.parent.iterdir() if ".tip." in p.name], [])

    def test_an_older_tip_leaves_the_supervisor(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=2\n")
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)
        self.assertNotIn("supervisor bin/supervise-host.sh", out)

    def test_a_tip_that_does_not_parse_is_not_installed(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=999\nif then fi (\n")
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)

    def test_no_mirror_branch_no_change(self) -> None:
        self.tip(None)
        mine = "#!/usr/bin/env bash\nsupervisor_version=13\n"
        b = self.installed(mine)
        out = self.supervise_cap(200)
        self.assertEqual(b.read_text(), mine, out)

    def test_no_supervisor_installed_none_is_created(self) -> None:
        self.tip("#!/usr/bin/env bash\nsupervisor_version=999\n")
        self.supervise_cap(200)
        self.assertFalse((self.root / "bin" / "supervise-host.sh").exists())


if __name__ == "__main__":
    unittest.main()
