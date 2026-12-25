import contextlib
import io
from pathlib import Path
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))
import public_release_tag  # noqa: E402


class PublicReleaseTagApiTests(unittest.TestCase):
    def test_gh_api_reports_http_status_and_body(self):
        result = mock.Mock(returncode=1, stdout=b'{"message":"Not Found"}', stderr=b"gh: Not Found (HTTP 404)\\n")
        with mock.patch.object(public_release_tag.subprocess, "run", return_value=result):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                with self.assertRaises(subprocess.CalledProcessError):
                    public_release_tag._gh_api(
                        ["--method", "GET", "repos/manaflow-ai/cmux/releases/485186225"],
                        env={},
                    )
        output = stderr.getvalue()
        self.assertIn("status=404", output)
        self.assertIn('{"message":"Not Found"}', output)
        self.assertIn("releases/485186225", output)

    def test_draft_release_failure_adds_context(self):
        error = subprocess.CalledProcessError(
            1,
            ["gh", "api"],
            output=b'{"message":"Not Found"}',
            stderr=b"gh: Not Found (HTTP 404)\\n",
        )
        with mock.patch.object(public_release_tag, "_gh_api", side_effect=error):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                with self.assertRaises(subprocess.CalledProcessError):
                    public_release_tag._verify_draft_release(
                        485186225,
                        "v2.0.0",
                        "0" * 40,
                        public_release_tag.get,
                    )
        self.assertIn("draft release GET failed for releases/485186225", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
