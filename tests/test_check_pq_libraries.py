#!/usr/bin/env python3
"""scripts/ci/check_pq_libraries.py: pinned PQ libraries stay above their floors in every lockfile,
version comparisons pad short tuples, --online fails closed if every registry lookup fails, rustls across
workspaces enables aws-lc-rs + prefer-post-quantum, and iroh/noq do not regress to classical ring."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/check_pq_libraries.py"
spec = importlib.util.spec_from_file_location("check_pq_libraries", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PqLibrariesTest(unittest.TestCase):
    def test_version_tuple_pads_short_versions(self) -> None:
        self.assertEqual(check.version_tuple("1.18"), (1, 18, 0))
        self.assertEqual(check.version_tuple("1.18.0"), (1, 18, 0))
        self.assertFalse(check.version_tuple("1.18") < check.version_tuple("1.18.0"))
        self.assertEqual(check.version_tuple("4"), (4, 0, 0))

    def test_each_cargo_lock_is_checked_independently(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "cmux-tui/crates/cmux-app-ffi").mkdir(parents=True)
            (root / "Packages/macOS/CmuxNext").mkdir(parents=True)
            (root / "cmux-tui/Cargo.toml").write_text("")
            # cmux-tui pins aws-lc-rs and rustls above floor, but cmux-app-ffi dropped aws-lc-rs.
            (root / "cmux-tui/Cargo.lock").write_text(
                '[[package]]\nname = "aws-lc-rs"\nversion = "1.18.0"\n'
                '[[package]]\nname = "rustls"\nversion = "0.23.27"\n'
            )
            (root / "cmux-tui/crates/cmux-app-ffi/Cargo.lock").write_text(
                '[[package]]\nname = "serde"\nversion = "1.0.0"\n'
            )
            buf = io.StringIO()
            with mock.patch.object(check, "ROOT", root), contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
                rc = check.main([])
            self.assertEqual(rc, 1, "dropping aws-lc-rs from cmux-app-ffi/Cargo.lock must fail")
            self.assertIn("cmux-app-ffi", buf.getvalue())

    def test_online_fails_closed_when_registries_do_not_answer(self) -> None:
        buf = io.StringIO()
        with mock.patch.object(check, "latest", return_value=None), contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
            rc = check.main(["--online"])
        self.assertEqual(rc, 1, "--online must fail closed if no registry answered")
        self.assertIn("did not answer", buf.getvalue())

    def test_crates_lookup_uses_deadline_http_not_bare_urlopen(self) -> None:
        payload = (
            b'{"versions": ['
            b'{"num": "1.18.0", "created_at": "2026-01-01T00:00:00Z", "yanked": false},'
            b'{"num": "1.19.0", "created_at": "2026-02-01T00:00:00Z", "yanked": false},'
            b'{"num": "1.20.0-alpha.1", "created_at": "2026-03-01T00:00:00Z", "yanked": false},'
            b'{"num": "1.20.0", "created_at": "2026-03-05T00:00:00Z", "yanked": true}'
            b']}'
        )
        calls = []

        def fake_request(req, seconds=None, **kwargs):
            calls.append((req.full_url, seconds, kwargs))
            return 200, payload, {}

        def forbid_urlopen(*_args, **_kwargs):
            raise AssertionError("scripts/ci/check_pq_libraries.py must use deadline_http.request(), not bare urlopen")

        self.assertTrue(hasattr(check, "deadline_http"), "check_pq_libraries must import deadline_http")
        with mock.patch.object(check.deadline_http, "request", side_effect=fake_request), \
                mock.patch.object(check.urllib.request, "urlopen", side_effect=forbid_urlopen):
            got = check.latest("crates", "aws-lc-rs", "1.18.0")
        self.assertEqual(got, ("1.19.0", check.dt.date(2026, 2, 1)))
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0][0], "https://crates.io/api/v1/crates/aws-lc-rs/versions")
        self.assertEqual(calls[0][1], 30)

        with mock.patch.object(check.deadline_http, "request", return_value=(503, b"unavailable", {})):
            self.assertIsNone(check.latest("crates", "aws-lc-rs", "1.18.0"))

    def test_the_tree_passes_offline(self) -> None:
        result = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(
            "classical-only until it moves to the aws-lc-rs provider",
            result.stdout + result.stderr,
        )

    def test_detects_iroh_tls_ring_and_missing_prefer_post_quantum(self) -> None:
        self.assertTrue(hasattr(check, "manifest_tls_problems"), "check_pq_libraries must audit manifests")
        bad_iroh = (
            'rustls = { version = "0.23", features = ["aws_lc_rs", "prefer-post-quantum"] }\n'
            'iroh = { version = "1.0.3", features = ["tls-ring", "platform-verifier"] }\n'
        )
        self.assertTrue(check.manifest_tls_problems("cmux-tui/Cargo.toml", bad_iroh))
        missing_pq = 'rustls = { version = "0.23", features = ["aws_lc_rs", "std"] }\n'
        self.assertTrue(check.manifest_tls_problems("cmux-tui/Cargo.toml", missing_pq))
        good = (
            'rustls = { version = "0.23", features = ["aws_lc_rs", "prefer-post-quantum", "std"] }\n'
            'iroh = { version = "1.0.3", features = ["tls-aws-lc-rs", "platform-verifier"] }\n'
        )
        self.assertEqual(check.manifest_tls_problems("cmux-tui/Cargo.toml", good), [])


if __name__ == "__main__":
    unittest.main()
