#!/usr/bin/env python3
"""scripts/ci/publish-nightly-next-r2.py: the cmux NEXT feed's R2 critical path.

The enclosure rewrite touches only the names asked for (or, with --if-public, only
what the public base serves at the enclosure's length), and the feed write is a
compare-and-swap that never moves the feed to an older build.
"""
from __future__ import annotations

import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
import xml.etree.ElementTree as ET

import yaml
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "publish-nightly-next-r2.py"
spec = importlib.util.spec_from_file_location("publish_nightly_next_r2", SCRIPT)
r2 = importlib.util.module_from_spec(spec)
spec.loader.exec_module(r2)

GH = r2.GITHUB_PREFIX
BASE = "https://files-next.cmux.com/nightly-next/next"
ENV = {
    "NIGHTLY_NEXT_FEED_BASE": BASE,
    "NIGHTLY_NEXT_R2_BUCKET": "cmux-nightly-next",
    "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/next/",
    "R2_ENDPOINT": "https://account.r2.cloudflarestorage.com",
}


def feed(*items: tuple, channel: dict | None = None, source: dict | None = None) -> str:
    channel = channel or {}
    source = source or {}
    body = "".join(
        f'<item><sparkle:version>{build}</sparkle:version>'
        + (f"<sparkle:channel>{channel[build]}</sparkle:channel>" if build in channel else "")
        + (f"<cmux:sourceCommit>{source[build]}</cmux:sourceCommit>" if build in source else "")
        + f'<enclosure url="{url}" length="{length}" sparkle:edSignature="sig"/></item>' for build, url, length in items)
    namespace = ' xmlns:cmux="https://cmux.com/xml-namespaces/cmux"' if source else ""
    return ('<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"'
            f'{namespace}>'
            f"<channel>{body}</channel></rss>")


class SignatureTests(unittest.TestCase):
    """The DMG's EdDSA signature, written beside it so an app can check a build the feed dropped."""

    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_SPARKLE_PQ_")}
        patcher = mock.patch.dict(os.environ, clean_env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write(self, name: str, text: str) -> Path:
        path = Path(self.dir.name) / name
        path.write_text(text, encoding="utf-8")
        return path

    def test_the_named_dmg_signature_and_length_are_written(self) -> None:
        dmg = "cmux-nightly-next-macos-arm64-200.dmg"
        arm = self.write("appcast-arm64.xml", feed((200, GH + dmg, 5), (100, GH + "cmux-nightly-next-macos-arm64-100.dmg", 4)))
        legacy = self.write("appcast.xml", feed((200, GH + dmg, 5)))
        out = Path(self.dir.name) / f"{dmg}.signature.json"
        self.assertEqual(r2.signature([arm, legacy, Path(self.dir.name) / "missing.xml"], dmg, out), 0)
        self.assertEqual(json.loads(out.read_text()), {"name": dmg, "edSignature": "sig", "length": 5})

    def test_feeds_that_disagree_or_lack_the_dmg_or_its_signature_fail(self) -> None:
        dmg = "cmux-nightly-next-macos-arm64-200.dmg"
        out = Path(self.dir.name) / "out.json"
        a = self.write("a.xml", feed((200, GH + dmg, 5)))
        b = self.write("b.xml", feed((200, GH + dmg, 6)))
        self.assertEqual(r2.signature([a, b], dmg, out), 1)
        self.assertEqual(r2.signature([a], "cmux-nightly-next-macos-arm64-300.dmg", out), 1)
        unsigned = self.write("c.xml", feed((200, GH + dmg, 5)).replace(' sparkle:edSignature="sig"', ""))
        self.assertEqual(r2.signature([unsigned], dmg, out), 1)
        self.assertFalse(out.exists())

    def test_archive_adds_sha256_and_signed_at_and_rejects_mismatch_or_partial_pq(self) -> None:
        dmg = "cmux-nightly-next-macos-arm64-200.dmg"
        payload = b"cmux archive bytes for sha256 check"
        archive = Path(self.dir.name) / dmg
        archive.write_bytes(payload)
        f = self.write("appcast-arm64.xml", feed((200, GH + dmg, len(payload))))
        out = Path(self.dir.name) / f"{dmg}.signature.json"
        self.assertEqual(r2.signature([f], dmg, out, archive=archive, signed_at=1_796_500_000), 0)
        data = json.loads(out.read_text(encoding="utf-8"))
        self.assertEqual(data["sha256"], hashlib.sha256(payload).hexdigest())
        self.assertEqual(data["signedAt"], 1_796_500_000)
        self.assertNotIn("pqSignature", data)

        # Archive length mismatch, invalid name, malformed inline PEM (no secret leak), and partial PQ options fail closed.
        archive.write_bytes(payload + b"tampered")
        self.assertEqual(r2.signature([f], dmg, out, archive=archive, signed_at=1_796_500_000), 1)
        archive.write_bytes(payload)
        self.assertEqual(r2.signature([f], "../evil.dmg", out, archive=archive, signed_at=1_796_500_000), 1)
        self.assertEqual(r2.signature([f], dmg, out, archive=archive, pq_key_id="k1"), 1)
        self.assertEqual(r2.signature([f], dmg, out, archive=archive, pq_key_pem="  ", pq_key_id="k1"), 1)
        self.assertEqual(r2.signature([f], dmg, out, pq_key_pem="-----BEGIN PRIVATE KEY-----\n", pq_key_id="k1"), 1)
        with self.assertRaises(RuntimeError) as ctx:
            r2.sign_mldsa87(b"msg", "SUPER_SECRET_INLINE_KEY_LEAK_TEST\nLINE2")
        self.assertNotIn("SUPER_SECRET_INLINE_KEY_LEAK_TEST", str(ctx.exception))

    def test_mldsa87_hybrid_signing_roundtrip_when_openssl_supports_mldsa87(self) -> None:
        import base64
        import shutil
        openssl = None
        for cand in (os.environ.get("CMUX_OPENSSL_BIN", "").strip(),
                     "/opt/homebrew/opt/openssl@4/bin/openssl",
                     "/opt/homebrew/opt/openssl@3/bin/openssl",
                     shutil.which("openssl") or ""):
            if cand and os.path.isfile(cand):
                probe = subprocess.run([cand, "list", "-signature-algorithms"], capture_output=True, text=True)
                if probe.returncode == 0 and "ML-DSA-87" in probe.stdout:
                    openssl = cand
                    break
        if openssl is None:
            self.skipTest("OpenSSL with ML-DSA-87 not installed")
        root = Path(self.dir.name)
        priv, pub = root / "mldsa87.priv.pem", root / "mldsa87.pub.pem"
        subprocess.run([openssl, "genpkey", "-algorithm", "ML-DSA-87", "-out", str(priv)], check=True)
        subprocess.run([openssl, "pkey", "-in", str(priv), "-pubout", "-out", str(pub)], check=True)
        dmg = "cmux-nightly-next-macos-arm64-200.dmg"
        payload = b"cmux nightly-next hybrid ML-DSA-87 archive payload"
        archive = root / dmg
        archive.write_bytes(payload)
        f = self.write("appcast-arm64.xml", feed((200, GH + dmg, len(payload))))
        out = root / f"{dmg}.signature.json"
        for key_arg in (str(priv), priv.read_text(encoding="utf-8")):
            self.assertEqual(
                r2.signature([f], dmg, out, archive=archive, pq_key_pem=key_arg,
                             pq_key_id="sparkle-pq-2026-12", signed_at=1_796_500_123, openssl_bin=openssl),
                0,
            )
            data = json.loads(out.read_text(encoding="utf-8"))
            self.assertEqual(data["pqAlgorithm"], "ML-DSA-87")
            self.assertEqual(data["pqKeyId"], "sparkle-pq-2026-12")
            sig_bytes = base64.b64decode(data["pqSignature"])
            self.assertEqual(len(sig_bytes), 4627)
            msg = r2.canonical_pq_message(dmg, len(payload), data["sha256"], 1_796_500_123, "sig")
            msg_file, sig_file = root / "msg.bin", root / "sig.bin"
            msg_file.write_bytes(msg)
            sig_file.write_bytes(sig_bytes)
            ok = subprocess.run([openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(pub),
                                 "-in", str(msg_file), "-sigfile", str(sig_file)], capture_output=True, text=True)
            self.assertEqual(ok.returncode, 0, ok.stderr)
            msg_file.write_bytes(msg + b"x")
            bad = subprocess.run([openssl, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(pub),
                                  "-in", str(msg_file), "-sigfile", str(sig_file)], capture_output=True, text=True)
            self.assertNotEqual(bad.returncode, 0)


class RewriteTests(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_SPARKLE_PQ_")}
        patcher = mock.patch.dict(os.environ, clean_env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.dict(os.environ, ENV)
        patcher.start()
        self.addCleanup(patcher.stop)

    def write(self, text: str) -> Path:
        path = Path(self.dir.name) / "appcast-arm64.xml"
        path.write_text(text, encoding="utf-8")
        return path

    def test_only_the_named_dmg_moves_to_r2(self) -> None:
        new, old = "cmux-nightly-next-macos-arm64-200.dmg", "cmux-nightly-next-macos-arm64-100.dmg"
        path = self.write(feed((200, GH + new, 5), (100, GH + old, 4)))
        self.assertEqual(r2.rewrite(path, {new}, False), 0)
        text = path.read_text()
        self.assertIn(f'url="{BASE}/{new}"', text)
        self.assertIn(f'url="{GH}{old}"', text)
        self.assertIn('sparkle:edSignature="sig"', text)

    def test_a_missing_name_fails(self) -> None:
        path = self.write(feed((100, GH + "cmux-nightly-next-macos-arm64-100.dmg", 4)))
        self.assertEqual(r2.rewrite(path, {"cmux-nightly-next-macos-arm64-200.dmg"}, False), 1)

    def test_if_public_moves_only_what_r2_serves_at_its_length(self) -> None:
        served = {f"{BASE}/cmux-nightly-next-macos-arm64-200.dmg": 5,
                  f"{BASE}/cmux-nightly-next-macos-arm64-200-100.delta": 999}
        path = self.write(feed((200, GH + "cmux-nightly-next-macos-arm64-200.dmg", 5),
                               (150, GH + "cmux-nightly-next-macos-arm64-200-100.delta", 3),
                               (100, GH + "cmux-nightly-next-macos-arm64-100.dmg", 4)))
        with mock.patch.object(r2, "public_length", side_effect=lambda url, attempts=5: served.get(url)):
            self.assertEqual(r2.rewrite(path, set(), True), 0)
        text = path.read_text()
        self.assertIn(f'url="{BASE}/cmux-nightly-next-macos-arm64-200.dmg"', text)
        # Wrong length on R2, or not on R2: the release URL stays.
        self.assertIn(f'url="{GH}cmux-nightly-next-macos-arm64-200-100.delta"', text)
        self.assertIn(f'url="{GH}cmux-nightly-next-macos-arm64-100.dmg"', text)

    def test_public_checks_overlap_and_only_probe_eligible_unique_urls(self) -> None:
        good = "cmux-nightly-next-macos-arm64-200.dmg"
        wrong = "cmux-nightly-next-macos-arm64-200-100.delta"
        rejected = "cmux-nightly-next-macos-arm64-200-90.delta"
        other = "https://example.invalid/other"
        original = feed((200, GH + good, 5), (199, GH + good, 5),
                        (150, GH + wrong, 3), (90, GH + rejected, 4), (80, other, 1))
        path = self.write(original)
        both = threading.Barrier(2, timeout=5)

        def served(url, attempts=5):
            self.assertEqual(attempts, 1)
            self.assertIn(url, {f"{BASE}/{good}", f"{BASE}/{wrong}"})
            both.wait()
            return 5 if url.endswith(good) else 999

        with mock.patch.object(r2, "public_length", side_effect=served) as probe:
            self.assertEqual(r2.rewrite(path, set(), True, keep=lambda name: name != rejected), 0)
        self.assertCountEqual([call.args[0] for call in probe.call_args_list],
                              [f"{BASE}/{good}", f"{BASE}/{wrong}"])
        self.assertEqual(path.read_text(), original.replace(GH + good, f"{BASE}/{good}"))

    def test_public_rewrite_with_no_eligible_urls_does_no_network_work(self) -> None:
        original = feed((200, GH + "cmux-nightly-next-macos-arm64-200.dmg", 5))
        path = self.write(original)
        with mock.patch.object(r2, "public_length") as probe:
            self.assertEqual(r2.rewrite(path, {"different-name"}, True), 0)
        probe.assert_not_called()
        self.assertEqual(path.read_text(), original)

    def test_other_downloads_are_never_rewritten(self) -> None:
        other = "https://github.com/manaflow-ai/cmux/releases/download/nightly/cmux-nightly-macos-arm64-1.dmg"
        path = self.write(feed((1, other, 1)))
        self.assertEqual(r2.rewrite(path, set(), True), 0)
        self.assertIn(other, path.read_text())


class FeedWriteCase(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_SPARKLE_PQ_")}
        patcher = mock.patch.dict(os.environ, clean_env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        patcher = mock.patch.dict(os.environ, ENV)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.path = Path(self.dir.name) / "appcast-arm64.xml"
        self.path.write_text(feed((200, f"{BASE}/cmux-nightly-next-macos-arm64-200.dmg", 5)), encoding="utf-8")
        self.output = Path(self.dir.name) / "out"
        compiled = mock.patch.object(r2, "compiled_artifact_source", return_value=None)
        compiled.start()
        self.addCleanup(compiled.stop)
        self.calls: list[list[str]] = []
        for name in ("guard_key",):
            p = mock.patch.object(r2, name, lambda key: None)
            p.start()
            self.addCleanup(p.stop)

    def run_with(self, lives: list[bytes | None], codes: list[int], same_build: bool = False,
                 source_sha: str | None = None) -> int:
        lives_iter, codes_iter = iter(lives), iter(codes)

        def fake_run(args, *rest, **kwargs):
            self.calls.append(args)
            return subprocess.CompletedProcess(args, next(codes_iter))

        with mock.patch.object(r2, "read_live", lambda key: next(lives_iter)), \
                mock.patch.object(r2.subprocess, "run", fake_run):
            return r2.write_feed(self.path, str(self.output), same_build, source_sha=source_sha)


class WriteFeedTests(FeedWriteCase):
    def test_changed_snapshot_returns_the_winner_without_uploading(self) -> None:
        original = feed((200, "original", 1), source={200: "a" * 40}).encode()
        winner = feed((200, "winner", 1), source={200: "b" * 40}).encode()
        snapshot = Path(self.dir.name) / "snapshot.xml"
        snapshot.write_bytes(original)
        with mock.patch.object(r2, "read_live", return_value=winner), mock.patch.object(r2.subprocess, "run") as put:
            self.assertEqual(r2.main(["write-feed", "--feed", str(self.path), "--same-build",
                                      "--expected-feed", str(snapshot)]), r2.CONFLICT)
        put.assert_not_called()
        self.assertEqual(snapshot.read_bytes(), winner)

    def test_republish_rebuilds_a_lost_cas_from_the_winners_snapshot(self) -> None:
        root = Path(self.dir.name)
        tools = root / ".publish-tooling/scripts/ci"
        tools.mkdir(parents=True)
        inputs = root / "nightly-deltas"
        inputs.mkdir()
        build = 200
        def fixture(previous: int, url: str, old_url: str) -> str:
            text = feed((300, "newest", 1), (build, old_url, 1), source={300: "a" * 40, build: "b" * 40})
            close = text.rindex("</item>")
            delta = (f'<sparkle:deltas><enclosure url="{url}" sparkle:deltaFrom="{previous}"'
                     ' length="1"/></sparkle:deltas>')
            return text[:close] + delta + text[close:]

        (root / "before").write_text(fixture(198, GH + "unserved.delta", "first-full"))
        (root / "winner").write_text(fixture(199, BASE + "/winner.delta", "winner-full"))
        (inputs / "appcast-arm64.xml").write_text(fixture(100, BASE + "/generated.delta", "candidate-full"))
        (inputs / "generated.delta").touch()
        # Feed reads and object uploads use local files. Run the real shell
        # step, merge, rewrite, prune and write-feed on every attempt.
        curl = root / "curl"
        curl.write_text('#!/bin/sh\nwhile [ "$1" != "-o" ]; do shift; done\ncp before "$2"\n')
        curl.chmod(0o755)
        (tools / "nightly-next-guard.py").touch()
        (tools / "nightly_next_delta_check.py").write_text(
            "import runpy, sys\nfrom pathlib import Path\n"
            "if sys.argv[1] == 'check': sys.exit(0)\n"
            f"runpy.run_path({str(ROOT / 'scripts/ci/nightly_next_delta_check.py')!r}, run_name='__main__')\n")
        (tools / SCRIPT.name).write_text(
            "import hashlib, runpy, subprocess, sys\nfrom pathlib import Path\n"
            f"r2 = runpy.run_path({str(SCRIPT)!r})['main']\ng = r2.__globals__\n"
            "g.update(guard_key=lambda key: None, public_length=lambda *a, **kw: None, upload=lambda files: 0)\n"
            "def read(key): return Path('winner' if Path('put1').exists() else 'before').read_bytes()\n"
            "def put(args):\n"
            "    first = not Path('put1').exists()\n"
            "    assert args[args.index('--replace-sha256')+1] == hashlib.sha256(read(None)).hexdigest()\n"
            "    Path('put1' if first else 'put2').write_bytes(Path(args[args.index('--file')+1]).read_bytes())\n"
            "    return subprocess.CompletedProcess(args, 3 if first else 0)\n"
            "g['read_live'] = read\ng['subprocess'].run = put\nsys.exit(r2(sys.argv[1:]))\n")
        env = {**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
               "CHANNEL_FEED_BASE": BASE, "NIGHTLY_BUILD": str(build), "DELTAS_ONLY_WHILE_NEWEST": ""}
        step = ROOT / "scripts/ci/nightly-steps/republish-deltas-upload-next-appcasts.sh"
        subprocess.run(["bash", str(step)], cwd=root, env=env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
        for attempt in ("put1", "put2"):
            payload = (root / attempt).read_bytes()
            self.assertIn(b'generated.delta', payload)
            self.assertNotIn(b'unserved.delta', payload)
            self.assertEqual(r2.item_source(payload, 300), "a" * 40)
            self.assertEqual(r2.item_source(payload, build), "b" * 40)
        self.assertIn(b'winner.delta', payload)
        self.assertIn(b'winner-full', payload)

    def test_a_newer_live_feed_is_left_alone(self) -> None:
        live = feed((300, "x", 1)).encode()
        self.assertEqual(self.run_with([live], []), 0)
        self.assertEqual(self.calls, [])
        self.assertIn("feed_written=false", self.output.read_text())

    def test_the_same_build_is_not_rewritten_by_the_first_publication(self) -> None:
        live = feed((200, "x", 1)).encode()
        self.assertEqual(self.run_with([live], []), 0)
        self.assertEqual(self.calls, [])

    def test_an_older_live_feed_is_replaced_only_while_it_has_the_bytes_read(self) -> None:
        live = feed((100, "x", 1)).encode()
        self.assertEqual(self.run_with([live], [0]), 0)
        args = self.calls[0]
        self.assertIn("--replace-sha256", args)
        self.assertEqual(args[args.index("--replace-sha256") + 1], hashlib.sha256(live).hexdigest())
        self.assertEqual(args[args.index("--key") + 1], "nightly-next/next/appcast-arm64.xml")
        self.assertIn("feed_written=true", self.output.read_text())

    def test_a_lost_race_reads_again_and_yields_to_a_newer_build(self) -> None:
        older, newer = feed((100, "x", 1)).encode(), feed((300, "x", 1)).encode()
        self.assertEqual(self.run_with([older, newer], [r2.CONFLICT]), 0)
        self.assertEqual(len(self.calls), 1)
        self.assertIn("feed_written=false", self.output.read_text())

    def test_no_live_feed_is_written_once(self) -> None:
        self.assertEqual(self.run_with([None], [0]), 0)
        self.assertIn("--write-once", self.calls[0])

    def test_an_upload_failure_fails(self) -> None:
        self.assertEqual(self.run_with([feed((100, "x", 1)).encode()], [1]), 1)

    def test_an_older_source_cannot_win_with_a_larger_run_build(self) -> None:
        source_a, source_b = "a" * 40, "b" * 40
        self.path.write_text(feed((300, "x", 1), source={300: source_a}), encoding="utf-8")
        live = feed((200, "x", 1), source={200: source_b}).encode()
        with mock.patch.object(r2, "source_order", return_value=False):
            self.assertEqual(self.run_with([live], [], source_sha=source_a), 0)
        self.assertEqual(self.calls, [])
        self.assertIn("feed_written=false", self.output.read_text())
        self.assertIn("publication_refused=true", self.output.read_text())
        # A successful no-op must not authorize the GitHub release, notes or tag.
        env = {**os.environ, "TAG_MOVE_OUTCOME": "success", "CHANNEL_RELEASE_TAG": "nightly-next",
               "NEXT_FEED_CURRENT": "false", "GITHUB_OUTPUT": str(self.output)}
        subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-tag-outcome.sh")],
                       env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertIn("tag_status=unpublished", self.output.read_text())
        self.assertNotIn("tag_status=updated", self.output.read_text())

    def test_a_source_refusal_hands_the_live_source_on_with_no_extra_read(self) -> None:
        # Run 48542727643: the live feed served 7543f5568d, a descendant of the candidate 6062c241e2.
        candidate, live_source = "a" * 40, "b" * 40
        self.path.write_text(feed((300, "x", 1), source={300: candidate}), encoding="utf-8")
        live = feed((200, "x", 1), source={200: live_source}).encode()
        with mock.patch.object(r2, "source_order", side_effect=[False]) as order:
            self.assertEqual(self.run_with([live], [], source_sha=candidate), 0)
        order.assert_called_once_with(live_source, candidate)
        self.assertEqual(self.calls, [])
        out = self.output.read_text()
        self.assertIn("publication_refused=true", out)
        self.assertIn(f"publication_live_source={live_source}", out)

    def test_a_build_number_refusal_hands_the_live_source_on_with_no_read(self) -> None:
        candidate, live_source = "a" * 40, "b" * 40
        live = feed((300, "x", 1), source={300: live_source}).encode()
        with mock.patch.object(r2, "source_order") as order:
            self.assertEqual(self.run_with([live], [], source_sha=candidate), 0)
        order.assert_not_called()
        self.assertEqual(self.calls, [])
        self.assertIn(f"publication_live_source={live_source}", self.output.read_text())
        # A markerless live build has no source to hand on: the upload step keeps that refusal red.
        self.output.write_text("")
        self.assertEqual(self.run_with([feed((300, "x", 1)).encode()], [], source_sha=candidate), 0)
        self.assertNotIn("publication_live_source", self.output.read_text())

    def test_superseded_means_the_same_or_a_newer_live_source(self) -> None:
        candidate, live_source = "a" * 40, "b" * 40
        with mock.patch.object(r2, "source_order") as order:
            self.assertTrue(r2.superseded(candidate.upper(), candidate))
            order.assert_not_called()
        for answer, want in ((True, True), (False, False), (RuntimeError("no compare"), False)):
            with self.subTest(answer=answer), mock.patch.object(r2, "source_order", side_effect=[answer]) as order:
                self.assertIs(r2.superseded(live_source, candidate), want)
                order.assert_called_once_with(candidate, live_source)
        self.assertFalse(r2.superseded(None, candidate))
        with mock.patch.object(r2, "source_order", side_effect=[True, False]), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(r2.main(["superseded", "--live", live_source, "--live", "c" * 40,
                                      "--source-sha", candidate]), 1)
        with mock.patch.object(r2, "source_order", side_effect=[True]), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(r2.main(["superseded", "--live", live_source, "--source-sha", candidate]), 0)

    def run_fail_step(self, refusal: str | None, reason: str) -> subprocess.CompletedProcess:
        env = {k: v for k, v in os.environ.items() if k != "NEXT_FEED_REFUSAL"}
        env.update(NIGHTLY_BUILD="4854272764301", BUILD_SHA="a" * 40, REASON=reason)
        if refusal is not None:
            env["NEXT_FEED_REFUSAL"] = refusal
        return subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/inline-28-fail-when-this-build-s-publica.sh")],
                              env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_superseded_refusal_ends_the_job_with_a_notice_not_red(self) -> None:
        done = self.run_fail_step("superseded", "the R2 feed write refused this build")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertIn("::notice title=Nothing to publish::", done.stdout)
        for refusal, reason in ((None, "the R2 feed write refused this build"),
                                ("superseded", "the final publication gate refused it")):
            with self.subTest(refusal=refusal, reason=reason):
                failed = self.run_fail_step(refusal, reason)
                self.assertEqual(failed.returncode, 1)
                self.assertIn("::error title=Nothing published::", failed.stdout)

    def test_the_upload_step_hands_a_superseded_refusal_to_the_fail_step(self) -> None:
        work = Path(self.dir.name) / "upload"
        (work / "tooling" / "ci").mkdir(parents=True)
        (work / "nightly-out").mkdir()
        for name, lines in (("appcast-arm64.xml", "publication_live_source=" + "b" * 40), ("appcast-x86.xml", "")):
            (work / "nightly-out" / name).write_text(lines)
        (work / "tooling" / "ci" / "nightly-next-guard.py").write_text("")
        (work / "tooling" / "ci" / "publish-nightly-next-r2.py").write_text(
            "import os, sys, pathlib\n"
            "args = sys.argv\n"
            "if args[1] == 'superseded':\n"
            "    pathlib.Path(os.environ['ASKED']).write_text(' '.join(args[2:]))\n"
            "    sys.exit(0 if os.environ['STALE'] == '1' else 1)\n"
            "feed = pathlib.Path(args[args.index('--feed') + 1]).read_text()\n"
            "out = args[args.index('--github-output') + 1]\n"
            "open(out, 'a').write('feed_written=false\\npublication_refused=true\\n' + (feed + '\\n' if feed else ''))\n")

        def upload(feeds: str, stale: str = "1") -> tuple[dict, str, str]:
            output, github_env, asked = work / "out", work / "env", work / "asked"
            output.write_text(""), github_env.write_text(""), asked.write_text("")
            env = {**os.environ, "SOURCE_SHA": "a" * 40, "NIGHTLY_FEEDS": feeds, "PUBLISH_TOOLING": str(work / "tooling"),
                   "GITHUB_OUTPUT": str(output), "GITHUB_ENV": str(github_env), "RELEASE_POKE_URL": "",
                   "ASKED": str(asked), "STALE": stale}
            subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-upload-next-appcasts.sh")], cwd=work,
                           env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            return dict(line.split("=", 1) for line in output.read_text().splitlines()), github_env.read_text(), asked.read_text()

        out, github_env, asked = upload("appcast-arm64.xml")
        self.assertEqual(out, {"feed_written": "false", "feed_current": "false", "publication_refused": "true"})
        self.assertEqual(asked, f"--live {'b' * 40} --source-sha {'a' * 40}")
        self.assertEqual(github_env, "NEXT_FEED_REFUSAL=superseded\n")
        # A diverged or unreadable order keeps the refusal red.
        self.assertEqual(upload("appcast-arm64.xml", stale="0")[1], "")
        # One feed refused with no live source to compare keeps the whole refusal red, with no order read.
        out, github_env, asked = upload("appcast-arm64.xml appcast-x86.xml")
        self.assertEqual((github_env, asked), ("", ""))

    def test_rerun_reuses_an_already_accepted_build_and_source_for_metadata_repair(self) -> None:
        source = "a" * 40
        live = feed((200, "accepted-download", 1), source={200: source}).encode()
        self.assertEqual(self.run_with([live], [], source_sha=source), 0)
        self.assertEqual(self.calls, [])
        self.assertEqual(self.path.read_bytes(), live)
        self.assertIn("feed_written=false", self.output.read_text())
        self.assertIn("feed_current=true", self.output.read_text())
        self.assertNotIn("publication_refused=true", self.output.read_text())
        env = {**os.environ, "TAG_MOVE_OUTCOME": "success", "CHANNEL_RELEASE_TAG": "nightly-next",
               "NEXT_FEED_CURRENT": "true", "GITHUB_OUTPUT": str(self.output), "HEAD_SHA": source,
               "CHANNEL_FEED_BASE": BASE, "GITHUB_STEP_SUMMARY": str(Path(self.dir.name) / "summary")}
        subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-tag-outcome.sh")],
                       env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertIn("tag_status=updated", self.output.read_text())

    def test_failed_handoff_retry_reaches_checked_live_bytes_then_recreates_handoff(self) -> None:
        from test_nightly_next_recovery import run_recheck

        source = "a" * 40
        # Attempt one commits CAS, then the artifact service fails. Nothing
        # reached the GitHub release job; attempt two must recreate its input.
        self.assertEqual(self.run_with([None], [0], source_sha=source), 0)
        accepted = self.path.read_bytes()
        self.calls.clear()
        self.output.write_text("")
        recheck = run_recheck(200, (200,), source="own", attempt=2)
        self.assertEqual(recheck.returncode, 0, recheck.stderr)

        job = yaml.load((ROOT / ".github/workflows/nightly.yml").read_text(), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]["publish-nightly"]
        values = {"needs.decide.outputs.should_publish": "true", "needs.decide.outputs.track": "nightly-next",
                  "steps.recheck.outputs.already_published": recheck.output.get("already_published", ""),
                  "steps.gate.outputs.refused": ""}

        def runs(name):
            condition = next(s for s in job["steps"] if s.get("name") == name)["if"]
            # Shared with nightly-next-one, whose steps also skip once its run left the push slot (LEFT_SLOT).
            condition = condition.replace(" && !env.LEFT_SLOT", "")
            for key, value in values.items():
                condition = condition.replace(key, repr(value))
            return eval(condition.replace("&&", "and"), {"__builtins__": {}}, {})

        self.assertTrue(runs("Final publication gate"))
        self.assertTrue(runs("Upload nightly-next appcasts to R2"))
        # The accepted-build branch reads live bytes, without another PUT.
        self.assertEqual(self.run_with([accepted], [], source_sha=source), 0)
        values["steps.upload_next_appcasts.outputs.feed_current"] = "true"
        self.assertIn("feed_current=true", self.output.read_text())
        self.assertEqual(self.calls, [])
        self.assertTrue(runs("Hand the published feed to the GitHub release job"))
        self.assertTrue(runs("Upload the published feed for the GitHub release job"))
        work = Path(self.dir.name)
        (work / "nightly-out").mkdir()
        (work / "nightly-out" / self.path.name).write_bytes(self.path.read_bytes())
        env = {**os.environ, "NIGHTLY_FEEDS": self.path.name, "RUNNER_TEMP": str(work)}
        subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-next-hand-feed.sh")],
                       cwd=work, env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual((work / "next-github" / self.path.name).read_bytes(), accepted)

    def test_handoff_retry_rechecks_source_and_a_race_after_the_early_check(self) -> None:
        from test_nightly_next_recovery import run_recheck

        recheck = run_recheck(200, (200,), source="own", attempt=2)
        self.assertEqual(recheck.returncode, 0, recheck.stderr)
        self.assertNotEqual(recheck.output.get("already_published"), "true")
        for build in (200, 300):
            with self.subTest(live_build=build):
                self.output.write_text("")
                live = feed((build, "newer-source-download", 1), source={build: "b" * 40}).encode()
                self.assertEqual(self.run_with([live], [], source_sha="a" * 40), 0)
                self.assertEqual(self.calls, [])
                self.assertIn("publication_refused=true", self.output.read_text())
                self.assertNotIn("feed_current=true", self.output.read_text())

    def test_the_same_build_number_with_a_different_source_is_refused(self) -> None:
        live = feed((200, "x", 1), source={200: "b" * 40}).encode()
        self.assertEqual(self.run_with([live], [], source_sha="a" * 40), 0)
        self.assertEqual(self.calls, [])
        self.assertIn("publication_refused=true", self.output.read_text())
        self.assertNotIn("feed_current=true", self.output.read_text())

    def test_markerless_live_feed_uses_the_exact_verified_notes_build(self) -> None:
        source_a, source_b = "a" * 40, "b" * 40
        self.path.write_text(feed((300, "x", 1)), encoding="utf-8")
        live = feed((200, "x", 1)).encode()
        with mock.patch.object(r2, "signed_notes_source", return_value=source_b), \
                mock.patch.object(r2, "source_order", return_value=False):
            self.assertEqual(self.run_with([live], [], source_sha=source_a), 0)
        self.assertEqual(self.calls, [])
        self.assertIn("feed_written=false", self.output.read_text())

    def test_markerless_recovered_feed_can_migrate_from_its_exact_compile_receipt(self) -> None:
        live_source, candidate = "a" * 40, "b" * 40
        with mock.patch.object(r2, "signed_notes_source", return_value=None), \
                mock.patch.object(r2, "compiled_artifact_source", return_value=live_source) as compiled, \
                mock.patch.object(r2, "source_order", return_value=True) as order:
            self.assertEqual(self.run_with([feed((100, "x", 1)).encode()], [0], source_sha=candidate), 0)
        compiled.assert_called_once_with(100)
        order.assert_called_once_with(live_source, candidate)
        self.assertIn("feed_written=true", self.output.read_text())

    def test_markerless_live_feed_without_verified_notes_refuses_upload(self) -> None:
        with mock.patch.object(r2, "signed_notes_source", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "no verified signed notes head"):
                self.run_with([feed((100, "x", 1)).encode()], [], source_sha="a" * 40)
        self.assertEqual(self.calls, [])

    def test_cas_retry_rechecks_source_even_when_racing_build_number_is_lower(self) -> None:
        old, new, candidate = "a" * 40, "b" * 40, "c" * 40
        first = feed((100, "x", 1), source={100: old}).encode()
        second = feed((180, "x", 1), source={180: new}).encode()
        with mock.patch.object(r2, "source_order", side_effect=[True, False]) as order:
            self.assertEqual(self.run_with([first, second], [r2.CONFLICT], source_sha=candidate), 0)
        self.assertEqual(order.call_args_list, [mock.call(old, candidate), mock.call(new, candidate)])
        self.assertEqual(len(self.calls), 1)

    def test_source_is_written_into_first_publication(self) -> None:
        source = "a" * 40
        self.assertEqual(self.run_with([None], [0], source_sha=source), 0)
        self.assertEqual(r2.item_source(self.path.read_bytes(), 200), source)

    def test_source_marker_survives_the_real_dev_ring_item_merger(self) -> None:
        spec = importlib.util.spec_from_file_location("ring", ROOT / "scripts/ci/nightly_next_ring.py")
        ring = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ring)
        source = "a" * 40
        marked = r2.add_source(feed((200, BASE + "/cmux-nightly-next-macos-arm64-200.dmg", 1)).encode(), source).decode()
        fresh = feed((300, BASE + "/cmux-nightly-next-macos-arm64-300.dmg", 1))
        merged, _ = ring.legacy(fresh, marked, "on", lambda build: "pass" if build == "200" else "pending")
        ET.fromstring(merged)  # copied items must carry their own prefix binding
        self.assertEqual(r2.item_source(merged.encode(), 200), source)
        self.path.write_text(merged)
        guard_spec = importlib.util.spec_from_file_location("guard", ROOT / "scripts/ci/nightly-next-guard.py")
        guard = importlib.util.module_from_spec(guard_spec)
        guard_spec.loader.exec_module(guard)
        guard.check_appcast(self.path)

    def test_the_delta_revision_needs_the_live_feed_on_this_build(self) -> None:
        self.assertEqual(self.run_with([feed((300, "x", 1)).encode()], [], same_build=True), 0)
        self.assertEqual(self.run_with([feed((100, "x", 1)).encode()], [], same_build=True), 0)
        self.assertEqual(self.calls, [])
        live = feed((200, "x", 1), source={200: "a" * 40}).encode()
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        self.assertIn("--replace-sha256", self.calls[0])

    # Detector require_newest_source: every write keeps or carries the newest item's
    # cmux:sourceCommit (install-static.sh nightly_commit, hot-verify, bench, the bisect
    # and the release notes read the commit off it).
    def test_require_newest_source_refuses_a_revision_that_would_drop_the_source(self) -> None:
        markerless = feed((200, "x", 1)).encode()
        with self.assertRaisesRegex(RuntimeError, "without a full cmux:sourceCommit"):
            self.run_with([markerless], [0], same_build=True)
        self.assertEqual(self.calls, [])

    def test_require_newest_source_passes_a_carried_and_a_stamped_source(self) -> None:
        live = feed((200, "x", 1), (100, "y", 1), source={200: "c" * 40, 100: "b" * 40}).encode()
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        r2.require_newest_source(self.path.read_bytes(), "carried")
        self.assertEqual(r2.item_source(self.path.read_bytes(), 200), "c" * 40)
        r2.require_newest_source(r2.add_source(feed((300, "x", 1)).encode(), "d" * 40), "stamped")
        for bad in (feed((300, "x", 1)), feed((300, "x", 1), source={300: "abcdef1"}),
                    feed((300, "x", 1), (200, "y", 1), source={200: "c" * 40})):
            with self.subTest(bad=bad), self.assertRaises(RuntimeError):
                r2.require_newest_source(bad.encode(), "bad")

    def test_require_newest_source_matches_the_inline_namespace_form(self) -> None:
        stamped = r2.add_source(feed((300, "x", 1)).encode(), "e" * 40)
        self.assertIn(b'<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">', stamped)
        r2.require_newest_source(stamped, "inline")

    def test_the_cli_refuses_a_write_with_neither_source_nor_same_build(self) -> None:
        with self.assertRaises(SystemExit), mock.patch("sys.stderr"):
            r2.main(["write-feed", "--feed", str(self.path)])
        self.assertEqual(self.calls, [])

    def test_the_cli_refuses_a_new_build_write_that_does_not_account_for_its_packs(self) -> None:
        # 2026-12-10, build 4848082832201: the feed named a build whose pinned packs were not on the public base.
        for extra in ([], ["--pack-pins", "pins.json", "--no-pack-pins"]):
            with self.subTest(extra=extra), self.assertRaises(SystemExit), mock.patch("sys.stderr"):
                r2.main(["write-feed", "--feed", str(self.path), "--source-sha", "a" * 40, *extra])
        self.assertEqual(self.calls, [])

    def pins(self) -> list[str]:
        directory = Path(self.dir.name)
        (directory / "language-packs.json").write_text(json.dumps({"version": 1, "packs": {
            "de": {"sha256": "1" * 64, "size": 11, "strings": True, "url": f"{BASE}/language-packs/1/de.tar.zst"}}}))
        (directory / "tool-packs.json").write_text(json.dumps({"version": 1, "tools": {"cmux-mobile-host": {
            "file_sha256": "3" * 64, "file_size": 99, "sha256": "2" * 64, "size": 22,
            "url": f"{BASE}/tool-packs/2/cmux-mobile-host.tar.zst"}}}))
        return ["--pack-pins", str(directory / "language-packs.json"), "--pack-pins", str(directory / "tool-packs.json")]

    def write_with_packs(self, served: dict[str, int | None], pins: list[str]) -> tuple[int, list[str]]:
        asked: list[str] = []

        def length(url: str, attempts: int = 5) -> int | None:
            asked.append(url)
            return served.get(url)

        def fake_run(args, *rest, **kwargs):
            self.calls.append(args)
            return subprocess.CompletedProcess(args, 0)

        with mock.patch.object(r2, "public_length", length), mock.patch.object(r2, "read_live", lambda key: None), \
                mock.patch.object(r2.subprocess, "run", fake_run), mock.patch("sys.stderr"):
            code = r2.main(["write-feed", "--feed", str(self.path), "--source-sha", "a" * 40,
                            "--github-output", str(self.output), *pins])
        return code, sorted(asked)

    def test_a_new_build_is_not_written_while_a_pinned_pack_is_not_public(self) -> None:
        language, tool = f"{BASE}/language-packs/1/de.tar.zst", f"{BASE}/tool-packs/2/cmux-mobile-host.tar.zst"
        for served in ({language: 11}, {language: 11, tool: None}, {language: 11, tool: 21}, {tool: 22}):
            with self.subTest(served=served):
                code, asked = self.write_with_packs(served, self.pins())
                self.assertEqual(code, 1)
                self.assertEqual(asked, [language, tool])
                self.assertEqual(self.calls, [], "no feed upload before every pinned pack answers")
                self.assertFalse(self.output.exists() and "feed_written=true" in self.output.read_text())

    def test_a_new_build_is_written_once_every_pinned_pack_is_public(self) -> None:
        language, tool = f"{BASE}/language-packs/1/de.tar.zst", f"{BASE}/tool-packs/2/cmux-mobile-host.tar.zst"
        code, asked = self.write_with_packs({language: 11, tool: 22}, self.pins())
        self.assertEqual(code, 0)
        self.assertEqual(asked, [language, tool])
        self.assertEqual(len(self.calls), 1)
        self.assertIn("feed_written=true", self.output.read_text())

    def test_a_build_that_pins_no_pack_says_so_and_is_written(self) -> None:
        code, asked = self.write_with_packs({}, ["--no-pack-pins"])
        self.assertEqual((code, asked, len(self.calls)), (0, [], 1))

    def test_unreadable_or_malformed_pins_refuse_the_write(self) -> None:
        directory = Path(self.dir.name)
        (directory / "bad.json").write_text(json.dumps({"tools": {"x": {"url": "http://plain/x", "size": 1}}}))
        for pin in ("absent.json", "bad.json"):
            with self.subTest(pin=pin):
                code, _ = self.write_with_packs({}, ["--pack-pins", str(directory / pin)])
                self.assertEqual(code, 1)
                self.assertEqual(self.calls, [])

    def test_same_build_delta_preserves_live_source_metadata_on_each_cas_read(self) -> None:
        first, second = "a" * 40, "b" * 40
        lives = [feed((200, "x", 1), source={200: source}).encode() for source in (first, second)]
        self.assertEqual(self.run_with(lives, [r2.CONFLICT, 0], same_build=True), 0)
        self.assertEqual(r2.item_source(self.path.read_bytes(), 200), second)
        parsed = ET.fromstring(self.path.read_bytes())
        self.assertEqual(parsed.find(".//{https://cmux.com/xml-namespaces/cmux}sourceCommit").text, second)

    def test_root_bound_delta_and_old_feed_markers_survive_item_merges(self) -> None:
        source = "a" * 40
        url = BASE + "/cmux-nightly-next-macos-arm64-200.dmg"
        root_bound = feed((200, url, 1), source={200: source})
        self.path.write_text(root_bound)
        self.assertEqual(self.run_with([root_bound.encode()], [0], same_build=True), 0)
        spec = importlib.util.spec_from_file_location("ring", ROOT / "scripts/ci/nightly_next_ring.py")
        ring = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(ring)
        fresh = feed((300, BASE + "/cmux-nightly-next-macos-arm64-300.dmg", 1))
        for current in (root_bound, self.path.read_text()):
            merged, _ = ring.legacy(fresh, current, "on", lambda build: "pass" if build == "200" else "pending")
            ET.fromstring(merged)
            self.assertEqual(r2.item_source(merged.encode(), 200), source)


# The live feed of 2026-11-01: the newest item binds cmux: inline, an item carried
# from an older feed uses a bare <cmux:sourceCommit>, and the <rss> root declares
# only sparkle:. Every XML reader refused it ("unbound prefix").
UNBOUND_LIVE = ('<?xml version="1.0" encoding="utf-8"?><rss xmlns:sparkle="http://www.andymatuschak.org/'
                'xml-namespaces/sparkle" version="2.0"><channel><title>cmux NEXT</title>'
                '<item><sparkle:version>150</sparkle:version><enclosure url="x" length="1" sparkle:edSignature="s"/>'
                '<cmux:sourceCommit xmlns:cmux="https://cmux.com/xml-namespaces/cmux">' + "c" * 40
                + '</cmux:sourceCommit></item>'
                '<item><sparkle:version>100</sparkle:version><enclosure url="x" length="1" sparkle:edSignature="s"/>'
                '<cmux:sourceCommit>' + "b" * 40 + '</cmux:sourceCommit></item></channel></rss>').encode()


class FeedPrefixTests(FeedWriteCase):
    def test_a_carried_item_relying_on_the_old_root_keeps_its_prefix_bound(self) -> None:
        # The live root declares cmux:, its item does not; this run's new item binds it
        # inline. That inline binding must not stand in for the root's.
        live = feed((100, "x", 1), source={100: "b" * 40}).encode()
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([live], [0], source_sha="a" * 40), 0)
        written = self.path.read_bytes()
        root = ET.fromstring(written)
        self.assertIn('xmlns:cmux="https://cmux.com/xml-namespaces/cmux"', written.split(b">", 2)[1].decode())
        self.assertEqual(len(root.findall("./channel/item")), 2)
        self.assertEqual(r2.item_source(written, 200), "a" * 40)
        self.assertEqual(r2.item_source(written, 100), "b" * 40)

    def test_a_live_feed_with_an_unbound_prefix_is_read_and_repaired(self) -> None:
        self.assertEqual(r2.newest_build(UNBOUND_LIVE), 150)
        self.assertEqual(r2.item_source(UNBOUND_LIVE, 150), "c" * 40)
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([UNBOUND_LIVE], [0], source_sha="a" * 40), 0)
        self.assertIn("feed_written=true", self.output.read_text())
        written = self.path.read_bytes()
        ET.fromstring(written)
        self.assertEqual(r2.item_source(written, 200), "a" * 40)
        self.assertEqual(r2.item_source(written, 150), "c" * 40)  # KEEP_BUILDS: 100 drops out

    def test_a_feed_that_does_not_parse_is_never_uploaded(self) -> None:
        live = feed((100, "x", 1), source={100: "b" * 40}).encode()
        with mock.patch.object(r2, "source_order", return_value=True), \
                mock.patch.object(r2, "bind_feed_prefixes", lambda xml: xml):
            with self.assertRaisesRegex(RuntimeError, "does not parse"):
                self.run_with([live], [0], source_sha="a" * 40)
        self.assertEqual(self.calls, [])

    def test_binding_is_idempotent_and_leaves_bound_feeds_alone(self) -> None:
        bound = feed((100, "x", 1), source={100: "b" * 40}).encode()
        self.assertEqual(r2.bind_feed_prefixes(bound), bound)
        once = r2.bind_feed_prefixes(UNBOUND_LIVE)
        self.assertEqual(r2.bind_feed_prefixes(once), once)
        self.assertEqual(once.count(b'xmlns:cmux="https://cmux.com/xml-namespaces/cmux"'), 2)  # root + inline


class CompiledSourceMigrationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.source = "a" * 40
        self.control = "b" * 40  # workflow head differs from the compiled source
        self.run = {"id": 123, "run_attempt": 1, "repository": {"id": 9, "full_name": "manaflow-ai/cmux"},
                    "head_repository": {"full_name": "manaflow-ai/cmux"}, "head_sha": self.control,
                    "head_branch": "nightly-next", "path": ".github/workflows/nightly.yml", "event": "push"}
        self.jobs = {"total_count": 1, "jobs": [{"name": "build-nightly-app", "run_attempt": 1,
                     "conclusion": "success", "started_at": "2026-10-31T00:01:00Z", "completed_at": "2026-10-31T00:03:00Z"}]}
        self.artifacts = {"total_count": 1, "artifacts": [{"id": 20, "name": "nightly-next-dsyms-" + self.source,
                          "expired": False, "digest": "sha256:" + "c" * 64, "created_at": "2026-10-31T00:02:00Z",
                          "workflow_run": {"id": 123, "head_sha": self.control, "head_branch": "nightly-next",
                                           "repository_id": 9, "head_repository_id": 9}}]}

    def read(self, run=None, jobs=None, artifacts=None):
        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "NIGHTLY_NEXT_PROVENANCE_TOKEN": "test"}), \
                mock.patch.object(r2, "provenance_json", side_effect=[run or self.run, jobs or self.jobs,
                                                                     artifacts or self.artifacts]) as read:
            source = r2.compiled_artifact_source(12301)
        self.assertEqual([call.args[0] for call in read.call_args_list], [
            "repos/manaflow-ai/cmux/actions/runs/123/attempts/1",
            "repos/manaflow-ai/cmux/actions/runs/123/attempts/1/jobs?per_page=100",
            "repos/manaflow-ai/cmux/actions/runs/123/artifacts?per_page=100"])
        return source

    def test_recovered_build_uses_original_producer_receipt_not_workflow_head(self) -> None:
        # A later signing/publication attempt retains the compiler's original
        # daemon_build output, rather than renumbering it to the current run.
        with mock.patch.dict(os.environ, {"GITHUB_RUN_ID": "999", "GITHUB_RUN_ATTEMPT": "3"}):
            self.assertEqual(self.read(), self.source)
        self.run["event"] = "workflow_dispatch"
        self.assertEqual(self.read(), self.source)

    def test_wrong_run_workflow_branch_or_repository_is_refused(self) -> None:
        for key, value in (("id", 124), ("run_attempt", 2), ("path", "other.yml"), ("head_branch", "feature"),
                           ("event", "pull_request"), ("repository", {"id": 10, "full_name": "fork/cmux"}),
                           ("head_repository", {"full_name": "fork/cmux"})):
            with self.subTest(key=key):
                with self.assertRaises(RuntimeError):
                    self.read(run={**self.run, key: value})

    def test_missing_failed_or_wrong_attempt_producer_is_refused(self) -> None:
        for jobs in ([], [{**self.jobs["jobs"][0], "conclusion": "failure"}],
                     [{**self.jobs["jobs"][0], "run_attempt": 2}]):
            with self.subTest(jobs=jobs):
                with self.assertRaises(RuntimeError):
                    self.read(jobs={"total_count": len(jobs), "jobs": jobs})

    def test_missing_expired_ambiguous_or_outside_window_receipt_is_refused(self) -> None:
        artifact = self.artifacts["artifacts"][0]
        for artifacts in ([], [artifact, artifact], [{**artifact, "expired": True}],
                          [{**artifact, "created_at": "2026-10-31T00:04:00Z"}],
                          [{**artifact, "workflow_run": {**artifact["workflow_run"], "head_repository_id": 10}}]):
            with self.subTest(artifacts=artifacts):
                with self.assertRaises(RuntimeError):
                    self.read(artifacts={"total_count": len(artifacts), "artifacts": artifacts})

    def test_truncated_metadata_is_refused(self) -> None:
        with self.assertRaises(RuntimeError):
            self.read(jobs={**self.jobs, "total_count": 101})
        with self.assertRaises(RuntimeError):
            self.read(artifacts={**self.artifacts, "total_count": 101})

    def test_migration_read_never_waits_for_a_rate_limit_reset(self) -> None:
        limited = r2.urllib.error.HTTPError("https://api.github.com", 429, "limited", {"Retry-After": "3600"}, None)
        with mock.patch.object(r2.urllib.request, "urlopen", side_effect=limited) as opened:
            with self.assertRaisesRegex(RuntimeError, "compiled-source provenance"):
                r2.provenance_json("repos/manaflow-ai/cmux/actions/runs/123", "test")
        self.assertEqual(opened.call_count, 1)
        self.assertEqual(opened.call_args.kwargs["timeout"], 15)


class PublicationBoundaryTests(unittest.TestCase):
    def test_source_refusal_reaches_every_followup_and_handoff_uses_written_bytes(self) -> None:
        jobs = yaml.load((ROOT / ".github/workflows/nightly.yml").read_text(), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]
        publish = jobs["publish-nightly"]
        self.assertIn("steps.upload_next_appcasts.outputs.publication_refused == 'true'", publish["outputs"]["refused"])
        for name in ("publish-nightly-next-github", "generate-nightly-deltas", "republish-nightly-deltas",
                     "sign-release-notes", "publish-release-notes"):
            # The tail jobs read publish-nightly's outputs through published-build (publish_<x>).
            self.assertIn("needs.published-build.outputs.publish_refused != 'true'", jobs[name]["if"], name)
        self.assertEqual(jobs["published-build"]["outputs"]["publish_refused"], "${{ steps.record.outputs.publish_refused }}")
        steps = publish["steps"]
        write = next(i for i, step in enumerate(steps) if step.get("id") == "upload_next_appcasts")
        for name in ("Hand the published feed to the GitHub release job", "Upload the published feed for the GitHub release job"):
            i = next(i for i, step in enumerate(steps) if step.get("name") == name)
            self.assertGreater(i, write)
            self.assertIn("steps.upload_next_appcasts.outputs.feed_current == 'true'", steps[i]["if"])
        outcome = next(step for step in steps if step.get("id") == "tag-outcome")
        self.assertEqual(outcome["env"]["NEXT_FEED_CURRENT"], "${{ steps.upload_next_appcasts.outputs.feed_current }}")
        readback = next(step for step in steps if step.get("id") == "feedcheck")
        self.assertIn("steps.upload_next_appcasts.outputs.feed_written == 'true'", readback["if"])

    def test_one_refused_feed_cannot_be_hidden_by_another_accepted_feed(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            ci = directory / "ci"
            ci.mkdir()
            (ci / "nightly-next-guard.py").write_text("")
            (ci / "publish-nightly-next-r2.py").write_text(
                "import json, os, pathlib, sys\n"
                "args=sys.argv\n"
                "name=pathlib.Path(args[args.index('--feed')+1]).name\n"
                "pathlib.Path(args[args.index('--github-output')+1]).write_text(json.loads(os.environ['FEED_RESULTS'])[name])\n"
                "open(os.environ['ARGS_LOG'], 'a').write(' '.join(a for a in args if 'pack-pins' in a or a.endswith('.json')) + '\\n')\n")
            accepted = "feed_written=true\nfeed_current=true\n"
            refused = "feed_written=false\npublication_refused=true\n"
            output = directory / "out"
            env = {**os.environ, "PUBLISH_TOOLING": temp, "SOURCE_SHA": "a" * 40,
                   "GITHUB_OUTPUT": str(output), "RELEASE_POKE_URL": "",
                   "FEED_RESULTS": json.dumps({"accepted.xml": accepted, "refused.xml": refused}),
                   "ARGS_LOG": str(directory / "args.log")}
            for feeds in ("accepted.xml refused.xml", "refused.xml accepted.xml"):
                with self.subTest(feeds=feeds):
                    output.write_text("")
                    env["NIGHTLY_FEEDS"] = feeds
                    subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-upload-next-appcasts.sh")],
                                   env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                   cwd=directory)
                    self.assertEqual(dict(line.split("=", 1) for line in output.read_text().splitlines()),
                                     {"feed_written": "true", "feed_current": "false", "publication_refused": "true"})
            # No pack in this job's workspace: the step says so. With the downloaded pins, it names both.
            self.assertEqual(set((directory / "args.log").read_text().splitlines()), {"--no-pack-pins"})
            (directory / "language-packs/tools").mkdir(parents=True)
            (directory / "language-packs/language-packs.json").write_text("{}")
            (directory / "language-packs/tools/tool-packs.json").write_text("{}")
            (directory / "args.log").write_text("")
            subprocess.run(["bash", str(ROOT / "scripts/ci/nightly-steps/publish-upload-next-appcasts.sh")],
                           env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL, cwd=directory)
            self.assertEqual(set((directory / "args.log").read_text().splitlines()),
                             {"--pack-pins language-packs/language-packs.json "
                              "--pack-pins language-packs/tools/tool-packs.json"})

    def test_the_whole_local_feed_batch_is_validated_before_the_first_write(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            ci = directory / "ci"
            ci.mkdir()
            calls = directory / "calls"
            output = directory / "out"
            (ci / "nightly-next-guard.py").write_text(
                "import os, pathlib, sys\n"
                "name=pathlib.Path(sys.argv[2]).name\n"
                "with open(os.environ['CALLS'], 'a') as f: f.write('guard '+name+'\\n')\n"
                "sys.exit(1 if name == os.environ['BAD_FEED'] else 0)\n")
            (ci / "publish-nightly-next-r2.py").write_text(
                "import os, pathlib, sys\n"
                "args=sys.argv\n"
                "name=pathlib.Path(args[args.index('--feed')+1]).name\n"
                "with open(os.environ['CALLS'], 'a') as f: f.write('write '+name+'\\n')\n"
                "pathlib.Path(args[args.index('--github-output')+1]).write_text('feed_written=true\\nfeed_current=true\\n')\n")
            env = {**os.environ, "PUBLISH_TOOLING": temp, "SOURCE_SHA": "a" * 40,
                   "GITHUB_OUTPUT": str(output), "RELEASE_POKE_URL": "",
                   "CALLS": str(calls), "NIGHTLY_FEEDS": "first.xml second.xml"}
            step = ROOT / "scripts/ci/nightly-steps/publish-upload-next-appcasts.sh"
            for bad, feeds, expected, success in (
                ("second.xml", "first.xml second.xml", ["guard first.xml", "guard second.xml"], False),
                ("", "first.xml second.xml", ["guard first.xml", "guard second.xml", "write first.xml", "write second.xml"], True),
                ("", "   ", [], False),
            ):
                with self.subTest(bad=bad, feeds=feeds):
                    calls.write_text("")
                    output.write_text("")
                    result = subprocess.run(["bash", str(step)], cwd=directory,
                                            env={**env, "BAD_FEED": bad, "NIGHTLY_FEEDS": feeds},
                                            capture_output=True, text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual(result.returncode == 0, success, result.stderr)
                    self.assertEqual(calls.read_text().splitlines(), expected)
                    if success:
                        self.assertIn("feed_current=true", output.read_text())
                    else:
                        self.assertEqual(output.read_text(), "")

    def test_github_writers_require_the_exact_build_on_the_live_feed(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            directory = Path(temp)
            curl = directory / "curl"
            curl.write_text("#!/usr/bin/env python3\nimport os, pathlib, sys\npathlib.Path(sys.argv[sys.argv.index('-o') + 1]).write_text(os.environ['LIVE_FEED'])\n")
            curl.chmod(0o755)
            output = directory / "out"
            env = {**os.environ, "PATH": str(directory) + os.pathsep + os.environ["PATH"],
                   "GITHUB_OUTPUT": str(output), "RUNNER_TEMP": temp, "NIGHTLY_BUILD": "300",
                   "NIGHTLY_NEXT_FEED_BASE": BASE, "GITHUB_RUN_ID": "test"}
            step_dir = ROOT / "scripts/ci/nightly-steps"
            subprocess.run(["bash", str(step_dir / "github-names-install-still-newest.sh")], env=env, check=True, stdin=subprocess.DEVNULL)
            for live_build in (200, 300, 400):
                with self.subTest(live_build=live_build):
                    env["LIVE_FEED"] = feed((live_build, "x", 1))
                    output.write_text("")
                    subprocess.run(["bash", str(step_dir / "github-publish-still-newest.sh")], env=env, check=True,
                                   capture_output=True, text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual(output.read_text().strip(), "newest=" + str(live_build == 300).lower())
                    mutable = subprocess.run([str(directory / "still-newest")], env=env, capture_output=True, text=True)
                    self.assertEqual(mutable.returncode, 0 if live_build == 300 else 1)


class PublicationHistoryTests(FeedWriteCase):
    DATE = "Fri, 27 Nov 2026 15:00:00 +0000"

    def published(self, *builds: int, source: str = "a" * 40) -> bytes:
        xml = feed(*[(build, f"{BASE}/{build}.dmg", 1) for build in builds],
                   source={build: source for build in builds})
        return xml.replace("</item>", f"<pubDate>{self.DATE}</pubDate></item>").encode()

    def receipts(self, xml: bytes | None = None) -> list[dict]:
        root = ET.fromstring(xml if xml is not None else self.path.read_bytes())
        return [dict(entry.attrib) for entry in
                root.findall(f"channel/{{{r2.CMUX_NS}}}publicationHistory/{{{r2.CMUX_NS}}}publication")]

    def test_two_live_items_bootstrap_three_receipts_without_expanding_feed(self) -> None:
        self.path.write_bytes(self.published(200))
        live = self.published(150, 100)
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([live], [0], source_sha="a" * 40), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["200", "150", "100"])
        self.assertEqual([build for _, build in r2.item_builds(self.path.read_bytes())], [200, 150])
        self.assertEqual(self.receipts()[2], {"build": "100", "sourceCommit": "a" * 40,
                                            "pubDate": self.DATE, "enclosure": f"{BASE}/100.dmg"})
        self.assertEqual(r2.newest_build(self.path.read_bytes()), 200)

    def test_repeated_source_releases_remain_distinct_and_window_is_bounded(self) -> None:
        live = r2.add_publication_history(self.published(200), self.published(150, 100), False)
        self.path.write_bytes(self.published(250))
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([live], [0], source_sha="a" * 40), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["250", "200", "150"])
        self.assertEqual({entry["sourceCommit"] for entry in self.receipts()}, {"a" * 40})

    def test_same_build_revision_preserves_original_receipts(self) -> None:
        live = r2.add_publication_history(self.published(200), self.published(150, 100), False)
        candidate = live.replace(self.DATE.encode(), b"Sat, 28 Nov 2026 15:00:00 +0000")
        candidate = candidate.replace(b"200.dmg", b"200-revised.dmg")
        self.path.write_bytes(candidate)
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        self.assertEqual(self.receipts(), self.receipts(live))

    def test_lost_cas_uses_winners_history_and_never_candidate_predecessors(self) -> None:
        first = self.published(150, 100)
        winner = r2.add_publication_history(self.published(180), first, False)
        # The producer's local feed claims 190, but that build never published.
        self.path.write_bytes(r2.add_publication_history(self.published(200, 190), self.published(190, 170), False))
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([first, winner], [r2.CONFLICT, 0], source_sha="a" * 40), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["200", "180", "150"])
        digest = self.calls[-1][self.calls[-1].index("--replace-sha256") + 1]
        self.assertEqual(digest, hashlib.sha256(winner).hexdigest())

    def test_bundle_size_report_uses_the_successful_cas_predecessor(self) -> None:
        prefix = "cmux-nightly-next-macos-arm64"
        old = self.published(150, 100)
        winner = self.published(180, 150).replace(f"{BASE}/180.dmg".encode(),
                                                 f"{BASE}/{prefix}-180.dmg".encode())
        # The candidate contains a newer-looking item that has never been public.
        self.path.write_bytes(self.published(200, 190))
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([old, winner], [r2.CONFLICT, 0], source_sha="a" * 40), 0)
        args = ["previous-nightly-dmg", "--feed", str(self.path), "--build", "200", "--dmg-prefix", prefix]
        result = subprocess.run([sys.executable, str(SCRIPT), *args], env={**os.environ, **ENV},
                                check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        url = f"{BASE}/{prefix}-180.dmg"
        # The feed keeps two items and the local item for 190 takes the second slot, so use a HEAD
        # on the receipt's immutable URL for the baseline length.
        self.assertEqual(result.stdout.split(), [url])
        with mock.patch.dict(os.environ, ENV):
            self.assertIsNone(r2.previous_nightly_dmg(self.path, 190, prefix))
            self.assertIsNone(r2.previous_nightly_dmg(self.path, 200, "cmux-nightly-next-macos-x86_64"))

    def test_bundle_size_report_uses_length_only_from_the_matching_enclosure(self) -> None:
        prefix = "cmux-nightly-next-macos-arm64"
        url = f"{BASE}/{prefix}-150.dmg"
        live = self.published(150).replace(f"{BASE}/150.dmg".encode(), url.encode())
        candidate = self.published(200, 150).replace(f"{BASE}/150.dmg".encode(), url.encode())
        published = r2.add_publication_history(candidate, live, False)
        self.path.write_bytes(published)
        with mock.patch.dict(os.environ, ENV):
            self.assertEqual(r2.previous_nightly_dmg(self.path, 200, prefix), (url, "1"))
            self.path.write_bytes(candidate)
            self.assertIsNone(r2.previous_nightly_dmg(self.path, 200, prefix))
            # Use the receipt's immutable URL for the fallback when the feed item uses a mirror.
            self.path.write_bytes(published.replace(f'url="{url}"'.encode(), b'url="https://mirror.example/a.dmg"'))
            self.assertEqual(r2.previous_nightly_dmg(self.path, 200, prefix), (url, ""))
            self.path.write_bytes(published.replace(f'enclosure="{url}"'.encode(),
                                                    b'enclosure="https://mirror.example/a.dmg"'))
            self.assertIsNone(r2.previous_nightly_dmg(self.path, 200, prefix))

    def test_missing_or_invalid_provenance_stops_the_window(self) -> None:
        for field, invalid in [(b"<cmux:sourceCommit>" + b"a" * 40 + b"</cmux:sourceCommit>", b""),
                               (self.DATE.encode(), b"not a date"),
                               (f"{BASE}/150.dmg".encode(), b"missing")]:
            with self.subTest(field=field):
                broken = self.published(150).replace(field, invalid)
                older_item = r2.ITEM.search(self.published(100)).group(0)
                live = broken.replace(b"</channel>", older_item + b"</channel>")
                result = r2.add_publication_history(self.published(200), live, False)
                self.assertEqual([entry["build"] for entry in self.receipts(result)], ["200"])

    def test_short_same_build_feed_remains_short(self) -> None:
        live = self.published(200, 150)
        self.path.write_bytes(self.published(200, 150, 100))
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["200", "150"])

    def test_first_publication_ignores_local_older_items_and_history(self) -> None:
        self.path.write_bytes(r2.add_publication_history(self.published(200), self.published(150, 100), False))
        self.assertEqual(self.run_with([None], [0], source_sha="a" * 40), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["200"])

    def test_new_dev_publication_preserves_live_nightly_history(self) -> None:
        live = r2.add_publication_history(self.published(150), self.published(100, 50), False)
        dev = self.published(200).replace(b"</item>", b"<sparkle:channel>cmux-next-dev</sparkle:channel></item>")
        self.path.write_bytes(dev)
        with mock.patch.object(r2, "source_order", return_value=True):
            self.assertEqual(self.run_with([live], [0], source_sha="a" * 40), 0)
        self.assertEqual(self.receipts(), self.receipts(live))

    def test_same_build_promotion_records_the_actual_live_dev_item(self) -> None:
        dev = self.published(200).replace(b"</item>", b"<sparkle:channel>cmux-next-dev</sparkle:channel></item>")
        live = r2.add_publication_history(dev, self.published(150, 100), False)
        self.path.write_bytes(self.published(200).replace(self.DATE.encode(), b"Sat, 28 Nov 2026 15:00:00 +0000"))
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        self.assertEqual([entry["build"] for entry in self.receipts()], ["200", "150", "100"])
        self.assertEqual(self.receipts()[0]["pubDate"], self.DATE)


class KeepEarlierBuildsTests(FeedWriteCase):
    """The feed keeps two builds, so nightly-next-rollback.yml always has a published build to serve."""

    def builds(self) -> list[int]:
        return [build for _, build in r2.item_builds(self.path.read_bytes())]

    def test_the_live_feeds_newest_earlier_build_stays_beside_the_new_one(self) -> None:
        live = feed((150, f"{BASE}/cmux-nightly-next-macos-arm64-150.dmg", 4),
                    (100, f"{BASE}/cmux-nightly-next-macos-arm64-100.dmg", 3)).encode()
        self.assertEqual(self.run_with([live], [0]), 0)
        self.assertEqual(self.builds(), [200, 150])
        # The kept item is the live feed's bytes, signature and all.
        kept = next(m.group(0) for m, build in r2.item_builds(live) if build == 150)
        self.assertIn(kept, self.path.read_bytes())

    def test_a_feed_that_already_has_two_builds_is_written_as_it_is(self) -> None:
        self.path.write_text(feed((200, "a", 5), (190, "b", 5)), encoding="utf-8")
        before = self.path.read_bytes()
        self.assertEqual(self.run_with([feed((150, "c", 4)).encode()], [0]), 0)
        self.assertEqual(self.path.read_bytes(), before)

    def test_a_build_that_landed_meanwhile_replaces_an_older_kept_one(self) -> None:
        # Ours was combined from an older read ([200, 150]); the live feed now has 190 above 150.
        self.path.write_text(feed((200, "a", 5), (150, "c", 4)), encoding="utf-8")
        self.assertEqual(self.run_with([feed((190, "b", 5), (150, "c", 4)).encode()], [0]), 0)
        self.assertIn(190, self.builds())

    def test_a_dev_tagged_build_is_never_the_kept_one(self) -> None:
        live = feed((180, "d", 1), (150, "c", 4), channel={180: "cmux-next-dev", 150: "cmux-next"}).encode()
        self.assertEqual(self.run_with([live], [0]), 0)
        self.assertEqual(self.builds(), [200, 150])

    def test_a_promotion_that_raced_the_write_keeps_the_nightly_item(self) -> None:
        # Ours tags 190 Dev; the live feed promoted it to Nightly meanwhile. The written feed serves
        # 190 to Nightly apps, so a rollback of 200 has a build to serve.
        self.path.write_text(feed((200, "a", 5), (190, "b", 5), channel={200: "cmux-next", 190: "cmux-next-dev"}),
                             encoding="utf-8")
        live = feed((200, "a", 5), (190, "b", 5), channel={200: "cmux-next", 190: "cmux-next"},
                    source={200: "a" * 40}).encode()
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        text = self.path.read_bytes()
        self.assertEqual(self.builds(), [200, 190])
        self.assertNotIn(b"cmux-next-dev", text)

    def test_the_promotion_race_survives_a_lost_cas(self) -> None:
        self.path.write_text(feed((200, "a", 5), (190, "b", 5), channel={190: "cmux-next-dev"}), encoding="utf-8")
        first = feed((150, "c", 4)).encode()
        second = feed((190, "b", 5), (150, "c", 4), channel={190: "cmux-next"}).encode()
        self.assertEqual(self.run_with([first, second], [r2.CONFLICT, 0]), 0)
        self.assertEqual(self.builds(), [200, 190])
        self.assertNotIn(b"cmux-next-dev", self.path.read_bytes())

    def test_a_lost_race_keeps_from_the_feed_it_read_last(self) -> None:
        first, second = feed((100, "x", 1)).encode(), feed((180, "y", 1), (100, "x", 1)).encode()
        self.assertEqual(self.run_with([first, second], [r2.CONFLICT, 0]), 0)
        self.assertEqual(self.builds(), [200, 180])

    def test_no_live_feed_writes_the_new_build_alone(self) -> None:
        self.assertEqual(self.run_with([None], [0]), 0)
        self.assertEqual(self.builds(), [200])

    def test_the_delta_republish_keeps_the_earlier_build_too(self) -> None:
        live = feed((200, "x", 1), (150, f"{BASE}/cmux-nightly-next-macos-arm64-150.dmg", 4),
                    source={200: "a" * 40}).encode()
        self.assertEqual(self.run_with([live], [0], same_build=True), 0)
        self.assertEqual(self.builds(), [200, 150])

    def test_a_rollback_of_the_written_feed_serves_the_kept_build(self) -> None:
        spec = importlib.util.spec_from_file_location("rollback", ROOT / "scripts" / "ci" / "nightly_next_feed_rollback.py")
        rollback = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(rollback)
        live = feed((150, f"{BASE}/cmux-nightly-next-macos-arm64-150.dmg", 4)).encode()
        self.assertEqual(self.run_with([live], [0]), 0)
        _, summary = rollback.plan(self.path.read_text(encoding="utf-8"))
        self.assertEqual(summary["pulled"], ["200"])
        self.assertEqual(summary["serving"], "150")


class UploadTests(unittest.TestCase):
    def test_every_file_goes_up_at_once_and_each_failure_is_reported(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, ENV):
            files = [Path(tmp) / f"cmux-nightly-next-macos-arm64-{n}.delta" for n in range(3)]
            for f in files:
                f.write_bytes(b"x")
            seen = []

            def fake_one(path: Path) -> str:
                seen.append(path.name)
                if path.name.endswith("1.delta"):
                    raise RuntimeError("boom")
                return path.name

            with mock.patch.object(r2, "upload_one", fake_one):
                self.assertEqual(r2.upload(files), 1)
            self.assertEqual(sorted(seen), sorted(f.name for f in files))



class ReadbackTests(unittest.TestCase):
    """upload_one reads the object back from R2 and compares its bytes' SHA-256 with the local
    file's, not only the length, and still needs the public base to serve it at that length."""

    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_SPARKLE_PQ_")}
        patcher = mock.patch.dict(os.environ, clean_env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        for patcher in (mock.patch.dict(os.environ, ENV), mock.patch.object(r2, "guard_key", lambda key: None),
                        mock.patch.object(r2, "_sleep", lambda seconds: None)):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.path = Path(self.dir.name) / "cmux-nightly-next-macos-arm64-200.dmg"
        self.path.write_bytes(b"the built dmg")
        self.calls: list[list[str]] = []

    def upload_storing(self, stored: bytes, public: int | None = None) -> str:
        def fake_run(args, *rest, **kwargs):
            self.calls.append(args)
            if "--download-to" in args:
                Path(args[args.index("--download-to") + 1]).write_bytes(stored)
            return subprocess.CompletedProcess(args, 0)

        served = len(stored) if public is None else public
        with mock.patch.object(r2.subprocess, "run", fake_run), \
                mock.patch.object(r2, "public_length", lambda url, attempts=5: served):
            return r2.upload_one(self.path)

    def test_the_same_bytes_pass_and_name_their_digest(self) -> None:
        line = self.upload_storing(b"the built dmg")
        self.assertIn(hashlib.sha256(b"the built dmg").hexdigest(), line)
        readback = self.calls[-1]
        self.assertEqual(readback[readback.index("--key") + 1], "nightly-next/next/cmux-nightly-next-macos-arm64-200.dmg")

    def test_other_bytes_of_the_same_length_fail(self) -> None:
        stale = b"a stale dmg!!"
        self.assertEqual(len(stale), self.path.stat().st_size)
        with self.assertRaisesRegex(RuntimeError, "SHA-256"):
            self.upload_storing(stale)

    def test_a_short_object_fails(self) -> None:
        with self.assertRaises(RuntimeError):
            self.upload_storing(b"the built")

    def test_a_public_base_serving_another_length_fails(self) -> None:
        with self.assertRaisesRegex(RuntimeError, "serves"):
            self.upload_storing(b"the built dmg", public=3)

    def test_a_transient_public_length_mismatch_does_not_repeat_readback(self) -> None:
        size = self.path.stat().st_size
        digest = r2.file_sha256(self.path)
        key = ENV["NIGHTLY_NEXT_R2_PREFIX"] + self.path.name
        with mock.patch.object(r2.subprocess, "run") as write, \
                mock.patch.object(r2, "stored_digest", return_value=(size, digest)) as readback, \
                mock.patch.object(r2, "public_length", side_effect=[size - 1, size]) as public:
            self.assertIn(self.path.name, r2.upload_one(self.path))
        write.assert_called_once()
        self.assertIn("--write-once", write.call_args.args[0])
        readback.assert_called_once_with(key)
        url = BASE + "/" + self.path.name
        self.assertEqual(public.call_args_list, [mock.call(url), mock.call(url)])

    def test_a_transient_readback_failure_is_retried(self) -> None:
        calls = 0

        def fake_run(args, *rest, **kwargs):
            nonlocal calls
            if "--download-to" in args:
                calls += 1
                if calls == 1:
                    raise subprocess.CalledProcessError(1, args)
                Path(args[args.index("--download-to") + 1]).write_bytes(b"the built dmg")
            return subprocess.CompletedProcess(args, 0)

        with mock.patch.object(r2.subprocess, "run", fake_run), \
                mock.patch.object(r2, "public_length", lambda url, attempts=5: len(b"the built dmg")), \
                mock.patch.dict(os.environ, {"CMUX_R2_VERIFICATION_RETRY_DELAY": "0"}):
            self.assertIn("SHA-256", r2.upload_one(self.path))
        self.assertEqual(calls, 2)

    def upload_proving(self, proof: dict) -> str:
        def fake_run(args, *rest, **kwargs):
            self.calls.append(args)
            if "--proof-to" in args:
                Path(args[args.index("--proof-to") + 1]).write_text(json.dumps(proof), encoding="utf-8")
            if "--download-to" in args:
                Path(args[args.index("--download-to") + 1]).write_bytes(b"the built dmg")
            return subprocess.CompletedProcess(args, 0)

        r2.WRITE_PROOFS.clear()
        self.addCleanup(r2.WRITE_PROOFS.clear)
        with mock.patch.object(r2.subprocess, "run", fake_run), \
                mock.patch.object(r2, "public_length", lambda url, attempts=5: len(b"the built dmg")):
            return r2.upload_one(self.path)

    def test_a_write_r2_checked_byte_for_byte_is_not_read_back(self) -> None:
        digest = hashlib.sha256(b"the built dmg").hexdigest()
        line = self.upload_proving({"sha256": digest, "size": len(b"the built dmg"), "proof": "signed-parts"})
        self.assertIn("R2 signed-parts proof", line)
        self.assertFalse([args for args in self.calls if "--download-to" in args])

    def test_a_proof_of_other_bytes_still_reads_back(self) -> None:
        line = self.upload_proving({"sha256": "0" * 64, "size": len(b"the built dmg"), "proof": "signed-put"})
        self.assertIn("R2 read-back", line)
        self.assertEqual(len([args for args in self.calls if "--download-to" in args]), 1)

    def test_a_failed_readback_fails(self) -> None:
        def fake_run(args, *rest, **kwargs):
            if "--download-to" in args:
                raise subprocess.CalledProcessError(1, args)
            return subprocess.CompletedProcess(args, 0)

        with mock.patch.object(r2.subprocess, "run", fake_run), self.assertRaises(subprocess.CalledProcessError):
            r2.upload_one(self.path)



class DownloadBatchTests(unittest.TestCase):
    def setUp(self) -> None:
        root = tempfile.TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.root = Path(root.name)
        self.dmg = self.root / "cmux-nightly-next-macos-arm64-200.dmg"
        self.signature = self.root / f"{self.dmg.name}.signature.json"
        self.good = self.root / f"{self.dmg.stem}-190.delta"
        self.bad = self.root / f"{self.dmg.stem}-180.delta"
        self.missing = self.root / f"{self.dmg.stem}-170.delta"
        self.carried = "cmux-nightly-next-macos-arm64-199-189.delta"
        self.feeds = [self.root / name for name in ("arm.xml", "legacy.xml")]
        self.files = [self.dmg, self.signature, self.good, self.bad]
        for path in self.files:
            path.write_bytes(b"good")
        for index, path in enumerate(self.feeds):
            bad_base = GH if index == 0 else BASE + "/"
            deltas = [(GH + self.good.name), bad_base + self.bad.name, GH + self.missing.name,
                      BASE + "/" + self.carried]
            block = '<sparkle:deltas>' + ''.join(
                f'<enclosure url="{url}" length="4"/>' for url in deltas
            ) + '</sparkle:deltas>'
            path.write_text(feed((200, GH + self.dmg.name, 4)).replace('</item>', block + '</item>'))
        patcher = mock.patch.dict(os.environ, ENV)
        patcher.start()
        self.addCleanup(patcher.stop)

    def batch(self) -> int:
        args = ["download-batch", "--dmg", str(self.dmg), "--signature", str(self.signature),
                "--delta", str(self.good), "--delta", str(self.bad)]
        for path in self.feeds:
            args.extend(["--feed", str(path)])
        with mock.patch.object(sys, "path", [str(SCRIPT.parent), *sys.path]):
            return r2.main(args)

    def test_uploads_overlap_after_required_write_and_keep_only_verified_current_deltas(self) -> None:
        dmg_written = threading.Event()
        signature_verified = threading.Event()
        delta_started = threading.Event()

        def write(args, *, check):
            name = Path(args[args.index("--file") + 1]).name
            if name == self.dmg.name:
                dmg_written.set()
            elif name == self.good.name:
                self.assertTrue(dmg_written.is_set())
                self.assertTrue(signature_verified.is_set())
                delta_started.set()

        def readback(key):
            name = key.rsplit("/", 1)[-1]
            if name == self.dmg.name:
                self.assertTrue(delta_started.wait(5), "delta uploads should overlap DMG readback")
            return 4, hashlib.sha256(b"evil" if name == self.bad.name else b"good").hexdigest()

        def served(url, attempts=5):
            if url.endswith(self.signature.name):
                signature_verified.set()
            return 4

        with mock.patch.object(r2, "guard_key"), mock.patch.object(r2.subprocess, "run", side_effect=write), \
                mock.patch.object(r2, "stored_digest", side_effect=readback), \
                mock.patch.object(r2, "public_length", side_effect=served) as public_length:
            self.assertEqual(self.batch(), 0)
        self.assertNotIn(BASE + "/" + self.bad.name, [call.args[0] for call in public_length.call_args_list])
        for path in self.feeds:
            urls = [el.attrib["url"] for el in ET.parse(path).iter("enclosure")]
            self.assertEqual(urls, [BASE + "/" + name for name in (self.dmg.name, self.good.name, self.carried)])

    def test_all_delta_uploads_can_overlap_required_dmg_readback(self) -> None:
        # One worker verifies the large DMG while both delta writes use the
        # upload path. The previous two-worker pool serialized one delta.
        overlap = threading.Barrier(3, timeout=5)
        dmg_written = threading.Event()
        signature_verified = threading.Event()

        def write(args, *, check):
            name = Path(args[args.index("--file") + 1]).name
            if name == self.dmg.name:
                dmg_written.set()
            elif name in {self.good.name, self.bad.name}:
                self.assertTrue(dmg_written.is_set())
                self.assertTrue(signature_verified.is_set())
                overlap.wait()

        def readback(key):
            if key.endswith("/" + self.dmg.name):
                overlap.wait()
            return 4, hashlib.sha256(b"good").hexdigest()

        def served(url, attempts=5):
            if url.endswith(self.signature.name):
                signature_verified.set()
            return 4

        with mock.patch.object(r2, "guard_key"), mock.patch.object(r2.subprocess, "run", side_effect=write), \
                mock.patch.object(r2, "stored_digest", side_effect=readback), \
                mock.patch.object(r2, "public_length", side_effect=served):
            self.assertEqual(self.batch(), 0)
        for path in self.feeds:
            urls = [el.attrib["url"] for el in ET.parse(path).iter("enclosure")]
            self.assertEqual(urls, [BASE + "/" + name for name in
                                    (self.dmg.name, self.good.name, self.bad.name, self.carried)])

    def test_required_write_and_readback_failures_leave_feeds_unchanged(self) -> None:
        original = [path.read_bytes() for path in self.feeds]
        for asset in (self.dmg, self.signature):
            for stage in ("write", "readback"):
                with self.subTest(asset=asset.name, stage=stage):
                    def write(args, *, check):
                        path = Path(args[args.index("--file") + 1])
                        if stage == "write" and path == asset:
                            raise subprocess.CalledProcessError(9, args)

                    def readback(key):
                        wrong = stage == "readback" and key.endswith("/" + asset.name)
                        return 4, hashlib.sha256(b"evil" if wrong else b"good").hexdigest()

                    with mock.patch.object(r2, "guard_key"), \
                            mock.patch.object(r2.subprocess, "run", side_effect=write) as writes, \
                            mock.patch.object(r2, "stored_digest", side_effect=readback), \
                            mock.patch.object(r2, "public_length", return_value=4):
                        self.assertEqual(self.batch(), 1)
                    if stage == "write" or asset == self.signature:
                        self.assertEqual(writes.call_count, 2)
                    self.assertEqual([path.read_bytes() for path in self.feeds], original)

    def test_dmg_local_hash_overlaps_dmg_write_in_download_batch(self) -> None:
        overlap = threading.Barrier(2, timeout=5)
        hash_calls: list[str] = []
        orig_sha = r2.file_sha256

        def counting_sha(path: Path) -> str:
            hash_calls.append(path.name)
            if path == self.dmg:
                overlap.wait()
            return orig_sha(path)

        def write(args, *, check):
            name = Path(args[args.index("--file") + 1]).name
            if name == self.dmg.name:
                overlap.wait()

        with mock.patch.object(r2, "guard_key"), \
                mock.patch.object(r2, "file_sha256", side_effect=counting_sha), \
                mock.patch.object(r2.subprocess, "run", side_effect=write), \
                mock.patch.object(r2, "stored_digest", return_value=(4, hashlib.sha256(b"good").hexdigest())), \
                mock.patch.object(r2, "public_length", return_value=4):
            self.assertEqual(self.batch(), 0)
        self.assertEqual(hash_calls.count(self.dmg.name), 1)

    def test_compiled_artifact_source_and_signed_notes_fetch_in_parallel(self) -> None:
        prov_barrier = threading.Barrier(3, timeout=5)
        sha = "a" * 40
        run_id = 123456
        attempt = 1

        def fake_prov(path: str, token: str) -> dict:
            prov_barrier.wait()
            if path.endswith(f"/attempts/{attempt}"):
                return {
                    "id": run_id,
                    "run_attempt": attempt,
                    "head_sha": sha,
                    "head_branch": "nightly-next",
                    "event": "push",
                    "path": ".github/workflows/nightly.yml",
                    "repository": {"full_name": "manaflow-ai/cmux", "id": 7},
                    "head_repository": {"full_name": "manaflow-ai/cmux"},
                }
            if "/jobs?" in path:
                return {
                    "total_count": 1,
                    "jobs": [{
                        "name": "build-nightly-app",
                        "run_attempt": attempt,
                        "conclusion": "success",
                        "started_at": "2026-12-29T00:00:00Z",
                        "completed_at": "2026-12-29T01:00:00Z",
                    }],
                }
            return {
                "total_count": 1,
                "artifacts": [{
                    "id": 9,
                    "name": f"nightly-next-dsyms-{sha}",
                    "expired": False,
                    "created_at": "2026-12-29T00:30:00Z",
                    "digest": "sha256:" + "b" * 64,
                    "workflow_run": {
                        "id": run_id,
                        "head_sha": sha,
                        "head_branch": "nightly-next",
                        "repository_id": 7,
                        "head_repository_id": 7,
                    },
                }],
            }

        with mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "manaflow-ai/cmux", "NIGHTLY_NEXT_PROVENANCE_TOKEN": "tok"}), \
                mock.patch.object(r2, "provenance_json", side_effect=fake_prov):
            self.assertEqual(r2.compiled_artifact_source(int(f"{run_id}{attempt:02d}")), sha)

        notes_barrier = threading.Barrier(2, timeout=5)
        notes_payload = json.dumps({"build": "200", "head": sha}).encode()

        def fake_pool_request(req, timeout, raise_errors=True):
            notes_barrier.wait()
            if req.full_url.endswith(".json"):
                return 200, notes_payload, {}
            return 200, b"sig-bytes", {}

        with mock.patch.dict(os.environ, {"NIGHTLY_NEXT_FEED_BASE": BASE, "NIGHTLY_NEXT_CONTENT_PUBLIC_KEY": "pk"}), \
                mock.patch.object(r2._HTTP_POOL, "request", side_effect=fake_pool_request), \
                mock.patch.object(r2.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "", "")):
            self.assertEqual(r2.signed_notes_source(200), sha)


class GitHubBlockedSourceOrderTests(unittest.TestCase):
    """RFD 0265 (GitHub Zero): the feed CAS orders sources from the host's git mirror.

    GitHub is blocked here: a fake gh that records each call and fails, no token and a
    dead proxy, so any fall-through to api.github.com fails the test.
    """

    @classmethod
    def setUpClass(cls) -> None:
        cls._tmp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls._tmp.cleanup)
        root = Path(cls._tmp.name)
        cls.mirror = root / "cmux.git"
        work = root / "work"
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com",
               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.com"}

        def git(*args: str, cwd: Path = work) -> str:
            return subprocess.run(["git", "-c", "commit.gpgsign=false", *args], cwd=cwd, env=env, check=True,
                                  capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL).stdout.strip()

        work.mkdir()
        git("init", "-q", "-b", "main")
        git("commit", "-q", "--allow-empty", "-m", "a")
        cls.a = git("rev-parse", "HEAD")
        git("commit", "-q", "--allow-empty", "-m", "b")
        cls.b = git("rev-parse", "HEAD")
        git("checkout", "-q", "-b", "side", cls.a)
        git("commit", "-q", "--allow-empty", "-m", "c")
        cls.c = git("rev-parse", "HEAD")
        git("clone", "-q", "--bare", str(work), str(cls.mirror), cwd=root)
        (cls.mirror / "glaeda-verified").touch()
        cls._bin_dir = root / "bin"
        cls._bin_dir.mkdir()
        cls.gh_log = root / "gh-calls"
        (cls._bin_dir / "gh").write_text(f'#!/bin/sh\necho "$@" >> {cls.gh_log}\nexit 1\n')
        (cls._bin_dir / "gh").chmod(0o755)

    def setUp(self) -> None:
        self.gh_log.unlink(missing_ok=True)
        (self.mirror / "glaeda-repair-pending").unlink(missing_ok=True)
        blocked = {k: v for k, v in os.environ.items() if k not in {"GH_TOKEN", "GITHUB_TOKEN"}}
        blocked.update({"PATH": f"{self._bin_dir}{os.pathsep}{os.environ['PATH']}",
                        "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                        "NIGHTLY_NEXT_SOURCE_MIRRORS": str(self.mirror),
                        "https_proxy": "http://127.0.0.1:9", "HTTPS_PROXY": "http://127.0.0.1:9"})
        patcher = mock.patch.dict(os.environ, blocked, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_order_comes_from_the_mirror_with_github_blocked(self) -> None:
        self.assertTrue(r2.source_order(self.a, self.b))   # ahead
        self.assertTrue(r2.source_order(self.b, self.b))   # identical
        self.assertFalse(r2.source_order(self.b, self.a))  # behind
        self.assertFalse(r2.source_order(self.b, self.c))  # diverged
        self.assertFalse(self.gh_log.exists(), "source_order called GitHub")

    def test_an_unready_mirror_is_not_trusted(self) -> None:
        pending = self.mirror / "glaeda-repair-pending"
        pending.touch()
        self.addCleanup(pending.unlink, True)
        with self.assertRaises(RuntimeError):
            r2.source_order(self.a, self.b)

    def test_a_commit_the_mirror_lacks_falls_back_to_github(self) -> None:
        os.environ["GH_TOKEN"] = "placeholder"  # reaches the (blocked) fake gh
        with self.assertRaises(RuntimeError):
            r2.source_order(self.a, "d" * 40)
        self.assertTrue(self.gh_log.exists(), "the fallback is GitHub's compare")

    def test_a_non_sha_never_reaches_git(self) -> None:
        self.assertIsNone(r2.mirror_source_order("--output=/tmp/x", self.b))


def _available_cpus():
    import os as _os
    from pathlib import Path as _Path
    try:
        cpus = len(_os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = _os.cpu_count() or 1
    try:
        raw = _Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(_Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(_Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_unit(item):
    cls_name, method_names = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(m) for m in method_names])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(grouped_classes=(), priority_classes=()):
    import multiprocessing as _mp
    import time as _time
    t0 = _time.monotonic()
    loader = unittest.defaultTestLoader
    grouped_set = set(grouped_classes)
    prio_rank = {c: i for i, c in enumerate(priority_classes)}
    units = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            methods = list(loader.getTestCaseNames(obj))
            if not methods:
                continue
            if obj.__name__ in grouped_set:
                units.append((prio_rank.get(obj.__name__, 999), obj.__name__, tuple(methods)))
            else:
                for m in methods:
                    units.append((prio_rank.get(obj.__name__, 999), obj.__name__, (m,)))
    units.sort(key=lambda row: (row[0], row[1], row[2]))
    work = [(cls_name, methods) for _, cls_name, methods in units]
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0
    ctx = _mp.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        outcomes = list(pool.imap_unordered(_run_one_parallel_unit, work, chunksize=1))
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite unit tests
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite unit tests
    total_run = sum(r[0] for r in outcomes)
    all_failures = [x for r in outcomes for x in r[1]]
    all_errors = [x for r in outcomes for x in r[2]]
    total_skipped = sum(r[3] for r in outcomes)
    total_xfail = sum(r[4] for r in outcomes)
    total_xpass = sum(r[5] for r in outcomes)
    elapsed = _time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    import multiprocessing as _mp, os as _os, threading as _th
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and _os.environ.get("TEST_PUBLISH_NIGHTLY_NEXT_R2_SERIAL") != "1"
        and _available_cpus() > 1
        and _th.active_count() == 1
        and not _mp.current_process().daemon
        and "fork" in _mp.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(grouped_classes=('GitHubBlockedSourceOrderTests',), priority_classes=('GitHubBlockedSourceOrderTests', 'SignatureTests', 'WriteFeedTests', 'PublicationBoundaryTests')))
    unittest.main(verbosity=2)
