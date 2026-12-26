#!/usr/bin/env python3
"""Offline NIGHTLY recovery across the lease, conditional upload, public feed and Apple.

Run with python3 tests/test_nightly_publication_recovery.py. The R2 and public
views deliberately advance separately. All credentials and native tools are fake.
"""
from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "scripts/ci"))
import nightly_next_live_feed_check as readback  # noqa: E402
import r2_cas  # noqa: E402
from test_nightly_next_recovery import manifest_fixture  # noqa: E402
from test_publish_nightly_next_r2 import feed, r2 as publisher  # noqa: E402
from test_r2_cas import ENV, FakeR2  # noqa: E402

PREFIX = "nightly-next/next/"
KEY = PREFIX + "appcast-arm64.xml"
LEASE = PREFIX + "lease.json"
BASE = "https://feed.invalid/"
SOURCE = "b" * 40


def appcast(build, source):
    return feed((build, f"{BASE}{build}.dmg", 10), source={build: source}).encode()


class PublicationRecovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.store = FakeR2()
        self.before = self.root / "before.xml"
        self.before.write_bytes(appcast(100, "a" * 40))
        self.store.objects[KEY] = (self.before.read_bytes(), '"baseline"', self.store.now)
        self.candidate = self.root / "appcast-arm64.xml"
        self.output = self.root / "output"
        self.start(patch.dict(os.environ, {
            **ENV, "NIGHTLY_NEXT_R2_PREFIX": PREFIX, "NIGHTLY_NEXT_R2_BUCKET": ENV["R2_BUCKET"],
            "NIGHTLY_NEXT_FEED_BASE": BASE,
        }, clear=True))
        self.start(patch.object(r2_cas.r2, "_open_signed_request", self.store.open))
        self.start(patch.object(publisher, "_uploader_module", return_value=r2_cas.r2))
        self.start(patch.object(publisher, "source_order", return_value=True))
        self.start(patch("socket.socket.connect", side_effect=AssertionError("unexpected network access")))

    def start(self, patcher):
        patcher.start()
        self.addCleanup(patcher.stop)

    def publish(self, on_put):
        # Run the actual upload-r2-object.py CLI in process so the lease and
        # feed requests share one conditional store. Reject other subprocesses.
        def run(args, **kwargs):
            if args[1] == str(publisher.GUARD):
                return real_run(args, **kwargs)
            self.assertEqual(args[1], str(publisher.UPLOADER))
            with patch.object(sys, "argv", args[1:]):
                return subprocess.CompletedProcess(args, r2_cas.r2.main())

        def request(req, *, timeout):
            if req.get_method() == "PUT" and req.full_url.endswith("/" + KEY):
                # The uploader streams chunks. FakeR2 expects complete bytes.
                if not isinstance(req.data, bytes):
                    req.data = b"".join(req.data)
                return on_put(req)
            return self.store.open(req, timeout=timeout)

        self.output.write_text("")
        self.candidate.write_bytes(appcast(200, SOURCE))
        real_run = subprocess.run
        with patch.object(publisher.subprocess, "run", run), patch.object(r2_cas.r2, "_open_signed_request", request):
            return publisher.main(["write-feed", "--feed", str(self.candidate), "--source-sha", SOURCE,
                                   "--no-pack-pins", "--github-output", str(self.output)])

    def test_old_writer_loses_a_prepared_put_after_takeover_and_feed_advance(self):
        self.assertTrue(r2_cas.lock(LEASE, "old", ttl=30, wait=0, token="old-token"))
        winner = appcast(300, "c" * 40)

        def takeover(req):
            # The old owner already read the feed ETag. The lease and feed
            # have independent keys: only an intervening feed write fences this PUT.
            self.store.now += 31
            self.assertTrue(r2_cas.lock(LEASE, "new", ttl=30, wait=0))
            with patch.object(r2_cas.r2, "_open_signed_request", self.store.open):
                self.assertTrue(r2_cas.put(KEY, winner, etag='"baseline"', cache_control="no-store",
                                           content_type="application/xml"))
            return self.store.open(req, timeout=1)

        self.assertEqual(self.publish(takeover), 0)
        self.assertFalse(r2_cas.renew(LEASE, "old", "old-token"))
        self.assertFalse(r2_cas.unlock(LEASE, "old"))
        self.assertTrue(r2_cas.holds(LEASE, "new"))
        self.assertEqual(self.store.objects[KEY][0], winner)
        self.assertIn("publication_refused=true", self.output.read_text())
        self.assertNotIn("feed_current=true", self.output.read_text())

    def test_lost_put_response_reuses_exact_bytes_but_readback_must_still_pass(self):
        def lose_reply(req):
            self.store.open(req, timeout=1).close()
            raise TimeoutError("lost response after commit")

        self.assertEqual(self.publish(lose_reply), 1)
        self.assertEqual(self.output.read_text(), "")
        committed = self.store.objects[KEY][0]
        self.assertEqual(self.publish(lambda _: self.fail("duplicate feed PUT")), 0)
        self.assertEqual(self.candidate.read_bytes(), committed)
        self.assertEqual(set(self.output.read_text().splitlines()), {"feed_current=true", "feed_written=false"})

        for visible, size, expected in [(self.before.read_bytes(), 10, 1), (committed, 9, 1), (committed, 10, 0)]:
            with self.subTest(size=size, build=publisher.newest_build(visible)), \
                    contextlib.redirect_stdout(io.StringIO()) as log, \
                    patch.object(readback, "fetch", return_value=visible.decode()), \
                    patch.object(readback, "probe", return_value=(200, size)) as probe:
                self.assertEqual(readback.main(["--feed-url", BASE + self.candidate.name, "--build", "200",
                                                "--before", str(self.before), "--attempts", "1"]), expected, log.getvalue())
                if visible == committed:
                    probe.assert_called_once_with(BASE + "200.dmg")


class NotaryRecovery(unittest.TestCase):
    """Continue the same signed bytes and Apple ID across fresh invocations."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        manifest = json.loads(manifest_fixture(self.root).read_text())
        self.app = self.root / manifest["app_path"]
        (self.app / "Contents").mkdir(parents=True)
        self.dmg = self.root / manifest["dmg_path"]
        self.immutable = self.root / Path(manifest["immutable_path"]).name
        self.state = self.root / manifest["state_path"]
        self.state.write_text(f"submission_id={manifest['submission_id']}\ndmg_sha256={manifest['dmg_sha256']}\n"
                              "submit_exit=1\nwait_timed_out=true\n")
        self.calls = self.root / "calls"
        self.output = self.root / "output"
        self.tool = self.root / "native-fixture"
        self.tool.write_text("""#!/bin/bash
set -eu
echo "$1 $2 ${3:-}" >> calls
case "$1 $2" in
  'notarytool info')
    if [ "$REPLY" = timeout ]; then echo 'connection timed out' >&2; exit 1; fi
    printf '{"id":"%s","status":"%s"}\\n' "${RESPONSE_ID:-$3}" "$REPLY" ;;
  'notarytool log') echo '{}' ;;
  'stapler staple'|'stapler validate') ;;
  'attach '*) mkdir -m 755 "${!#}/cmux NEXT.app" ;;
  'detach '*) rmdir "$2/cmux NEXT.app" ;;
  '-a -vv') echo 'source=Notarized Developer ID' ;;
  *) exit 99 ;;
esac
""")
        self.tool.chmod(0o755)

    def resume(self, reply, *, response_id=""):
        self.output.write_text("")
        env = {
            "PATH": os.defpath, "HOME": str(self.root), "TMPDIR": str(self.root),
            "ASC_API_KEY_ID": "fixture", "ASC_API_ISSUER_ID": "fixture", "ASC_API_KEY_P8_BASE64": "Zml4dHVyZQ==",
            "CMUX_CHANNEL": "next", "CMUX_NOTARY_CONTINUE_STATE": str(self.state),
            "CMUX_STAPLE_APP_IN_DMG": "false", "CMUX_STAPLE_ATTEMPTS": "1",
            "CMUX_XCRUN_TOOL": str(self.tool), "CMUX_HDIUTIL_TOOL": str(self.tool), "CMUX_SPCTL_TOOL": str(self.tool),
            "CMUX_SIGNING_KEYCHAIN_TOOL": "/usr/bin/true", "CMUX_SMOKE_TOOL": "/usr/bin/true",
            "CMUX_VERIFY_METADATA_TOOL": "/usr/bin/true", "CMUX_VERIFY_LICENSES_TOOL": "/usr/bin/true",
            "CMUX_CREATE_DMG_TOOL": "/usr/bin/false", "CMUX_CODESIGN_TOOL": "/usr/bin/false",
            "GITHUB_OUTPUT": str(self.output), "REPLY": reply, "RESPONSE_ID": response_id,
        }
        return subprocess.run(["bash", ROOT / "scripts/ci/notarize-nightly-dmg.sh", self.app, self.dmg, self.immutable],
                              env=env, cwd=self.root, capture_output=True, text=True, timeout=15, stdin=subprocess.DEVNULL)

    def test_transport_timeout_then_acceptance_uses_original_submission(self):
        saved = self.state.read_bytes()
        result = self.resume("timeout")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not read the status", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertEqual(self.state.read_bytes(), saved)
        self.assertFalse(self.immutable.exists())
        self.assertNotIn("stapler", self.calls.read_text())

        result = self.resume("Accepted")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("notary_status=Accepted", self.output.read_text())
        self.assertEqual(self.immutable.read_bytes(), b"signed dmg")
        self.assertIn(f"stapler staple {self.dmg}", self.calls.read_text())
        calls = self.calls.read_text().splitlines()
        self.assertEqual([c for c in calls if c.startswith("notarytool info")], ["notarytool info fixture-id"] * 2)
        self.assertNotIn("notarytool submit", self.calls.read_text())

    def test_accepted_for_another_submission_is_not_a_verdict(self):
        result = self.resume("Accepted", response_id="another-id")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Could not read the status", result.stderr)
        self.assertEqual(self.output.read_text(), "")
        self.assertFalse(self.immutable.exists())
        self.assertNotIn("stapler", self.calls.read_text())
        self.assertNotIn("notarytool submit", self.calls.read_text())

    def test_terminal_rejection_is_a_verdict_and_never_staples(self):
        result = self.resume("Invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.output.read_text().splitlines(), ["notary_status=Invalid"])
        self.assertFalse(self.immutable.exists())
        self.assertNotIn("stapler", self.calls.read_text())
        self.assertNotIn("notarytool submit", self.calls.read_text())


if __name__ == "__main__":
    unittest.main()
