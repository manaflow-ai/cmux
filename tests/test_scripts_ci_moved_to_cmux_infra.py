#!/usr/bin/env python3
"""scripts/ci/** is a copy of manaflow-ai/cmux-infra's cmux/scripts/ci: edit it there.

Leo, 2026-12-07: "i merged all those things. those 99% feel like infra/ci. so idk why it's still going in the
monorepo." CI code is edited and landed in manaflow-ai/cmux-infra (cmux/scripts/ci); its cmux/sync_to_cmux.py (the
pin bump) writes this repository's copy with .github/ci-infra.manifest (sha256 and path per file) and
.github/ci-infra.pin (the cmux-infra sha). This test refuses any other change to that copy: a new file under
scripts/ci/, an edited or deleted file the manifest lists. GitHub reads workflows only from this repository, so
.github/workflows/ stays here and is edited here.

The tests that guard those workflows (tests/test_*) live here, beside what they read, and are edited here. Leo,
2026-12-09: "please stop having these jobs have so much duplication". One copy of each guard test: cmux-infra's
cmux-guards runs this repository's tests at the checked-out ref with its scripts/ci laid over them, the same tree
cmux's own CI runs (cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md), so the manifest lists scripts/ci only.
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


def parse(text: str) -> dict[str, str]:
    out = {}
    for line in text.splitlines():
        if line and not line.startswith("#"):
            digest, _, path = line.partition("  ")
            out[path] = digest
    return out


def manifest() -> dict[str, str]:
    return parse(MANIFEST.read_text())


def digest(p: Path) -> str:
    # Hash the committed blob, not the disk: CI jobs lay the ci-infra-overlay
    # artifact (ci-stable) over scripts/ci, which is not this PR's edit.
    rel = p.relative_to(ROOT).as_posix()
    tree = subprocess.run(["git", "-C", str(ROOT), "ls-tree", "HEAD", "--", rel],
                          capture_output=True, text=True).stdout.split()
    if tree:
        blob = subprocess.run(["git", "-C", str(ROOT), "cat-file", "blob", tree[2]],
                              capture_output=True, check=True).stdout
        if tree[0] == "120000":
            return "link:" + os.fsdecode(blob)
        return hashlib.sha256(blob).hexdigest()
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
        # Depth only where the tree is already shallow: a full job checkout stays full for the tests beside this one
        # (tests/test_ci_no_shallow_dev_fetch.py, cmux#40871).
        shallow = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--is-shallow-repository"],
                                 capture_output=True, text=True).stdout.strip() == "true"
        depth = ["--depth=1"] if shallow else ["--filter=blob:none"]
        subprocess.run(["git", "-C", str(ROOT), "fetch", "--quiet", *depth, "origin", base],
                       capture_output=True, timeout=120)
    out = subprocess.run(["git", "-C", str(ROOT), "diff", "--name-only", "--no-renames", "-z", base, "HEAD", "--"],
                         capture_output=True)
    if out.returncode != 0:
        return None
    return {path for path in os.fsdecode(out.stdout).split("\0") if path}


# RFD 0284 step 3 deleted the pin and manifest: cmux CI reads cmux-infra scripts/ci at ci-stable through the
# ci-infra-overlay workflow. This file stays because cmux-infra's fast_gate COPY_GUARD runs it by path and its own
# test drives it in a fixture repo that still carries a manifest: there the old guard runs, here CopyRetired does.
OVERLAY = ROOT / ".github" / "workflows" / "ci-infra-overlay.yml"


@unittest.skipUnless(MANIFEST.is_file(), "no pinned copy: RFD 0284 retired it (CopyRetired checks that)")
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
        # A pin bump rewrites the whole copy: check its entire copy and pin together.
        if cls.changed and ".github/ci-infra.pin" in cls.changed:
            cls.changed = None
        # A manifest change without a pin move (one that only drops paths, as when the tests left it) is checked
        # for what it changes: each path it adds or gives a new digest, beside the files the change touches.
        elif cls.changed and ".github/ci-infra.manifest" in cls.changed:
            old = subprocess.run(["git", "-C", str(ROOT), "show", f"{base}:.github/ci-infra.manifest"],
                                 capture_output=True, text=True)
            before = parse(old.stdout) if old.returncode == 0 else {}
            cls.changed |= {p for p, d in cls.listed.items() if before.get(p) != d}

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
        other = [p for p in self.listed if not re.match(r"^scripts/ci/", p)]
        self.assertEqual(other, [], f"{GUARD} the manifest owns scripts/ci/** only; tests/ are edited here")

    def test_a_listed_test_is_refused(self) -> None:
        self.listed = {"scripts/ci/example.py": "0" * 64, "tests/test_ci_example.py": "0" * 64}
        with self.assertRaises(AssertionError):
            self.test_manifest_lists_only_ci_paths()


@unittest.skipIf(MANIFEST.is_file(), "a pinned copy is here: CopyOfCmuxInfra guards it")
class CopyRetired(unittest.TestCase):
    def test_ci_reads_ci_stable_and_no_pinned_copy_remains(self) -> None:
        self.assertFalse(PIN.exists(), f"{GUARD} {PIN.relative_to(ROOT)} is back: RFD 0284 removed the pin and manifest")
        self.assertTrue(OVERLAY.is_file(), f"{GUARD} {OVERLAY.relative_to(ROOT)} lays ci-stable scripts/ci now the pin is gone")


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
