#!/usr/bin/env python3
"""Every workflow file stays under GitHub's 500 KB workflow file limit, with room to spare.

GitHub refuses a workflow file over 512,000 bytes before any job starts: the run is a startup
failure with no jobs, and a pull request gets no run at all, so the change that crosses the limit
never sees its own red. On 2026-11-10 #40348 took .github/workflows/cmux-next.yml from 511,983 to
512,883 bytes and every cmux-next run on every pull request and push stopped. This guard runs in
the CI guard group, a different workflow, so it still runs when the one that grew is refused, and
it fails a margin before the limit so the next author learns while the workflow still starts.

A failure names the file, its size, the limit and what to do: move long comments to
docs/ci/<workflow>-workflow-notes/<date>-<slug>.md, one file per note so two pull requests never
add to one line (scripts/ci/entry_logs.py), and leave a `# Why: docs/ci/<workflow>-workflow-notes/<file>`
line; or move a job or a long script out of the file. It also names the largest inline `run:` blocks
and comment runs in that file, by line and bytes, so the split is a real one (the biggest piece) and
not whichever few lines the author happened to touch.

A second guard stops the growing while it is still a warning: a pull request may not grow a workflow file that ends
over nine tenths of its budget (GROWTH_LINE, 432,000 of 480,000 bytes); a shrink or no change passes. The budget
red alone did not stop it: once a file is over the budget the red is the base's too, and scripts/ci/new_red_only.sh
excuses a red the base shares, so every later addition merged green (2026-12-16: nightly.yml 483,588 -> 483,943 in
three merges while red, and cmux#85418 planned 3,500 bytes more). This one compares the change's merge commit with
its first parent, so the base's own replay of it (CMUX_GUARDS_HEAD_SHA set) has nothing to compare and is green, and
the growth is the change's own red. There is no override: move a run block into scripts/ or a job into its own
workflow, in this change or one before it.
"""
from __future__ import annotations

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
# https://docs.github.com/actions/reference/limits#workflow-file-size: "500 KB".
LIMIT = 512_000
# The room every file keeps below the limit: about ten pull requests' worth of new steps (the three
# changes before the 2026-11-10 refusal added 286, 900 and 2,300 bytes), so the guard is red for many
# changes before GitHub refuses the file. 8,192 was one large change away from the limit.
MARGIN = 32_000
# A pull request may not grow a workflow file that ends over this many bytes: nine tenths of the budget.
GROWTH_LINE = (LIMIT - MARGIN) * 9 // 10


RUN_BLOCK = re.compile(r"^(\s*)(?:- )?run: *(?:&[\w-]+ +)?[|>][-+]?\s*$")


def largest_pieces(text: str, top: int = 3) -> list[tuple[int, str, int]]:
    """(line, kind, bytes) of the biggest inline run blocks and comment runs of 4+ lines, largest first."""
    lines = text.splitlines(keepends=True)
    pieces: list[tuple[int, str, int]] = []
    i = 0
    while i < len(lines):
        line = lines[i]
        m = RUN_BLOCK.match(line)
        if m:
            indent = len(m.group(1))
            j = i + 1
            while j < len(lines) and (not lines[j].strip() or len(lines[j]) - len(lines[j].lstrip()) > indent):
                j += 1
            pieces.append((i + 1, "run block", sum(len(x.encode()) for x in lines[i:j])))
            i = j
            continue
        if line.lstrip().startswith("#"):
            j = i
            while j < len(lines) and lines[j].lstrip().startswith("#"):
                j += 1
            if j - i >= 4:
                pieces.append((i + 1, "comment", sum(len(x.encode()) for x in lines[i:j])))
            i = j
            continue
        i += 1
    return sorted(pieces, key=lambda p: -p[2])[:top]


def oversized(paths: list[Path], limit: int = LIMIT, margin: int = MARGIN) -> list[str]:
    findings = []
    for path in sorted(paths):
        size = path.stat().st_size
        if size > limit - margin:
            rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
            state = ("over the limit: GitHub refuses it before any job starts"
                     if size > limit else f"within {margin:,} bytes of the limit")
            findings.append(
                f"{rel}: {size:,} bytes, {state} ({limit:,} bytes, GitHub's 500 KB workflow file limit). "
                f"Bring it under {limit - margin:,} bytes: move each long comment to its own file under "
                f"docs/ci/{path.stem}-workflow-notes/ and leave a `# Why: docs/ci/{path.stem}-workflow-notes/<file>` line, "
                f"or move a long script to scripts/ci/ or a job to its own workflow."
                + "".join(f" Largest: {rel}:{ln} {kind}, {n:,} bytes;"
                          for ln, kind, n in largest_pieces(path.read_text(errors="replace"))).rstrip(";"))
    return findings


def committed_sizes(root: Path, rev: str) -> dict[str, int] | None:
    """Byte size of every workflow file at REV, keyed by path under ROOT, or None when REV is not readable here."""
    listing = subprocess.run(["git", "ls-tree", "-lz", "--end-of-options", rev, "--", ".github/workflows/"],
                             cwd=root, capture_output=True, text=True, errors="surrogateescape",
                             stdin=subprocess.DEVNULL)
    if listing.returncode != 0:
        return None
    sizes = {}
    for line in listing.stdout.split("\0"):
        meta, _, path = line.partition("\t")
        parts = meta.split()
        if len(parts) == 4 and parts[1] == "blob" and parts[3].isdigit():
            sizes[path] = int(parts[3])
    return sizes


def change_base(root: Path) -> str:
    """The revision this change is measured against. In a pull request's merge (and on a base tip) that is HEAD^1.
    In the base's own replay of this test (scripts/ci/new_red_only.sh sets CMUX_GUARDS_HEAD_SHA), the tree is the base
    itself, which adds nothing to itself: HEAD."""
    return "HEAD" if (os.environ.get("CMUX_GUARDS_HEAD_SHA") or "").strip() else "HEAD^1"


def grown_past_the_line(root: Path, before: dict[str, int], paths: list[Path], line: int = GROWTH_LINE,
                        budget: int = LIMIT - MARGIN) -> list[str]:
    findings = []
    for path in sorted(paths):
        rel = path.relative_to(root).as_posix()
        was, now = before.get(rel, 0), path.stat().st_size
        if now > was and now > line:
            findings.append(
                f"{rel}: grew from {was:,} to {now:,} bytes (+{now - was:,}), and it is over nine tenths "
                f"({line:,} bytes) of its {budget:,}-byte budget. A workflow file past that line may only shrink: "
                f"move a long run: block into a script under scripts/ (scripts/ci/) or a job into its own workflow, "
                f"so this change leaves it at {was:,} bytes or fewer."
                + "".join(f" Largest: {rel}:{ln} {kind}, {n:,} bytes;"
                          for ln, kind, n in largest_pieces(path.read_text(errors="replace"))).rstrip(";"))
    return findings


class WorkflowFileSize(unittest.TestCase):
    def test_every_workflow_is_under_the_limit_with_room(self) -> None:
        paths = [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]
        self.assertTrue(paths)
        findings = oversized(paths)
        self.assertEqual(findings, [], "\n" + "\n".join(findings))

    def test_no_change_grows_a_workflow_past_nine_tenths_of_its_budget(self) -> None:
        rev = change_base(ROOT)
        before = committed_sizes(ROOT, rev)
        if before is None:
            self.skipTest(f"{rev} is not readable in {ROOT} (no git history): no change to measure")
        paths = [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]
        findings = grown_past_the_line(ROOT, before, paths)
        self.assertEqual(findings, [], "\n" + "\n".join(findings))

    def test_a_file_near_or_over_the_limit_is_named_with_its_size(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            near = Path(tmp) / "near.yml"
            near.write_bytes(b"#" * (LIMIT - MARGIN + 1))
            over = Path(tmp) / "over.yml"
            over.write_bytes(b"#" * (LIMIT + 1))
            fine = Path(tmp) / "fine.yml"
            fine.write_bytes(b"#" * 10)
            findings = oversized([near, over, fine])
        self.assertEqual(len(findings), 2, findings)
        self.assertIn("near.yml: 480,001 bytes, within 32,000 bytes of the limit", findings[0])
        self.assertIn("over.yml: 512,001 bytes, over the limit", findings[1])
        self.assertIn("docs/ci/over-workflow-notes/", findings[1])

    def test_the_largest_run_block_and_comment_are_named_first(self) -> None:
        text = ("on: push\n# a\n# b\n# c\n# d\njobs:\n  j:\n    steps:\n"
                "      - run: |\n          echo small\n"
                "      - name: big\n        run: &big |\n" + "          echo big\n" * 50 +
                "      - run: echo inline\n")
        pieces = largest_pieces(text)
        self.assertEqual(pieces[0][:2], (12, "run block"))
        self.assertEqual({p[1] for p in pieces}, {"run block", "comment"})


# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


class GrowthOnAPullRequestMerge(unittest.TestCase):
    """This file's WorkflowFileSize, run in a pull request's merge commit (HEAD^1 the base, HEAD the merge) as CI runs it.

    2026-12-16: nightly.yml was 483,865 bytes on feat-cmux-next and every pull request that added to it merged green,
    because the over-budget red above is the base's too and scripts/ci/new_red_only.sh excuses a red the base shares."""

    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = git_fixture_env.init_repo(Path(temp.name) / "repo", "-b", "base")
        (self.root / "tests").mkdir()
        shutil.copy2(Path(__file__), self.root / "tests" / Path(__file__).name)
        for helper in ("git_fixture_env.py", "fleet_test_host.py"):  # what this file loads at import
            shutil.copy2(Path(__file__).with_name(helper), self.root / "tests" / helper)
        (self.root / ".github/workflows").mkdir(parents=True)

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false",
                               *args], cwd=self.root, check=True, capture_output=True, text=True,
                              env=git_fixture_env.fixture_env()).stdout.strip()

    def commit(self, sizes: dict[str, int]) -> str:
        for name, size in sizes.items():
            (self.root / ".github/workflows" / name).write_bytes(b"#" * (size - 1) + b"\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "c")
        return self.git("rev-parse", "HEAD")

    def merge(self, base: dict[str, int], change: dict[str, int]) -> tuple[str, str]:
        """A base commit, a pull request commit on it, and the merge GitHub checks out (refs/pull/N/merge)."""
        self.commit({"ci.yml": 2_000, **base})
        base_sha = self.git("rev-parse", "HEAD")
        self.git("checkout", "-qb", "pr")
        self.commit(change)
        self.git("checkout", "-q", "base")
        (self.root / "README").write_text("another merge on the base\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base moves on")
        self.git("merge", "-q", "--no-ff", "-m", "merge", "pr")
        return base_sha, self.git("rev-parse", "HEAD")

    def run_guard(self, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
        test = f"tests/{Path(__file__).name}"
        return subprocess.run([sys.executable, "-I", test, "WorkflowFileSize"], cwd=self.root, capture_output=True,
                              text=True, stdin=subprocess.DEVNULL,
                              env={**git_fixture_env.fixture_env(), **(env or {})})

    def test_growing_a_file_over_nine_tenths_of_its_budget_fails_and_names_it(self) -> None:
        self.merge({"nightly.yml": 440_000}, {"nightly.yml": 443_500})
        run = self.run_guard()
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)
        self.assertIn(".github/workflows/nightly.yml: grew from 440,000 to 443,500 bytes", run.stderr)
        self.assertIn("480,000-byte budget", run.stderr)
        self.assertIn("scripts/", run.stderr)
        self.assertIn("its own workflow", run.stderr)

    def test_the_base_replay_of_an_over_budget_file_is_green_so_the_growth_is_the_change_s_own(self) -> None:
        """cmux#85418's shape: the base already over its budget (483,865 bytes) and the change adds 3,500 more. The
        over-budget test is red on head and base alike (excused); this one is red on the head only."""
        base_sha, head_sha = self.merge({"nightly.yml": 483_865}, {"nightly.yml": 487_365})
        head = self.run_guard()
        self.assertEqual(head.returncode, 1, head.stdout + head.stderr)
        self.assertIn("grew from 483,865 to 487,365 bytes", head.stderr)
        self.git("checkout", "-q", "--detach", "HEAD^1")
        base = self.run_guard({"CMUX_GUARDS_HEAD_SHA": head_sha})
        self.assertNotIn("grew from", base.stderr)

    def test_a_depth_2_checkout_as_pr_pipeline_linux_has_runs_it_unskipped(self) -> None:
        """pr-pipeline.yml's linux job (ci/steps.toml ci-workflow-shape-guards) checks out the merge with fetch-depth: 2:
        HEAD^1 is there, so the guard judges and does not skip. (ci-guards.yml's workflow-guard-tests checks out depth 1
        and skips it; the linux step is the one that gates.)"""
        self.merge({"nightly.yml": 483_865}, {"nightly.yml": 483_915})
        shallow = Path(self.root).parent / "shallow"
        subprocess.run(["git", "clone", "-q", "--depth", "2", f"file://{self.root}", str(shallow)], check=True,
                       capture_output=True, env=git_fixture_env.fixture_env())
        self.root = shallow
        run = subprocess.run([sys.executable, "-I", f"tests/{Path(__file__).name}", "-v",
                              "WorkflowFileSize.test_no_change_grows_a_workflow_past_nine_tenths_of_its_budget"],
                             cwd=shallow, capture_output=True, text=True, stdin=subprocess.DEVNULL,
                             env=git_fixture_env.fixture_env())
        self.assertNotIn("skipped", run.stderr)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn("grew from 483,865 to 483,915 bytes", run.stderr)

    def test_a_shrink_or_no_change_of_an_over_budget_file_passes(self) -> None:
        for after in (439_000, 440_000):
            with self.subTest(after=after):
                self.setUp()
                self.merge({"nightly.yml": 440_000, "ci.yml": 2_000}, {"nightly.yml": after, "ci.yml": 2_100})
                run = self.run_guard()
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_growing_a_file_under_nine_tenths_of_its_budget_passes(self) -> None:
        self.merge({"nightly.yml": 400_000}, {"nightly.yml": 405_000})
        run = self.run_guard()
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)


if __name__ == "__main__":
    sys.exit(unittest.main())
