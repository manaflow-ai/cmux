#!/usr/bin/env python3
"""Detector: no Xcode-pinned job may read the Mac overflow variable in its runs-on.

RFD 0185 (one fleet standard): the overflow must never land an Xcode-pinned job on a host below the pin.
vars.CI_OVERFLOW_MAC names a Blacksmith macOS label when hq's ci_overflow_watchdog
(tools/fleet-reconcilers/ci_overflow_watchdog.py) flips it on, and that image carries only Xcode 27.1, under
scripts/ci/xcode-pins.txt's 27.2. On 2026-12-09 the watchdog flipped it on at 20:14:54Z (hq run 48395334212,
"slow: p90 wait 836 s of 17 mac jobs started in the last 15 min, bound 600 s"); every iPhone archive after that
failed "Select Xcode" (runs 48405658427, 48409381535) and TestFlight had no upload for 6 h.

A job is Xcode-pinned when it (or a local composite action it uses) runs scripts/select-ci-xcode.sh, reads
scripts/ci/xcode-pins.txt, or selects an Xcode by hand (xcode-select -s, DEVELOPER_DIR). Such a job takes the
owned Mac label (`cmux-mac`, which the CI controller grants only to Macs at the pin) and never the overflow
variable. feat-cmux-next folded the variable out of these routes in cmux#75070; this guard keeps every branch so.

Run: python3 tests/test_ci_overflow_mac_xcode_pin.py
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
ACTIONS = ROOT / ".github" / "actions"

# The Mac overflow switch, which holds a vendor label when on: CI_OVERFLOW_MAC or a CI_OVERFLOW_MAC_* split of it.
# (CI_PAID_MACOS_OVERFLOW is a '1' flag between two macOS 15 labels whose pin row is 26.3; not this class.)
OVERFLOW_MAC = re.compile(r"vars\.CI_OVERFLOW_MAC\w*\b")
XCODE_PIN = re.compile(r"select-ci-xcode\.sh|xcode-pins\.txt|xcode-select\s+(?:-s|--switch)\b|\bDEVELOPER_DIR\s*[:=]")
JOB = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", re.M)
LOCAL_ACTION = re.compile(r"uses:\s*\./(\.github/actions/[A-Za-z0-9_./-]+)")


def strip_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def jobs(text: str) -> dict[str, str]:
    """The `jobs:` map's blocks, by job id, comment lines dropped."""
    match = re.search(r"^jobs:\s*$", text, re.M)
    if not match:
        return {}
    body = text[match.end():]
    end = re.search(r"^\S", body, re.M)
    body = body[:end.start()] if end else body
    heads = list(JOB.finditer(body))
    return {head.group(1): strip_comments(body[head.end():heads[i + 1].start() if i + 1 < len(heads) else len(body)])
            for i, head in enumerate(heads)}


def runs_on(job: str) -> str:
    """The job's runs-on value, a one-line expression or an indented list or map."""
    match = re.search(r"^(\s+)runs-on:(.*)$", job, re.M)
    if not match:
        return ""
    indent, lines = len(match.group(1)), [match.group(2)]
    for line in job[match.end():].splitlines()[1:]:
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        lines.append(line)
    return "\n".join(lines)


def action_text(path: str, seen: set[str]) -> str:
    """A local composite action's text with the local actions it uses, once each."""
    if path in seen:
        return ""
    seen.add(path)
    base = ROOT / path
    for candidate in (base / "action.yml", base / "action.yaml", base):
        if candidate.is_file():
            text = strip_comments(candidate.read_text(encoding="utf-8"))
            return text + "".join(action_text(used, seen) for used in LOCAL_ACTION.findall(text))
    return ""


def pinned(job: str) -> bool:
    seen: set[str] = set()
    return bool(XCODE_PIN.search(job + "".join(action_text(used, seen) for used in LOCAL_ACTION.findall(job))))


def offenders(workflow_dir: Path = WORKFLOWS) -> list[str]:
    found = []
    for path in sorted(workflow_dir.glob("*.y*ml")):
        for name, job in jobs(path.read_text(encoding="utf-8")).items():
            if OVERFLOW_MAC.search(runs_on(job)) and pinned(job):
                found.append(f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{name}")
    return found


class OverflowMacXcodePinTest(unittest.TestCase):
    def test_no_xcode_pinned_job_reads_the_mac_overflow(self) -> None:
        found = offenders()
        self.assertEqual(found, [], "these Xcode-pinned jobs read the Mac overflow variable in runs-on; with it on they "
                         "land on a Blacksmith Mac below scripts/ci/xcode-pins.txt and fail Select Xcode. Route them "
                         "to 'cmux-mac' (or a fromJSON list with an xcode-<pin> label) without vars.CI_OVERFLOW_MAC:\n  "
                         + "\n  ".join(found))

    def test_detector_catches_the_2026_12_09_archive_route(self) -> None:
        job = ("    runs-on: ${{ needs.pick.outputs.dedicated || vars.CI_OVERFLOW_MAC || "
               "fromJSON('[\"cmux-mac\",\"xcode-27.2\"]') }}\n    steps:\n      - run: ./scripts/select-ci-xcode.sh\n")
        self.assertTrue(OVERFLOW_MAC.search(runs_on(job)))
        self.assertTrue(pinned(job))

    def test_detector_reads_multiline_runs_on_and_skips_comments(self) -> None:
        job = ("    # vars.CI_OVERFLOW_MAC is not read here\n    runs-on:\n      - ${{ vars.CI_OVERFLOW_MAC_X || 'cmux-mac' }}\n"
               "    steps:\n      - run: xcode-select -s /Applications/Xcode_27.2.app\n")
        self.assertTrue(OVERFLOW_MAC.search(runs_on(strip_comments(job))))
        self.assertTrue(pinned(job))

    def test_unpinned_overflow_job_and_pinned_owned_job_pass(self) -> None:
        unpinned = "    runs-on: ${{ vars.CI_OVERFLOW_MAC || 'cmux-mac' }}\n    steps:\n      - run: echo hi\n"
        owned = "    runs-on: ${{ 'cmux-mac' }}\n    steps:\n      - run: ./scripts/select-ci-xcode.sh\n"
        self.assertFalse(pinned(unpinned))
        self.assertFalse(OVERFLOW_MAC.search(runs_on(owned)))
        self.assertFalse(OVERFLOW_MAC.search(runs_on("    runs-on: ${{ vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}\n")))
        self.assertFalse(OVERFLOW_MAC.search(runs_on("    runs-on: ${{ vars.CI_PAID_MACOS_OVERFLOW == '1' && 'x' || 'y' }}\n")))


if __name__ == "__main__":
    unittest.main()
