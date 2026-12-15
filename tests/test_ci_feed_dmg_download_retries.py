"""A feed DMG download in a workflow survives a reset, and a launch smoke that cannot download is cannot-run.

On 2026-12-10 the nightly-next launch smoke went red on main (run 48496343458, job 148999574917): its
`curl -fsSL --retry 3` of a 308 MB DMG from files-next.cmux.com died after 6 minutes with
`curl: (56) Recv failure: Connection reset by peer`. Plain `--retry` never retries exit 56 (cmuxterm-hq
docs/handbook/network-transfer-stalls-the-whole-job.md), and the failed step failed the job, though the smoke's
own verdict was cannot-run ("nothing is rolled back"), which every other could-not-run path reports green.

The class this closes:
- every curl in .github/workflows that writes a .dmg retries every transport error (`--retry-all-errors`)
  and is bounded (`--connect-timeout`, `--max-time`, and a low-speed abort);
- the post-publish launch smoke's download is a could-not-run path: it does not fail the job, the launch is
  skipped, and the verdict step reads the missing attempts as cannot-run.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SMOKE = WORKFLOWS / "nightly-next-launch-smoke.yml"

DMG_OUT = re.compile(r"(?:-o|--output)\s+\S*\.dmg\b")


def dmg_curls() -> list[tuple[str, int, str]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if re.search(r"\bcurl\b", line) and DMG_OUT.search(line):
                found.append((path.name, number, line.strip()))
    return found


def step_block(text: str, name: str) -> str:
    lines = text.splitlines()
    for i, line in enumerate(lines):
        if line.strip() == f"- name: {name}":
            indent = len(line) - len(line.lstrip())
            block = [line]
            for nxt in lines[i + 1 :]:
                stripped = nxt.lstrip()
                if stripped and len(nxt) - len(stripped) <= indent:
                    break
                block.append(nxt)
            return "\n".join(block)
    raise AssertionError(f"no step named {name!r}")


class FeedDmgDownloadRetries(unittest.TestCase):
    def test_there_are_dmg_downloads_to_check(self) -> None:
        self.assertTrue(any(name == SMOKE.name for name, _, _ in dmg_curls()))

    def test_every_workflow_dmg_curl_retries_a_reset_and_is_bounded(self) -> None:
        missing = []
        for name, number, line in dmg_curls():
            if "-w '%{http_code}'" in line:
                continue  # update-homebrew.yml reads the status itself and loops on it
            for flag in ("--retry-all-errors", "--connect-timeout", "--max-time", "--speed-limit", "--speed-time"):
                if flag not in line:
                    missing.append(f"{name}:{number} lacks {flag}: {line}")
        self.assertEqual(missing, [])

    def test_the_launch_smokes_failed_download_is_cannot_run_not_red(self) -> None:
        text = SMOKE.read_text()
        download = step_block(text, "Download the feed's DMG")
        self.assertIn("id: dmg", download)
        self.assertRegex(download, r"\n\s+continue-on-error: true\n")
        self.assertRegex(download, r"\n\s+timeout-minutes: \d+\n")
        launch = step_block(text, "Launch the app from a fresh home")
        self.assertIn("steps.dmg.outcome == 'success'", launch)
        record = step_block(text, "Record the verdict")
        self.assertIn("if: always()", record)


if __name__ == "__main__":
    unittest.main()
