#!/usr/bin/env python3
"""scripts/ci/mac_cloud_pairs.py without binaries or network: every cell is planned (each shipped Mac build against
HEAD, HEAD against the channel), a build that cannot resolve is red and named (RFD 0247 goal 6), the verdict file
leads with the line cmux-machine-channel-point.sh reads, and `machine ls --json` is read in any shape."""
from __future__ import annotations

import base64
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import mac_cloud_pairs as pairs  # noqa: E402

RUN_CELL = pairs.run_cell  # the real one, for the red path (it needs no daemon there)

HEAD = "a" * 40
NIGHTLY = "b" * 40
STABLE = "c" * 40
CHANNEL = "d" * 40


def channel_file(commit: str) -> bytes:
    payload = {"commit": commit, "targets": {pairs.TARGET: {"cmux-tui": {
        "url": f"{pairs.FILES}/{commit}/machine/{pairs.SERVER_NAME}", "sha256": "e" * 64}}}}
    return json.dumps({"payload": base64.b64encode(json.dumps(payload).encode()).decode()}).encode()


class Plan(unittest.TestCase):
    def run_main(self, builds, channel=channel_file(CHANNEL), published=lambda commit, name: True):
        """main() with the feeds, channel and downloads faked; every cell that can run passes."""
        ran = []

        def fake_run(cell, work, index):
            ran.append((cell.direction, cell.client.label, cell.server.label))
            if not cell.client.problem and not cell.server.problem:
                cell.ok, cell.link_ms, cell.remote_build = True, 5, "x"
            else:
                RUN_CELL(cell, work, index)
            return cell

        def fake_resolve(side, name, work, url=None, sha256=None):
            if side.binary or side.problem:
                return side
            if not side.commit:
                side.problem = "its commit could not be resolved"
            elif not published(side.commit, name):
                side.problem = f"cmux-tui/{side.commit[:11]}/manifest.json names no {name}"
            else:
                side.binary = f"/bin/{name}-{side.commit}"
            return side

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(pairs.skew, "shipped_builds", side_effect=lambda feed, notes: builds.get(feed)), \
                mock.patch.object(pairs, "fetch_bytes", return_value=channel), \
                mock.patch.object(pairs, "resolve", side_effect=fake_resolve), \
                mock.patch.object(pairs, "as_acpmux", side_effect=lambda binary, work, label: binary), \
                mock.patch.object(pairs, "run_cell", side_effect=fake_run):
            out, receipt = Path(tmp) / "out.txt", Path(tmp) / "r.json"
            rc = pairs.main(["--head", HEAD, "--work", tmp, "--nightly-feed", "N", "--stable-feed", "S",
                             "--out", str(out), "--json", str(receipt)])
            return rc, ran, out.read_text(), json.loads(receipt.read_text())

    def test_every_shipped_build_meets_head_and_head_meets_the_channel(self):
        rc, ran, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]})
        self.assertEqual(rc, 0)
        self.assertEqual(ran, [
            ("forward", f"nightly {NIGHTLY[:11]}", f"HEAD {HEAD[:11]}"),
            ("forward", f"stable {STABLE[:11]}", f"HEAD {HEAD[:11]}"),
            ("reverse", f"HEAD {HEAD[:11]}", f"channel {CHANNEL[:11]}"),
        ])
        self.assertEqual(out.splitlines()[0], f"commit {HEAD} rc 0")
        self.assertTrue(all(cell["ok"] for cell in receipt["cells"]))

    def test_one_commit_shipped_twice_is_one_cell(self):
        rc, ran, _, _ = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, NIGHTLY)]})
        self.assertEqual((rc, len(ran)), (0, 2))

    def test_a_build_with_no_binary_is_red_and_named(self):
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                            published=lambda commit, name: commit != STABLE)
        self.assertEqual(rc, 1)
        self.assertEqual(out.splitlines()[0], f"commit {HEAD} rc 1")
        red = [cell for cell in receipt["cells"] if not cell["ok"]]
        self.assertEqual([cell["client"] for cell in red], [f"stable {STABLE[:11]}"])
        self.assertIn("names no", red[0]["reason"])
        self.assertIn(f"red forward: Mac stable {STABLE[:11]}", out)

    def test_an_unresolved_commit_is_red(self):
        rc, _, out, _ = self.run_main({"N": [(2, NIGHTLY)], "S": [(7, None)]})
        self.assertEqual(rc, 1)
        self.assertIn("stable build 7", out)
        self.assertIn("no sourceCommit", out)

    def test_an_unreadable_feed_is_red_not_skipped(self):
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": None})
        self.assertEqual(rc, 1)
        self.assertEqual(receipt["unread"], ["no stable build could be read from S"])
        self.assertIn("red window: no stable build could be read from S", out)

    def test_an_unreadable_channel_reds_the_reverse_cell(self):
        rc, _, out, _ = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]}, channel=b"not json")
        self.assertEqual(rc, 1)
        self.assertIn("red reverse: Mac HEAD", out)

    def test_head_without_a_published_build_reds_every_cell(self):
        rc, _, _, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                          published=lambda commit, name: commit != HEAD)
        self.assertEqual(rc, 1)
        self.assertFalse(any(cell["ok"] for cell in receipt["cells"]))


class PeerState(unittest.TestCase):
    def test_finds_the_peer_in_any_shape(self):
        row = {"name": "cloud", "state": "connected", "remoteBuild": "abc"}
        for listing in ({"peers": [row]}, [row], {"hosts": {"list": [{"name": "local"}, row]}}):
            self.assertEqual(pairs.peer_state(listing, "cloud"), row)
        self.assertIsNone(pairs.peer_state({"peers": [{"name": "other", "state": "connected"}]}, "cloud"))


class Download(unittest.TestCase):
    def test_a_wrong_hash_is_refused_and_not_kept(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "src"
            src.write_bytes(b"binary")
            dest = Path(tmp) / "dest"
            problem = pairs.download(src.as_uri(), "0" * 64, str(dest))
            self.assertIn("does not match", problem or "")
            self.assertFalse(dest.exists())
            good = pairs.sha256_file(str(src))
            self.assertIsNone(pairs.download(src.as_uri(), good, str(dest)))
            self.assertEqual(dest.read_bytes(), b"binary")


if __name__ == "__main__":
    unittest.main()
