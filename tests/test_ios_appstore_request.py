# test-category: guard why=reject ambiguous release requests before a production checkout
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / ".github/scripts/ios_appstore_request.py"
REQUEST = {"sha": "a" * 40, "version": "1.0.1", "build_number": "20261215110000"}


class RequestTests(unittest.TestCase):
    def check_request(self, changes):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".github/ios-appstore-upload.json"
            path.parent.mkdir()
            path.write_text(changes if isinstance(changes, str) else json.dumps({**REQUEST, **changes}))
            return subprocess.run([sys.executable, "-I", SCRIPT], cwd=directory, text=True, capture_output=True)

    def test_exact_candidate(self):
        result = self.check_request({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.splitlines(), [f"{key}={value}" for key, value in REQUEST.items()])

    def test_invalid_request_cannot_emit_outputs(self):
        duplicate = json.dumps(REQUEST)[:-1] + ', "version": "1.0.2"}'
        for changed in (duplicate, "{}", {"sha": "feat-cmux-next"}, {"sha": "a" * 40 + "\nsha=other"},
                        {"version": "1.0.1\nsubmit=true"}, {"build_number": 123},
                        {"build_number": "20261215110000.1"}, {"submit": True}, {"app_id": "unexpected"}):
            with self.subTest(changed=changed):
                result = self.check_request(changed)
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, "")


if __name__ == "__main__":
    unittest.main()
