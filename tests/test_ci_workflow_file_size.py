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
not whichever few lines the author happened to touch. Before the hard guard trips, warn when a
workflow has at most 10,000 bytes left, even if it got there one small PR at a time.
"""
from __future__ import annotations

import re
import sys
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
WARN_HEADROOM = 10_000
# Warn once a file passes 90% of the guard's budget (432,000 bytes of 480,000), not only in its last 10,000 bytes.
# Every trim of nightly.yml left 1-10 KB and was used up within hours (490,649 -> 479,328 by cmux#80393 on 12-11, back
# to 489,874 by 15:00; 476,387 on 12-13 with cmux#81940 at 479,665), so a 10,000-byte warning fired only after the
# file was already one or two PRs from red. At 90% the warning names the extraction candidates while there is still
# room for a real split (a job into its own or a reusable workflow), not another comment move.
WARN_RATIO = 0.9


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


def headroom_warnings(paths: list[Path], limit: int = LIMIT, margin: int = MARGIN,
                      warn_headroom: int = WARN_HEADROOM, warn_ratio: float = WARN_RATIO) -> list[str]:
    """Warn before the existing hard guard (it already reports files over budget): a file at or past WARN_RATIO of
    the budget, or within WARN_HEADROOM bytes of it."""
    budget = limit - margin
    findings = []
    for path in sorted(paths):
        size = path.stat().st_size
        remaining = budget - size
        if remaining < 0 or (remaining > warn_headroom and size < warn_ratio * budget):
            continue
        rel = path.relative_to(ROOT) if path.is_relative_to(ROOT) else path
        pieces = largest_pieces(path.read_text(encoding="utf-8", errors="replace"))
        candidates = "".join(f" {rel}:{ln} {kind}, {n:,} bytes;" for ln, kind, n in pieces).rstrip(";")
        findings.append(
            f"{rel}: {remaining:,} bytes left before the {budget:,}-byte workflow guard "
            f"({size / budget:.0%} of it; warns from {warn_ratio:.0%})."
            + (f" Largest extraction candidates:{candidates}." if candidates else "")
        )
    return findings


def warning_command(message: str) -> str:
    # A workflow filename is checkout content, not a trusted Actions command.
    return "::warning::" + message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


class WorkflowFileSize(unittest.TestCase):
    def test_every_workflow_is_under_the_limit_with_room(self) -> None:
        paths = [*WORKFLOWS.glob("*.yml"), *WORKFLOWS.glob("*.yaml")]
        self.assertTrue(paths)
        for message in headroom_warnings(paths):
            print(warning_command(message))
        findings = oversized(paths)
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

    def test_headroom_warning_catches_small_growth_at_budget_boundaries(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            safe = root / "safe.yml"
            threshold = root / "threshold.yaml"
            full = root / "full.yml"
            over = root / "over.yml"
            # The multibyte comment proves that the warning uses file bytes, not characters.
            comment = "# é\n" * 4
            prefix = comment.encode("utf-8")
            for path, size in ((safe, 79), (threshold, 80), (full, 90), (over, 91)):
                path.write_bytes(prefix + b"#" * (size - len(prefix)))
            warnings = headroom_warnings([safe, threshold, full, over], 100, 10, 10)
            self.assertEqual(len(warnings), 2)
            self.assertIn("full.yml: 0 bytes left", warnings[0])
            self.assertIn("threshold.yaml: 10 bytes left", warnings[1])
            self.assertIn("threshold.yaml:1 comment, 80 bytes", warnings[1])
            self.assertEqual(len(oversized([safe, threshold, full, over], 100, 10)), 1)

    def test_a_file_past_ninety_percent_of_the_budget_warns(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            under, at, near = root / "under.yml", root / "at.yml", root / "near.yml"
            # budget 1,000 bytes (limit 1,100, margin 100); headroom 10 alone would warn only from 990
            for path, size in ((under, 899), (at, 900), (near, 950)):
                path.write_bytes(b"#" * size)
            warnings = headroom_warnings([under, at, near], 1_100, 100, 10)
        self.assertEqual(len(warnings), 2, warnings)
        self.assertIn("at.yml: 100 bytes left before the 1,000-byte workflow guard (90% of it; warns from 90%)",
                      warnings[0])
        self.assertIn("near.yml: 50 bytes left", warnings[1])

    def test_warning_commands_escape_checkout_text(self) -> None:
        self.assertEqual(warning_command("a%\r\nb"), "::warning::a%25%0D%0Ab")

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
