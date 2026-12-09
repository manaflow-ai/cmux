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
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = ROOT / ".github" / "ci-infra.manifest"
PIN = ROOT / ".github" / "ci-infra.pin"
# This guard judges only the change it is given (a pinned file edited against its digest, a new file under
# scripts/ci/), so its red is the change's own whatever the base shows. Every failure message carries GUARD: the merge
# judge reads it as a deterministic guard's red and never excuses it as a base red (cmux-infra's
# tools/land_judge/rules/base_red.py DETERMINISTIC_GUARD_MARK). Printed only on a failure.
GUARD = "[deterministic guard]"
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


def git_paths(*args: str) -> set[str]:
    out = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, check=True)
    return {path for path in os.fsdecode(out.stdout).split("\0") if path}


def changed_since(base: str) -> set[str] | None:
    """The paths changed from BASE to HEAD, or None (check the whole copy) when this tree cannot diff against BASE.
    A cmux-ci fleet job's src is HEAD's tree with no base history: `git diff BASE HEAD` exited 128 in setUpClass and
    every test of the class errored (2026-12-09, cmux#75659 at its merge with feat-cmux-next, job f0371cdb). One
    shallow fetch of BASE first; a tree that still lacks it falls back to the whole-list check, never an error."""
    have = subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", f"{base}^{{commit}}"], capture_output=True)
    if have.returncode != 0:
        subprocess.run(["git", "-C", str(ROOT), "fetch", "--quiet", "--depth=1", "origin", base],
                       capture_output=True, timeout=120)
    out = subprocess.run(["git", "-C", str(ROOT), "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--"],
                         capture_output=True)
    if out.returncode != 0:
        return None
    return {path for path in os.fsdecode(out.stdout).split("\0") if path}


class CopyOfCmuxInfra(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.listed = manifest()
        # The routed step passes the base explicitly. The changed-test workflow runs this test directly
        # and uses the same merge commit's first parent to select changed tests.
        base = os.environ.get("CMUX_CI_COPY_BASE")
        if not base and os.environ.get("GITHUB_EVENT_NAME") == "pull_request":
            merge = subprocess.run(["git", "-C", str(ROOT), "rev-list", "--parents", "-n", "1", "HEAD"],
                                   capture_output=True, check=True, text=True).stdout.split()
            if len(merge) != 3:
                raise RuntimeError("CI copy check needs the pull request merge commit and both parents")
            base = merge[1]
        cls.changed = changed_since(base) if base else None
        # The exporter can change which paths the manifest owns. Check its entire copy and pin together.
        if cls.changed and cls.changed & {".github/ci-infra.manifest", ".github/ci-infra.pin"}:
            cls.changed = None

    def test_pin_is_a_sha(self) -> None:
        self.assertRegex(PIN.read_text().strip(), r"^[0-9a-f]{40}$",
                         f"{GUARD} {PIN.relative_to(ROOT)}: one cmux-infra sha")

    def test_no_new_file_under_scripts_ci(self) -> None:
        if self.changed is None:
            paths = git_paths("ls-files", "-z", "--", "scripts/ci")
        else:
            paths = {path for path in self.changed if (ROOT / path).exists() or (ROOT / path).is_symlink()}
        new = sorted(p for p in paths if p.startswith("scripts/ci/") and p not in self.listed and "__pycache__" not in p)
        self.assertEqual(new, [], f"{GUARD} new files under scripts/ci/: "
                         + "; ".join(WHERE.format(path=p) for p in new))

    def test_listed_files_match_their_digest(self) -> None:
        bad = []
        paths = self.listed.keys() if self.changed is None else self.listed.keys() & self.changed
        for path in sorted(paths):
            want = self.listed[path]
            p = ROOT / path
            if not (p.exists() or p.is_symlink()):
                bad.append(f"{GUARD} {path} is deleted: {WHERE.format(path=path)}")
            elif digest(p) != want:
                bad.append(f"{GUARD} {path} is edited: {WHERE.format(path=path)}")
        self.assertEqual(bad, [], "\n".join(bad))

    def test_manifest_lists_only_ci_paths(self) -> None:
        other = [p for p in self.listed if not re.match(r"^(scripts/ci/|tests/(?:[^/]+|fixtures/[^/]+)$)", p)]
        self.assertEqual(other, [], f"{GUARD} the manifest owns scripts/ci/**, tests/ guards and their fixtures only")

    def test_manifest_accepts_owned_test_fixtures(self) -> None:
        self.listed = {"tests/test_ci_example.py": "0" * 64, "tests/fixtures/example.log": "0" * 64}
        self.test_manifest_lists_only_ci_paths()


class ChangedSince(unittest.TestCase):
    def test_a_base_this_tree_cannot_reach_checks_the_whole_copy(self) -> None:
        with unittest.mock.patch.object(subprocess, "run", side_effect=self.fake):
            self.assertIsNone(changed_since("0" * 40))

    def test_a_base_it_reaches_gives_the_changed_paths(self) -> None:
        self.diff_rc = 0
        with unittest.mock.patch.object(subprocess, "run", side_effect=self.fake):
            self.assertEqual(changed_since("0" * 40), {"scripts/ci/a.sh"})

    diff_rc = 128

    def fake(self, argv, **kw):
        rc = self.diff_rc if "diff" in argv else 1
        return subprocess.CompletedProcess(argv, rc, b"scripts/ci/a.sh\0" if rc == 0 else b"", b"")


if __name__ == "__main__":
    unittest.main()
