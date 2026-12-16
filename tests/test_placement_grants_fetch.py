"""The placement grants step follows redirects and fails closed on a body that is not the file.

Run 49857419664 (a dispatch run, no BASE_REF): curl without -L saved GitHub's 307 "Temporary Redirect" body as
mac_grants.py, python died with a SyntaxError and the placement job went red; the GUI job then fell through to mac-std.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

STEP = Path(__file__).resolve().parents[1] / "scripts/ci/cmux-next-steps/macos-placement-scheduler-grants-for-named-mac-jobs.sh"

# A curl that serves a redirect body unless it was told -L, and records the URL it was asked for.
FAKE_CURL = """#!/bin/sh
follow=0; out=; url=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift ;;
    -*L*) follow=1 ;;
    http*) url=$1 ;;
  esac
  shift
done
echo "$url" >> "$FAKE_LOG"
case "$url" in
  *//scripts*) printf '<a href="/x">Temporary Redirect</a>.\\n' > "$out"; exit 0 ;;
esac
if [ "$follow" = 0 ] || [ "$FAKE_BODY" = garbage ]; then printf '<a href="/x">Temporary Redirect</a>.\\n' > "$out"; exit 0; fi
case "$out" in
  *.json) printf '{}' > "$out" ;;
  *) printf 'print("grants ran")\\n' > "$out" ;;
esac
"""


def run_step(base_ref: str, body: str = "good") -> tuple[subprocess.CompletedProcess, str]:
    with tempfile.TemporaryDirectory() as tmp:
        bin_dir = Path(tmp, "bin")
        bin_dir.mkdir()
        curl = bin_dir / "curl"
        curl.write_text(FAKE_CURL)
        curl.chmod(0o755)
        log = Path(tmp, "urls")
        env = dict(
            os.environ,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            RUNNER_TEMP=tmp,
            GITHUB_REPOSITORY="manaflow-ai/cmux",
            GITHUB_SHA="abc123",
            BASE_REF=base_ref,
            FAKE_LOG=str(log),
            FAKE_BODY=body,
        )
        done = subprocess.run(["bash", "-e", str(STEP)], env=env, capture_output=True, text=True, cwd=tmp)
        return done, log.read_text() if log.exists() else ""


class PlacementGrantsFetch(unittest.TestCase):
    def test_dispatch_run_names_its_sha_and_follows_redirects(self) -> None:
        done, urls = run_step("")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertNotIn("//scripts", urls)
        self.assertIn("/abc123/scripts/ci/mac_grants.py", urls)
        self.assertIn("grants ran", done.stdout)

    def test_a_redirect_body_fails_closed_with_a_named_error(self) -> None:
        done, _ = run_step("main", body="garbage")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("placement-grants-fetch", done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
