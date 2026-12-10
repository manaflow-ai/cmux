"""The device glyph build plugin preserves an unchanged Swift output."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
GENERATOR = ROOT / "scripts/cmux-next/gen-device-glyph-swift.py"


class DeviceGlyphGeneratorTest(unittest.TestCase):
    def test_only_changed_swift_is_rewritten(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "kinds.json"
            output = Path(directory) / "generated" / "DeviceGlyphKind.swift"
            command = [sys.executable, str(GENERATOR), str(source), str(output)]

            kinds = {"mac-mini": "macmini", "generic": "desktopcomputer"}
            source.write_text(json.dumps(kinds))
            subprocess.run(command, check=True)
            original = output.read_bytes()
            self.assertIn(b'"mac-mini": "macmini"', original)
            os.utime(output, (1, 1))
            original_mtime = output.stat().st_mtime_ns

            kinds["generic"] = "display"  # This fallback has no generated Swift entry.
            source.write_text(json.dumps(kinds, indent=2))
            subprocess.run(command, check=True)
            self.assertEqual(original, output.read_bytes())
            self.assertEqual(original_mtime, output.stat().st_mtime_ns)

            kinds["mac-mini"] = "macpro.gen3"
            source.write_text(json.dumps(kinds))
            subprocess.run(command, check=True)
            self.assertIn(b'"mac-mini": "macpro.gen3"', output.read_bytes())
            self.assertNotEqual(original_mtime, output.stat().st_mtime_ns)


if __name__ == "__main__":
    unittest.main()
