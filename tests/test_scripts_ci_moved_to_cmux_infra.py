#!/usr/bin/env python3
"""scripts/ci/** and the CI guard tests are a copy of manaflow-ai/cmux-infra's cmux/ folder: edit them there.

Leo, 2026-12-07: "i merged all those things. those 99% feel like infra/ci. so idk why it's still going in the
monorepo." CI code is edited and landed in manaflow-ai/cmux-infra (cmux/scripts/ci, cmux/tests); its
cmux/sync_to_cmux.py (the pin bump) writes this repository's copy with .github/ci-infra.manifest (sha256 and path per
file) and .github/ci-infra.pin (the cmux-infra sha). This test refuses any other change to that copy: a new file under
scripts/ci/, an edited or deleted file the manifest lists. GitHub reads workflows only from this repository, so
.github/workflows/ stays here and is edited here.
"""
from __future__ import annotations

import hashlib
import os
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / ".github" / "ci-infra.manifest"
PIN = ROOT / ".github" / "ci-infra.pin"
WHERE = ("edit it in manaflow-ai/cmux-infra (cmux/{path}) and land it there; its pin bump "
         "(cmux/sync_to_cmux.py) brings it here")


def manifest() -> dict[str, str]:
    out = {}
    for line in MANIFEST.read_text().splitlines():
        if line and not line.startswith("#"):
            digest, _, path = line.partition("  ")
            out[path] = digest
    return out


def digest(p: Path) -> str:
    if p.is_symlink():
        return "link:" + os.readlink(p)
    return hashlib.sha256(p.read_bytes()).hexdigest()


def tracked(prefix: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", prefix], capture_output=True, check=True)
    return [p for p in out.stdout.decode().split("\0") if p]


class CopyOfCmuxInfra(unittest.TestCase):
    def test_pin_is_a_sha(self) -> None:
        self.assertRegex(PIN.read_text().strip(), r"^[0-9a-f]{40}$", f"{PIN.relative_to(ROOT)}: one cmux-infra sha")

    def test_no_new_file_under_scripts_ci(self) -> None:
        listed = manifest()
        new = [p for p in tracked("scripts/ci") if p not in listed and "__pycache__" not in p]
        self.assertEqual(new, [], "new files under scripts/ci/: " + "; ".join(WHERE.format(path=p) for p in new))

    def test_listed_files_match_their_digest(self) -> None:
        bad = []
        for path, want in manifest().items():
            p = ROOT / path
            if not (p.exists() or p.is_symlink()):
                bad.append(f"{path} is deleted: {WHERE.format(path=path)}")
            elif digest(p) != want:
                bad.append(f"{path} is edited: {WHERE.format(path=path)}")
        self.assertEqual(bad, [], "\n".join(bad))

    def test_manifest_lists_only_ci_paths(self) -> None:
        other = [p for p in manifest() if not re.match(r"^(scripts/ci/|tests/[^/]+$)", p)]
        self.assertEqual(other, [], "the manifest owns scripts/ci/** and tests/ guard files only")


if __name__ == "__main__":
    unittest.main()
