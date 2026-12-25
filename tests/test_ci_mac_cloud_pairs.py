#!/usr/bin/env python3
"""scripts/ci/mac_cloud_pairs.py without binaries or network: every cell is planned (each shipped Mac build against
HEAD, HEAD against the channel), a build that cannot resolve is unjudged and named, apart from red (RFD 0247 goal 6), the verdict file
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
    def run_main(self, builds, channel=channel_file(CHANNEL), published=lambda commit, name: True, raises=None, link=None):
        """main() with the feeds, channel and downloads faked; every cell that can run passes."""
        ran = []

        def fake_run(cell, work, index):
            ran.append((cell.direction, cell.client.label, cell.server.label))
            if raises:
                raise raises
            if not cell.client.problem and not cell.server.problem:
                if link:
                    return link(cell, work, index)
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
            # The acpmux cells; the terminal-host cells are planned in test_ci_mac_cloud_terminal_pairs.py.
            kinds = ["--kinds", "acpmux"] if hasattr(pairs, "KINDS") else []
            rc = pairs.main(["--head", HEAD, "--work", tmp, "--nightly-feed", "N", "--stable-feed", "S",
                             "--out", str(out), "--json", str(receipt), *kinds])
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

    def test_a_build_with_no_binary_is_unjudged_and_named(self):
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                            published=lambda commit, name: commit != STABLE)
        self.assertEqual(rc, 3)
        self.assertEqual(out.splitlines()[0], f"commit {HEAD} rc 3")
        missing = [cell for cell in receipt["cells"] if not cell["ok"]]
        self.assertEqual([(cell["client"], cell["unjudged"]) for cell in missing], [(f"stable {STABLE[:11]}", True)])
        self.assertIn("names no", missing[0]["reason"])
        self.assertIn(f"unjudged forward: Mac stable {STABLE[:11]}", out)
        self.assertNotIn("\nred ", out)

    def test_unpublished_builds_are_unjudged_apart_from_a_pair_that_did_not_link(self):
        # The 2026-12-16 live receipt (cmux-ci job 44e6489d, three rounds): 3 pairs linked, and 3 shipped builds had
        # no published Linux binary. Those 3 are not a pass and not a link failure: unjudged, counted apart, rc 3.
        # A pair that ran and did not link stays red and wins: rc 1.
        unpublished = {STABLE}
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                            published=lambda commit, name: commit not in unpublished)
        self.assertEqual(rc, 3)
        self.assertEqual([(c["ok"], c["unjudged"]) for c in receipt["cells"]], [(True, False), (False, True), (True, False)])
        self.assertRegex(out, r"mac-cloud pairs: 0 red, 1 unjudged, 2 pass of 3 cell\(s\)")

        def link(cell, work, index):
            cell.ok = cell.client.label.startswith("HEAD")
            if not cell.ok:
                cell.reason = "the link was not connected in 30 s (last state idle)"
            else:
                cell.link_ms, cell.remote_build = 9, "x"
            return cell
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                            published=lambda commit, name: commit not in unpublished, link=link)
        self.assertEqual(rc, 1)
        self.assertIn(f"red forward: Mac nightly {NIGHTLY[:11]}", out)
        self.assertIn(f"unjudged forward: Mac stable {STABLE[:11]}", out)
        self.assertRegex(out, r"mac-cloud pairs: 1 red, 1 unjudged, 1 pass of 3 cell\(s\)")

    def test_an_unresolved_commit_is_unjudged(self):
        rc, _, out, _ = self.run_main({"N": [(2, NIGHTLY)], "S": [(7, None)]})
        self.assertEqual(rc, 3)
        self.assertIn("stable build 7", out)
        self.assertIn("no sourceCommit", out)

    def test_an_unreadable_feed_is_unjudged_not_skipped(self):
        rc, _, out, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": None})
        self.assertEqual(rc, 3)
        self.assertEqual(receipt["unread"], ["no stable build could be read from S"])
        self.assertIn("unjudged window: no stable build could be read from S", out)

    def test_an_unreadable_channel_leaves_the_reverse_cell_unjudged(self):
        rc, _, out, _ = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]}, channel=b"not json")
        self.assertEqual(rc, 3)
        self.assertIn("unjudged reverse: Mac HEAD", out)

    def test_head_without_a_published_build_leaves_every_cell_unjudged(self):
        rc, _, _, receipt = self.run_main({"N": [(2, NIGHTLY)], "S": [(1, STABLE)]},
                                          published=lambda commit, name: commit != HEAD)
        self.assertEqual(rc, 3)
        self.assertTrue(all(cell["unjudged"] and not cell["ok"] for cell in receipt["cells"]))


    def test_a_pair_the_runner_breaks_on_is_unjudged_not_a_lost_verdict(self):
        # 2026-12-16, the first live run (cmux-ci job 02fc8e1a): one cell's TypeError ended the runner with no
        # verdict at all. Now that cell is unjudged with its reason (the point step warns) and the rest still run.
        rc, ran, out, receipt = self.run_main({"N": [(2, NIGHTLY)]}, raises=TypeError("boom"))
        self.assertEqual((rc, len(ran)), (3, 2))
        self.assertEqual(out.splitlines()[0], f"commit {HEAD} rc 3")
        self.assertTrue(all(" has no result: " in cell["reason"] and "TypeError: boom" in cell["reason"]
                            for cell in receipt["cells"]))


class DaemonReady(unittest.TestCase):
    """The ready line read from a real child process: nothing faked between the pipe and wait_ready."""

    def daemon(self, tmp: str, body: str) -> pairs.Daemon:
        script = Path(tmp) / "acpmux"
        script.write_text("#!/bin/sh\n" + body)
        script.chmod(0o755)
        return pairs.Daemon(str(script), str(Path(tmp) / "home"), listen=True, token="t")

    def test_a_ready_line_after_a_pause_and_a_log_line_is_read(self):
        # 2026-12-16: a non-blocking text pipe raised TypeError on Linux when the daemon had printed nothing yet.
        with tempfile.TemporaryDirectory() as tmp:
            daemon = self.daemon(tmp, 'sleep 0.3; echo "WARN starting"; sleep 0.2;'
                                      ' echo \'{"ready":true,"listen":"127.0.0.1:4"}\'; sleep 30\n')
            try:
                self.assertIsNone(daemon.wait_ready())
                self.assertEqual(daemon.ready["listen"], "127.0.0.1:4")
            finally:
                daemon.stop()

    def test_a_daemon_that_exits_before_ready_is_named(self):
        with tempfile.TemporaryDirectory() as tmp:
            daemon = self.daemon(tmp, 'echo "bad flag" >&2; exit 3\n')
            try:
                problem = daemon.wait_ready()
            finally:
                daemon.stop()
            self.assertIn("exited 3 before ready", problem or "")
            self.assertIn("bad flag", problem or "")


class LinkNeedsAUse(unittest.TestCase):
    """2026-12-16, cmux-ci jobs b6175d98 and f7d94496: a saved peer is dialed only when something uses it, and
    `machine ls` never does (cmux-tui peer_demand.rs), so every pair with a 4c81d30 client read `idle` for 30 s.
    A fake acpmux whose link connects only after `machine status`: the runner must ask, not just list."""

    FAKE = """#!/bin/sh
dir="$(dirname "$0")"
case "$1 $2" in
  "daemon run") echo '{"ready":true,"listen":"127.0.0.1:9"}'; exec sleep 30 ;;
  "machine add") exit 0 ;;
  "machine status") touch "$dir/used"; echo '[{"name":"cloud","state":"connected","reachable":true,"build":"b"}]' ;;
  "machine ls") if [ -f "$dir/used" ]; then s=connected; else s=idle; fi
    echo "{\\"peers\\":[{\\"name\\":\\"cloud\\",\\"state\\":\\"$s\\",\\"remoteBuild\\":\\"b\\"}]}" ;;
esac
"""

    def cell(self, tmp: str) -> pairs.Cell:
        sides = []
        for role in ("client", "server"):
            folder = Path(tmp) / role
            folder.mkdir()
            script = folder / "acpmux"
            script.write_text(self.FAKE)
            script.chmod(0o755)
            sides.append(pairs.Side(role, "f" * 40, binary=str(script)))
        return pairs.Cell("forward", sides[0], sides[1])

    def test_listing_alone_never_links_and_the_runner_asks_for_the_machine(self):
        with tempfile.TemporaryDirectory() as tmp:
            cell = self.cell(tmp)
            with mock.patch.object(pairs, "LINK_S", 3), \
                    mock.patch.object(pairs.Daemon, "cli", autospec=True,
                                      side_effect=lambda self, *args, timeout=20: pairs.subprocess.run(
                                          [self.acpmux, *args], env=self.env, capture_output=True, text=True,
                                          timeout=timeout) if args[:2] != ("machine", "status") else
                                      pairs.subprocess.CompletedProcess(args, 0, "", "")):
                listed_only = RUN_CELL(cell, str(Path(tmp) / "w1"), 0)
            self.assertFalse(listed_only.ok)
            self.assertIn("last state idle", listed_only.reason)

            cell = pairs.Cell("forward", cell.client, cell.server)
            asked = RUN_CELL(cell, str(Path(tmp) / "w2"), 1)
            self.assertTrue(asked.ok, asked.reason)
            self.assertEqual(asked.remote_build, "b")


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
