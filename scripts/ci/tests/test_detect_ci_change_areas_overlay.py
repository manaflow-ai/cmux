#!/usr/bin/env python3
"""The helper walk follows scripts laid over the tracked checkout by RFD 0284."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as router  # noqa: E402


class OverlayReferrerTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        env = router._git_env()
        env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        subprocess.run(["git", "init", "-q", str(self.root)], env=env, check=True)
        self.write(".gitignore", "/scripts/ci/*\n!/scripts/ci/probe.py\n")
        self.write(".github/workflows/ci.yml", "jobs:\n  mac:\n    runs-on: macos-15\n"
                                             "    steps:\n      - run: python3 scripts/ci/relay.py\n")
        self.write("scripts/ci/probe.py", "def run():\n    pass\n")
        self.write("notes.txt", "probe relay\n")
        subprocess.run(["git", "-C", str(self.root), "add", "-A"], env=env, check=True)
        subprocess.run(["git", "-C", str(self.root), "-c", "user.name=Test", "-c", "user.email=test@example.com",
                        "commit", "-qm", "fixture"], env=env, check=True)
        self.write("scripts/ci/relay.py", "from probe import run\n")
        self.write("untracked.py", "from probe import run\n")
        (self.root / "scripts/ci/link.py").symlink_to("../../untracked.py")
        (self.root / "scripts/ci/binary.py").write_bytes(b"\0probe relay\n")
        self.addCleanup(router._name_indexes.clear)

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def test_ignored_referrer_is_found_with_index_and_grep(self):
        expected = [".gitignore", "notes.txt", "scripts/ci/relay.py"]
        for cutoff in (0, 10**9):
            with self.subTest(cutoff=cutoff), mock.patch.object(router, "NAME_INDEX_MIN_FILES", cutoff), \
                    router._helper_walk_scope():
                router._name_indexes.clear()
                self.assertEqual(router._name_index(str(self.root)) is not None, cutoff == 0)
                self.assertEqual(router._files_naming_uncached(self.root, "probe"), expected)
                router._prefetch_naming(self.root, ["probe", "relay"])
                if cutoff:
                    with mock.patch.object(router, "_grep_tree", side_effect=AssertionError("cached batch expected")):
                        self.assertEqual(router._files_naming(self.root, "probe"), expected)
                        self.assertEqual(router._files_naming(self.root, "relay"),
                                         [".github/workflows/ci.yml", "notes.txt"])

    def test_walk_reaches_mac_job_and_refreshes_overlay_with_same_head(self):
        why = []
        self.assertIsNone(router.ci_helper_areas("scripts/ci/probe.py", self.root, None, why=why))
        self.assertEqual(why, [".github/workflows/ci.yml runs relay in a routing, status or Mac job, or its header"])
        self.write("scripts/ci/relay.py", "from probe_v2 import run\n")
        self.assertEqual(router.ci_helper_areas("scripts/ci/probe.py", self.root, None), router.NO_AREAS)


if __name__ == "__main__":
    unittest.main()
