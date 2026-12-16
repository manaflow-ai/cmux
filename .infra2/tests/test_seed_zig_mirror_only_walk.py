#!/usr/bin/env python3
"""Mirror-only seeding uses the pinned lock, without traversing source manifests."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SEED = Path(__file__).resolve().parents[1] / "scripts/ci/seed-zig-package-archives.sh"


class MirrorOnlyWalkTests(unittest.TestCase):
    def test_warm_seed_walks_sources_only_in_upstream_mode(self):
        for mode, walks in (("1", 0), (None, 0), ("0", 1)):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                source = root / "ghostty"
                nested = source / "nested"
                nested.mkdir(parents=True)
                (nested / "build.zig.zon").write_text(
                    '.{ .dependencies = .{ .one = .{ .url = "https://example.invalid/one.tar.gz", '
                    '.hash = "N-resident" } } }\n', encoding="utf-8"
                )
                cache = root / "zig cache"
                (cache / "p/N-resident").mkdir(parents=True)
                lock = root / "zig-packages.lock"
                lock.write_text(
                    "mirror https://example.invalid/mirror/\n"
                    f"N-resident {'a' * 64} ghostty https://example.invalid/one.tar.gz -\n",
                    encoding="utf-8",
                )

                # Count real find calls, and make unexpected downloads observable.
                bin_dir = root / "bin"
                bin_dir.mkdir()
                real_find = shutil.which("find")
                self.assertIsNotNone(real_find)
                for name, body in (
                    ("find", 'printf "%s\\n" "$1" >> "$FIND_TRACE"\nexec "$REAL_FIND" "$@"\n'),
                    ("curl", 'printf "%s\\n" "$*" >> "$CURL_TRACE"\nexit 99\n'),
                ):
                    program = bin_dir / name
                    program.write_text("#!/bin/bash\n" + body, encoding="utf-8")
                    program.chmod(0o755)
                find_trace = root / "find.trace"
                curl_trace = root / "curl.trace"
                env = dict(
                    os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                    REAL_FIND=real_find, FIND_TRACE=str(find_trace), CURL_TRACE=str(curl_trace),
                    CI="true", CMUX_ZIG_LOCK=str(lock), CMUX_ZIG_LOCK_TAG="ghostty",
                    CMUX_ZIG_SEED_PARALLEL="1", CMUX_ZIG_SEED_TIMEOUT="30",
                    CMUX_ZIG_SEED_DEPTH="1",
                )
                env.pop("CMUX_ZIG_MIRROR_ONLY", None)
                if mode is not None:
                    env["CMUX_ZIG_MIRROR_ONLY"] = mode

                result = subprocess.run(
                    ["bash", str(SEED), str(cache), str(source)],
                    env=env, capture_output=True, text=True, timeout=15,
                )
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("0 of 0 Zig package archives from the mirror (1 of 1 tagged ghostty already here)", result.stdout)
                self.assertFalse(curl_trace.exists(), "warm seeding must make no downloads")
                calls = find_trace.read_text().splitlines() if find_trace.exists() else []
                self.assertEqual(calls, [str(source)] * walks)
                if mode == "0":
                    self.assertIn("0 of 0 Zig package archives with curl (1 of 1 already here)", result.stdout)
                else:
                    self.assertIn("Mirror only", result.stdout)


if __name__ == "__main__":
    unittest.main()
