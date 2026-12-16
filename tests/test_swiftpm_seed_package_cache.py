#!/usr/bin/env python3
"""Every CI script that hands xcodebuild a -packageCachePath seeds that cache's artifacts/ from the host store.

SwiftPM given -packageCachePath X reads binary artifacts from X/artifacts, not ~/Library/Caches/org.swift.swiftpm.
The golden compile seeded the default cache, so on a seed miss xcodebuild downloaded every binary target from
GitHub and failed when Sentry's download timed out (run 48471380662, 2026-12-09); the nightly Release build had
the same bug once (run 47487073551). Each such script must call swiftpm_seed_package_cache (scripts/ci/lib/
swiftpm-seed.sh), the one path that seeds a package cache.
"""
import pathlib
import unittest

CI = pathlib.Path(__file__).resolve().parent.parent / "scripts" / "ci"
EXEMPT = {
    "swiftpm_prefetch_binary_artifacts.py",  # the seeder itself
    "swiftpm-cache-layout",  # documents the layout
}


class SeedPackageCache(unittest.TestCase):
    def test_every_package_cache_is_seeded(self):
        users = [p for p in CI.rglob("*") if p.is_file() and p.name not in EXEMPT
                 and "-packageCachePath" in p.read_text(errors="replace")]
        self.assertGreaterEqual(len(users), 4, users)
        unseeded = []
        for path in users:
            text = path.read_text(errors="replace")
            if "swiftpm_seed_package_cache " in text:
                continue
            unseeded.append(str(path.relative_to(CI)))
        self.assertEqual(unseeded, [], "these pass -packageCachePath but never seed its artifacts/")


if __name__ == "__main__":
    unittest.main()
