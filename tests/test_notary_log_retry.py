#!/usr/bin/env python3
"""notary_log_retry fetches a submission's notarytool log again when the download fails.

Nightly-next run 47269332043 (2026-12-04) lost its live code variant after Apple accepted the DMG: the one
`notarytool log` call that reads the ticket for the Screen Sharing helper timed out downloading the log from
Apple's S3 (NSURLErrorDomain -1001). scripts/ci/lib/notary-wait-recover.sh's notary_log_retry retries it a
bounded number of times; these drive it with a fake xcrun.
"""

import os
import shlex
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
LIB = ROOT / "scripts/ci/lib/notary-wait-recover.sh"
SUBMISSION = "7323bf00-8bd0-44f7-a533-6f32172b252c"
TIMEOUT = 'Error: HTTPError(statusCode: nil, error: Error Domain=NSURLErrorDomain Code=-1001 "The request timed out.")\n'
LOG = '{"status":"Accepted","ticketContents":[]}'


def run(answers: list[tuple[int, str, str]], attempts: int | None = None):
    temp = Path(tempfile.mkdtemp())
    out = temp / "dmg-ticket.json"
    calls = temp / "calls"
    script = ["#!/usr/bin/env bash", f'echo "$*" >> "{calls}"', f'n=$(wc -l < "{calls}" | tr -d " ")']
    for index, (code, stdout, stderr) in enumerate(answers, start=1):
        script.append(
            f'if [ "$n" = {index} ]; then printf %s {shlex.quote(stdout)}; '
            f'printf %s {shlex.quote(stderr)} >&2; exit {code}; fi'
        )
    script.append("exit 9")
    xcrun = temp / "xcrun"
    xcrun.write_text("\n".join(script) + "\n")
    xcrun.chmod(0o755)
    extra = f"NOTARY_LOG_ATTEMPTS={attempts}" if attempts else ""
    # The caller's form: a bare `[ -s ] || notary_log_retry` under set -e must stop the script when every try fails.
    body = textwrap.dedent(f"""
        set -euo pipefail
        XCRUN_TOOL={xcrun}
        NOTARY_AUTH_ARGS=(--key k --key-id i --issuer s)
        NOTARY_LOG_RETRY_SLEEP_SECONDS=0
        {extra}
        source {LIB}
        [ -s {out} ] || notary_log_retry {SUBMISSION} {out}
        echo reached
    """)
    result = subprocess.run(["bash", "-c", body], capture_output=True, text=True, env=dict(os.environ), stdin=subprocess.DEVNULL)
    text = out.read_text() if out.exists() else None
    lines = calls.read_text().splitlines() if calls.exists() else []
    return result, text, lines, temp


class NotaryLogRetryTests(unittest.TestCase):
    def test_first_try_succeeds(self):
        result, text, calls, _ = run([(0, LOG, "")])
        self.assertIn("reached", result.stdout, result.stderr)
        self.assertEqual(text, LOG)
        self.assertEqual(len(calls), 1)
        self.assertTrue(calls[0].startswith(f"notarytool log {SUBMISSION} --key k"))

    def test_a_download_timeout_is_retried(self):
        result, text, calls, temp = run([(1, "", TIMEOUT), (1, "", TIMEOUT), (0, LOG, "")])
        self.assertIn("reached", result.stdout, result.stderr)
        self.assertEqual(text, LOG)
        self.assertEqual(len(calls), 3)
        self.assertFalse((temp / "dmg-ticket.json.partial").exists())

    def test_gives_up_after_the_bound_and_fails_the_script(self):
        result, text, calls, temp = run([(1, "", TIMEOUT)] * 6, attempts=3)
        self.assertNotIn("reached", result.stdout)
        self.assertNotEqual(result.returncode, 0)
        self.assertIsNone(text)
        self.assertEqual(len(calls), 3)
        self.assertFalse((temp / "dmg-ticket.json.partial").exists())

    def test_an_empty_success_is_retried(self):
        result, text, calls, _ = run([(0, "", ""), (0, LOG, "")])
        self.assertIn("reached", result.stdout, result.stderr)
        self.assertEqual(text, LOG)
        self.assertEqual(len(calls), 2)


if __name__ == "__main__":
    unittest.main()
