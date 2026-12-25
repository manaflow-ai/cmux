#!/usr/bin/env python3
"""Every CI run of CmuxMobileKit's tests caps Swift Testing's width.

Swift Testing starts every test of a plan at once in one runner. On a 6-vCPU hosted Mac about 1190
CmuxMobileLiveTests started together, over 700 took over 10 s, and the wall-clock tests (time limits, deadlines,
waits) failed a different set each run (cmux#64037 ios-fast jobs 141226850864, 141191977023; other PRs' jobs
141224894123, 141220344838). The cap is TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH (TEST_RUNNER_
carries it into the simulator's test process). This test fails a new kit test invocation that forgets it, in
scripts/ci/*.sh and in ci/steps.toml: the PR step ios-kit there ran uncapped while every other run was capped, because
this scan read only the scripts (run 51192632146: 13 failed simulator tests, then 6 others on the same commit).

The macOS `swift test` runs of the kit (ci/steps.toml's ios-kit-macos, the kit workflow, the Mac fallback rerun) take
the same cap without the prefix, SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH: uncapped on a loaded fleet Mac, a
thousand tests in flight made their `.timeLimit(.minutes(1))` measure their neighbours (T38: 31 issues on a
loaded fleet Mac). A run with `--no-parallel` or a `--filter` of its own suites is exempt.

    python3 tests/test_ci_kit_test_width.py
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CAP = "TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"
# How far above an xcodebuild a cap set into the command's env array (kit_env+=...) may sit.
WINDOW = 8
# The measured tests' run of their own: the helper sets the width (1) in the env it gives xcodebuild.
# So does kit_recheck_alone.py, which runs the failed tests again one at a time.
MEASURED = re.compile(r'ios_kit_measured_alone\.py"?\s+run\b|\bkit_recheck_alone\.py\s')
# The `swift test` runs of the kit, and how far above one an `export` of the cap may sit in its script.
SWIFT_CAP = "SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH"
SWIFT_FILES = ("ci/steps.toml", ".github/workflows/cmux-next-ios-kit.yml", "scripts/ci/swift-mac-fallback-rerun.sh")
SWIFT_WINDOW = 20


def commands(text: str) -> list[tuple[int, str]]:
    """Each shell command with its backslash continuations joined, with its first line number."""
    out: list[tuple[int, str]] = []
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        start, parts = i, [lines[i]]
        while parts[-1].rstrip().endswith("\\") and i + 1 < len(lines):
            i += 1
            parts.append(lines[i])
        out.append((start, " ".join(p.rstrip().rstrip("\\") for p in parts)))
        i += 1
    return out


def kit_test_runs(path: Path) -> list[tuple[int, str, bool]]:
    """(line, command, capped) for each xcodebuild that runs CmuxMobileKit-Package tests."""
    text = path.read_text()
    lines = text.splitlines()
    runs = []
    for start, cmd in commands(text):
        if cmd.lstrip().startswith("#") or "xcodebuild" not in cmd or "CmuxMobileKit" not in cmd:
            continue
        if not re.search(r'xcodebuild\s+(test\b|test-without-building\b|"\$action")', cmd):
            continue
        before = "\n".join(lines[max(0, start - WINDOW):start])
        # scripts/ci/ios_kit_measured_alone.py runs the measured tests alone and sets the width to 1 itself (T43).
        capped = CAP in cmd or (CAP in before) or MEASURED.search(cmd) is not None
        runs.append((start + 1, cmd.strip(), capped))
    return runs


def kit_swift_test_runs(path: Path) -> list[tuple[int, str, bool]]:
    """(line, command, capped) for each parallel `swift test` of CmuxMobileKit (or of the fallback's "$package")."""
    text = path.read_text()
    lines = text.splitlines()
    runs = []
    for start, cmd in commands(text):
        body = cmd.lstrip()
        if body.startswith("#") or not re.search(r"\bswift test\s+--", cmd):
            continue
        if "CmuxMobileKit" not in cmd and '"$package"' not in cmd:
            continue
        if "--no-parallel" in cmd or re.search(r"--filter\s+[A-Za-z]", cmd):
            continue
        before = "\n".join(lines[max(0, start - SWIFT_WINDOW):start])
        capped = SWIFT_CAP in cmd or re.search(rf"^\s*export\s+{SWIFT_CAP}=", before, re.M) is not None
        runs.append((start + 1, cmd.strip(), capped))
    return runs


class KitTestWidthTest(unittest.TestCase):
    def test_every_kit_test_run_caps_swift_testing_width(self) -> None:
        found, missing = 0, []
        for path in [*sorted((ROOT / "scripts" / "ci").glob("*.sh")), ROOT / "ci" / "steps.toml"]:
            for line, cmd, capped in kit_test_runs(path):
                found += 1
                if not capped:
                    missing.append(f"{path.relative_to(ROOT)}:{line}: {cmd[:160]}")
        self.assertGreaterEqual(found, 6, "the scan found fewer kit test runs than exist; the matcher broke")
        self.assertEqual(missing, [], f"set {CAP} (the cores) on these kit test runs:\n" + "\n".join(missing))

    def test_every_kit_swift_test_run_caps_swift_testing_width(self) -> None:
        found, missing = 0, []
        for name in SWIFT_FILES:
            for line, cmd, capped in kit_swift_test_runs(ROOT / name):
                found += 1
                if not capped:
                    missing.append(f"{name}:{line}: {cmd[:160]}")
        self.assertGreaterEqual(found, 3, "the scan found fewer kit swift test runs than exist; the matcher broke")
        self.assertEqual(missing, [], f"export {SWIFT_CAP} (the cores) before these kit swift test runs:\n"
                         + "\n".join(missing))

    def test_an_uncapped_swift_test_run_is_caught(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "x.sh"
            p.write_text("swift test --package-path cmux-next-ios/CmuxMobileKit \\\n  --skip CmuxMobileInstantPerfTests\n"
                         "swift test --package-path cmux-next-ios/CmuxMobileKit --no-parallel --filter X\n"
                         "swift test --package-path cmux-next-ios/CmuxMobileKit --filter CmuxMobileInstantPerfTests\n")
            self.assertEqual([c for _, _, c in kit_swift_test_runs(p)], [False])
            p.write_text(f'export {SWIFT_CAP}="$(sysctl -n hw.physicalcpu)"\n'
                         "swift test --package-path cmux-next-ios/CmuxMobileKit --skip X\n")
            self.assertEqual([c for _, _, c in kit_swift_test_runs(p)], [True])

    def test_an_uncapped_run_is_caught(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "x.sh"
            p.write_text("(cd cmux-next-ios/CmuxMobileKit && xcodebuild test \\\n  -scheme CmuxMobileKit-Package)\n")
            self.assertEqual([c for _, _, c in kit_test_runs(p)], [False])
            p.write_text(f"{CAP}=6 xcodebuild test -scheme CmuxMobileKit-Package\n")
            self.assertEqual([c for _, _, c in kit_test_runs(p)], [True])
            p.write_text("python3 -I scripts/ci/ios_kit_measured_alone.py run --result r -- \\\n"
                         "  xcodebuild test-without-building -scheme CmuxMobileKit-Package\n")
            self.assertEqual([c for _, _, c in kit_test_runs(p)], [True])

    def test_the_measured_helper_sets_the_width(self) -> None:
        text = (ROOT / "scripts/ci/ios_kit_measured_alone.py").read_text()
        self.assertIn(f'"{CAP}": "1"', text)
        self.assertIn(f'"{CAP}": "1"', (ROOT / "cmux-next-ios/scripts/kit_recheck_alone.py").read_text())


if __name__ == "__main__":
    unittest.main()
