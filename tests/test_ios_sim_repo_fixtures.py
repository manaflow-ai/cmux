"""Keep repository files read by kit tests available on simulators without a checkout.

Tests resolve paths through CheckoutPath.of. The simulator build checks out the
manifest entries and packs them alongside the test products.
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "cmux-next-ios/CmuxMobileKit/Tests"
MANIFEST = ROOT / "scripts/ci/ios-sim-repo-fixtures.txt"
KIT_YML = ROOT / ".github/workflows/cmux-next-ios-kit.yml"
# Runs on Linux under swift test with its checkout, not on a pool phone.
LINUX_ONLY = {"CmuxMobileLinkFFILinuxTests"}
RAW = re.compile(r"fileURLWithPath:\s*(#filePath|filePath)\b")
READ = re.compile(r'(?:appendingPathComponent\(\s*|appending\(path:\s*)"([^"\\]+(?:\\\([^)]*\)[^"\\]*)*)"')


def manifest() -> list[str]:
    if MANIFEST.exists():
        return [l.strip() for l in MANIFEST.read_text().splitlines() if l.strip() and not l.startswith("#")]
    # ci-stable lays this manifest over the checkout in CI. Keep the guard runnable
    # from a plain developer checkout before that overlay, using the same sparse list.
    job = KIT_YML.read_text()
    job = job[job.index("\n  kit-sim-fleet:"):]
    block = job[job.index("sparse-checkout: |"):job.index("sparse-checkout-cone-mode")]
    excluded = {"scripts/ci", ".github/actions/ci-infra-lay"}
    return [line.strip() for line in block.splitlines()[1:]
            if line.strip() and line.strip() not in excluded]


def covered(read: str, entries: list[str]) -> bool:
    read = read.split("\\(")[0].rstrip("/")
    for entry in entries:
        parts = entry.split("/")
        for i in range(len(parts)):
            suffix = "/".join(parts[i:])
            if read == suffix or read.startswith(suffix + "/") or suffix.startswith(read + "/"):
                return True
    return False


def readers() -> list[Path]:
    return [p for p in sorted(TESTS.rglob("*.swift"))
            if p.parent.name not in LINUX_ONLY and "#filePath" in p.read_text()]


class RepoFixturesTests(unittest.TestCase):
    def test_every_file_path_read_goes_through_checkout_path(self) -> None:
        raw = [f"{p.relative_to(ROOT)}:{n}" for p in readers()
               for n, line in enumerate(p.read_text().splitlines(), 1)
               if RAW.search(line) and "CheckoutPath.of(" not in line]
        self.assertEqual(raw, [], "wrap #filePath in CheckoutPath.of(...) so the Linux pool phone finds the file")

    def test_every_target_with_a_reader_has_the_same_checkout_path(self) -> None:
        copies = {p.parent.name for p in readers()}
        texts = set()
        for target in sorted(copies):
            helper = TESTS / target / "CheckoutPath.swift"
            self.assertTrue(helper.exists(), f"{target} reads #filePath with no CheckoutPath.swift")
            texts.add(helper.read_text())
        self.assertLessEqual(len(texts), 1, "the CheckoutPath.swift copies differ")

    def test_every_repo_read_is_in_the_manifest(self) -> None:
        entries = manifest()
        def repo_path(m: str) -> bool:  # a temp file name (`wallpaper-\(UUID())`) is not a repo read
            m = m.split("\\(")[0]
            return "/" in m or bool(re.search(r"\.\w+$", m))
        missing = [f"{p.relative_to(ROOT)}: {m}" for p in readers() for m in READ.findall(p.read_text())
                   if repo_path(m)]
        missing = [m for m in missing if not covered(m.split(": ", 1)[1], entries)]
        self.assertEqual(missing, [], f"add these to {MANIFEST.relative_to(ROOT)}")

    def test_the_detector_sees_a_missing_path(self) -> None:
        entries = manifest()
        self.assertTrue(covered("verify/agent-cli-hybrid/parity/\\(name).json", entries))
        self.assertTrue(covered("cmux-tui/spec", entries))
        self.assertFalse(covered("schemas/other/x.json", entries))

    def test_every_manifest_entry_is_tracked(self) -> None:
        for entry in manifest():
            out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", entry], capture_output=True, text=True)
            self.assertTrue(out.stdout.strip(), f"{entry} in the manifest is not a tracked path")

    def test_the_fleet_builds_sparse_checkout_holds_the_manifest(self) -> None:
        text = KIT_YML.read_text()
        job = text[text.index("\n  kit-sim-fleet:"):]
        block = job[job.index("sparse-checkout: |"):job.index("sparse-checkout-cone-mode")]
        listed = {l.strip() for l in block.splitlines()[1:]}
        self.assertEqual(sorted(set(manifest()) - listed), [], "kit-sim-fleet's sparse checkout lacks these")

    def test_both_build_paths_pack_the_fixtures(self) -> None:
        workflow = KIT_YML.read_text()
        for step in ("kit-sim-fleet", "kit-tests"):
            with self.subTest(job=step):
                job = workflow.split(f"\n  {step}:", 1)[1]
                body = re.split(r"^  [\w-]+:", job, maxsplit=1, flags=re.MULTILINE)[0]
                self.assertIn('scripts/ci/ios-sim-pool.sh pack-fixtures "$out"', body)


if __name__ == "__main__":
    unittest.main()
