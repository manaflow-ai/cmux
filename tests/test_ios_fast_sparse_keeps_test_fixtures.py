#!/usr/bin/env python3
"""The hosted-Mac ios fast verdict checks out without cmux-next-ios/verify/ (proof media, cmux#65581), but some kit
tests read fixtures under verify/ from disk. Each such path must be kept by both sparse checkouts (pr-pipeline.yml's
ios-fast job and ios-link-ffi-cache-seed.yml's seed job), or every verdict that runs those tests on a hosted Mac fails
(cmux#65051: AgentCLIHybridProofTests "no fixture at .../verify/agent-cli-hybrid/parity/...")."""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
TESTS = ROOT / "cmux-next-ios/CmuxMobileKit/Tests"
# A file path a test builds from its own location: .appendingPathComponent("verify/DIR/...").
READ = re.compile(r'appendingPathComponent\("verify/([A-Za-z0-9._-]+)/')


def sparse_lists() -> dict[str, list[str]]:
    lists = {}
    for name, job in (("pr-pipeline.yml", "ios-fast"), ("ios-link-ffi-cache-seed.yml", "seed")):
        steps = yaml.safe_load((ROOT / ".github/workflows" / name).read_text())["jobs"][job]["steps"]
        for step in steps:
            sparse = (step.get("with") or {}).get("sparse-checkout")
            if sparse and "!/cmux-next-ios/verify/" in sparse:
                lists[name] = sparse.split()
    return lists


def kept(patterns: list[str], path: str) -> bool:
    """Last matching pattern wins, as in git's non-cone sparse-checkout."""
    result = False
    for pattern in patterns:
        negate = pattern.startswith("!")
        body = pattern[1:] if negate else pattern
        if body == "/*" or path.startswith(body):
            result = not negate
    return result


class SparseKeepsTestFixtures(unittest.TestCase):
    def test_both_hosted_checkouts_are_found(self):
        self.assertEqual(set(sparse_lists()), {"pr-pipeline.yml", "ios-link-ffi-cache-seed.yml"})

    def test_every_verify_dir_a_kit_test_reads_is_checked_out(self):
        dirs = {m.group(1) for f in TESTS.rglob("*.swift") for m in READ.finditer(f.read_text(errors="ignore"))}
        self.assertIn("agent-cli-hybrid", dirs)  # the reader this guards; a rename must update READ
        for name, patterns in sparse_lists().items():
            for d in sorted(dirs):
                self.assertTrue(kept(patterns, f"/cmux-next-ios/verify/{d}/x.json"),
                                f"{name}: kit tests read cmux-next-ios/verify/{d}/ but the hosted sparse checkout drops it")

    def test_proof_media_stays_out(self):
        for name, patterns in sparse_lists().items():
            self.assertFalse(kept(patterns, "/cmux-next-ios/verify/screenshots/a.png"), name)


if __name__ == "__main__":
    unittest.main()
