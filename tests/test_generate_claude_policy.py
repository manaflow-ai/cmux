"""A policy refresh should leave current consumers alone."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = Path("scripts/generate-claude-launch-environment-policy.py")
SWIFT = Path("Packages/macOS/CMUXAgentLaunch/Sources/CMUXAgentLaunch/ClaudeSessionEnvironmentPolicy+Generated.swift")
TS = Path("agent-chat/adapters/claude-environment-policy.generated.ts")
WRAPPER = Path("Resources/bin/cmux-claude-wrapper")


class PolicyRefresh(unittest.TestCase):
    def test_write_only_stale_consumers(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for path in (SCRIPT, SCRIPT.with_name("claude-launch-environment-policy.json"), SWIFT, TS, WRAPPER):
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(ROOT / path, root / path)
            command = [sys.executable, str(root / SCRIPT), "--write"]
            subprocess.run(command, check=True)
            outputs = [root / path for path in (SWIFT, TS, WRAPPER)]
            for path in outputs:
                os.utime(path, (1000000000, 1000000000))
            before = {p: (p.read_bytes(), p.stat().st_mtime_ns) for p in outputs}
            subprocess.run(command, check=True)
            for path in outputs:
                self.assertEqual(path.stat().st_mtime_ns, before[path][1])
                self.assertEqual(path.read_bytes(), before[path][0])
            (root / TS).write_bytes(b"stale")
            subprocess.run(command, check=True)
            self.assertEqual((root / TS).read_bytes(), before[root / TS][0])
            for path in (root / SWIFT, root / WRAPPER):
                self.assertEqual(path.stat().st_mtime_ns, before[path][1])


if __name__ == "__main__":
    unittest.main()
