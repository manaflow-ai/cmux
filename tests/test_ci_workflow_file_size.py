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
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import guard_delta  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
# https://docs.github.com/actions/reference/limits#workflow-file-size: "500 KB".
LIMIT = 512_000
# The room every file keeps below the limit: about ten pull requests' worth of new steps (the three
# changes before the 2026-11-10 refusal added 286, 900 and 2,300 bytes), so the guard is red for many
# changes before GitHub refuses the file. 8,192 was one large change away from the limit.
MARGIN = 32_000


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


def blob_sizes(base: str) -> dict[str, int]:
    tree = guard_delta.git(ROOT, "ls-tree", "-r", "-l", "-z", base, "--", ".github/workflows")
    if tree is None:
        raise RuntimeError(f"Cannot read workflow sizes at {base}")
    sizes = {}
    for entry in tree.decode(errors="surrogateescape").split("\0"):
        if entry:
            metadata, name = entry.split("\t", 1)
            mode, kind, _, size = metadata.split()
            if kind == "blob" and mode != "120000":
                sizes[name] = int(size)
    return sizes


def oversized(paths: list[Path], limit: int = LIMIT, margin: int = MARGIN,
              base_sizes: dict[str, int] | None = None) -> list[str]:
    findings = []
    for path in sorted(paths):
        size = path.stat().st_size
        rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
        base_size = (base_sizes or {}).get(rel.as_posix(), 0)
        if size > max(limit - margin, base_size):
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


class WorkflowFileSize(unittest.TestCase):
    def test_every_workflow_is_under_the_limit_with_room(self) -> None:
        paths = [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]
        self.assertTrue(paths)
        base = guard_delta.base_commit(ROOT)
        findings = oversized(paths, base_sizes=blob_sizes(base) if base else None)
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

    def test_a_pr_can_shrink_an_inherited_oversize_file_but_cannot_grow_it(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "near.yml"
            base_size = LIMIT - MARGIN + 2
            base_sizes = {path.as_posix(): base_size}
            for size in (base_size - 1, base_size):
                path.write_bytes(b"#" * size)
                self.assertEqual(oversized([path], base_sizes=base_sizes), [])
                self.assertEqual(len(oversized([path])), 1)
            path.write_bytes(b"#" * (base_size + 1))
            self.assertEqual(len(oversized([path], base_sizes=base_sizes)), 1)
            self.assertEqual(len(oversized([path], base_sizes={})), 1)

    def test_the_largest_run_block_and_comment_are_named_first(self) -> None:
        text = ("on: push\n# a\n# b\n# c\n# d\njobs:\n  j:\n    steps:\n"
                "      - run: |\n          echo small\n"
                "      - name: big\n        run: &big |\n" + "          echo big\n" * 50 +
                "      - run: echo inline\n")
        pieces = largest_pieces(text)
        self.assertEqual(pieces[0][:2], (12, "run block"))
        self.assertEqual({p[1] for p in pieces}, {"run block", "comment"})


if __name__ == "__main__":
    sys.exit(unittest.main())
