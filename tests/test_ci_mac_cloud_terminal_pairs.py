#!/usr/bin/env python3
"""The terminal-host cells of scripts/ci/mac_cloud_pairs.py (RFD 0247: the shipped Mac app's terminal-host client
against HEAD cmux-tui on the Cloud machine build, and the reverse). Every shipped build meets HEAD and HEAD meets the
channel as cmux-tui, the lines keep the "<verdict> <direction>: " prefix the channel point step holds on, and a real
cell runs against a fake cmux-tui pair: a terminal read back passes, a missing marker is red, and a client that
refuses the carrier route is unjudged, never a pass (RFD 0247 goal 6)."""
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

READY = hasattr(pairs, "run_terminal_cell")
WHY = "the laid runner has no terminal-host cells yet (cmux-infra ci-stable lays scripts/ci/mac_cloud_pairs.py)"

HEAD, NIGHTLY, STABLE, CHANNEL = "a" * 40, "b" * 40, "c" * 40, "d" * 40
GATE = r"^(pass|red|unjudged) (forward|reverse): "  # what cmux-machine-channel-point.sh's pairs gate reads

# A fake cmux-tui: `server start` listens on its --remote-ws port; `remote connect` serves the JSON-lines socket
# (identify, create-workspace, create-terminal, read-screen, close-*). The runner gives it a scrubbed environment, so
# its knobs are words in cmux-tui.cfg beside it: "blank" never shows the marker, "nocarrier" refuses --carrier as an
# old build would.
FAKE = r'''#!/usr/bin/env python3
import json, os, re, socket, sys, time
args = sys.argv[1:]
cfg = open(os.path.join(os.path.dirname(os.path.realpath(sys.argv[0])), "cmux-tui.cfg")).read().split()
if args[:2] == ["server", "start"]:
    host, port = args[args.index("--remote-ws") + 1].rsplit(":", 1)
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind((host, int(port))); s.listen()
    while True:
        s.accept()
if args[:2] == ["remote", "connect"]:
    if "--carrier" in args and "nocarrier" in cfg:
        print("error: unexpected argument '--carrier' found", file=sys.stderr); sys.exit(2)
    path = args[args.index("--local-socket") + 1]
    time.sleep(0.3)
    s = socket.socket(socket.AF_UNIX); s.bind(path); s.listen()
    marker = ""
    while True:
        c, _ = s.accept(); f = c.makefile("rwb")
        for line in f:
            req = json.loads(line); cmd = req["cmd"]; data = {}
            if cmd == "identify":
                data = {"app": "cmux-tui", "build_commit": "fffffffffff", "session": "cloud", "protocol": 5}
            elif cmd == "create-workspace":
                data = {"key": "w1"}
            elif cmd == "create-terminal":
                marker = re.search(r"(pair-[0-9a-f]+)", " ".join(req["argv"])).group(1)
                data = {"surface": 7, "terminal_id": 9}
            elif cmd == "read-screen":
                data = {"text": "" if "blank" in cfg else f"$ {marker}-up\n"}
            f.write((json.dumps({"id": req["id"], "ok": True, "data": data}) + "\n").encode()); f.flush()
'''


def channel_file(commit: str) -> bytes:
    payload = {"commit": commit, "targets": {pairs.TARGET: {"cmux-tui": {
        "url": f"{pairs.FILES}/{commit}/machine/{pairs.SERVER_NAME}", "sha256": "e" * 64}}}}
    return json.dumps({"payload": base64.b64encode(json.dumps(payload).encode()).decode()}).encode()


@unittest.skipUnless(READY, WHY)
class Plan(unittest.TestCase):
    def test_every_shipped_build_meets_head_and_head_meets_the_channel_as_cmux_tui(self):
        ran = []

        def fake_run(cell, work, index):
            ran.append((cell.kind, cell.direction, cell.client.label, cell.server.label,
                        Path(cell.client.binary).name))
            cell.ok, cell.link_ms, cell.read_ms, cell.remote_build = True, 5, 6, "x"
            return cell

        def fake_resolve(side, name, work, url=None, sha256=None):
            if not (side.binary or side.problem):
                side.binary = f"/bin/{name}-{side.commit}"
            return side

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(pairs.skew, "shipped_builds",
                                  side_effect=lambda feed, notes: {"N": [(2, NIGHTLY)], "S": [(1, STABLE)]}[feed]), \
                mock.patch.object(pairs, "fetch_bytes", return_value=channel_file(CHANNEL)), \
                mock.patch.object(pairs, "resolve", side_effect=fake_resolve), \
                mock.patch.object(pairs, "named", side_effect=lambda binary, work, label, name: f"/l/{name}"), \
                mock.patch.object(pairs, "run_cell", side_effect=fake_run):
            out = Path(tmp) / "out.txt"
            rc = pairs.main(["--head", HEAD, "--work", tmp, "--nightly-feed", "N", "--stable-feed", "S",
                             "--out", str(out), "--kinds", "terminal"])
            text = out.read_text()
        self.assertEqual(rc, 0)
        self.assertEqual(ran, [
            ("terminal", "forward", f"nightly {NIGHTLY[:11]}", f"HEAD {HEAD[:11]}", "cmux-tui"),
            ("terminal", "forward", f"stable {STABLE[:11]}", f"HEAD {HEAD[:11]}", "cmux-tui"),
            ("terminal", "reverse", f"HEAD {HEAD[:11]}", f"channel {CHANNEL[:11]}", "cmux-tui"),
        ])
        self.assertIn(f"pass forward: terminal Mac nightly {NIGHTLY[:11]} -> Cloud HEAD {HEAD[:11]} "
                      f"(linked in 5 ms, terminal read back in 6 ms, remote build x)", text)

    def test_an_unknown_kind_is_refused(self):
        with self.assertRaises(SystemExit):
            pairs.main(["--head", HEAD, "--work", "/tmp", "--kinds", "ssh"])


@unittest.skipUnless(READY, WHY)
class Wrapper(unittest.TestCase):
    """The runner defaults to acpmux cells only; the workflow's wrapper asks for both kinds."""

    def test_the_runner_defaults_to_acpmux(self):
        kinds = []

        def fake_run(cell, work, index):
            kinds.append(cell.kind)
            cell.ok, cell.link_ms, cell.remote_build = True, 5, "x"
            return cell

        with tempfile.TemporaryDirectory() as tmp, \
                mock.patch.object(pairs.skew, "shipped_builds", return_value=[(1, NIGHTLY)]), \
                mock.patch.object(pairs, "fetch_bytes", return_value=channel_file(CHANNEL)), \
                mock.patch.object(pairs, "resolve", side_effect=lambda side, *a, **k: side), \
                mock.patch.object(pairs, "as_acpmux", side_effect=lambda binary, work, label: "/l/acpmux"), \
                mock.patch.object(pairs, "named", side_effect=lambda binary, work, label, name: f"/l/{name}"), \
                mock.patch.object(pairs, "run_cell", side_effect=fake_run):
            pairs.main(["--head", HEAD, "--work", tmp, "--nightly-feed", "N", "--stable-feed", "S",
                        "--out", str(Path(tmp) / "out.txt")])
        self.assertTrue(kinds)
        self.assertEqual(set(kinds), {"acpmux"})

    def test_the_wrapper_runs_both_kinds(self):
        wrapper = ROOT / "scripts" / "ci" / "mac-cloud-pair-skew.sh"
        if not wrapper.exists():
            self.skipTest("scripts/ci/mac-cloud-pair-skew.sh is laid from cmux-infra ci-stable in CI")
        self.assertRegex(wrapper.read_text(), r"mac_cloud_pairs\.py[^\n]*\\\n[^\n]*--kinds acpmux,terminal")


@unittest.skipUnless(READY, WHY)
class TerminalCell(unittest.TestCase):
    """run_terminal_cell against real child processes: only the cmux-tui binary is faked."""

    def run_cell(self, cfg: str) -> pairs.Cell:
        with tempfile.TemporaryDirectory() as tmp:
            fake = Path(tmp) / "cmux-tui"
            fake.write_text(FAKE)
            fake.chmod(0o755)
            (Path(tmp) / "cmux-tui.cfg").write_text(cfg)
            client = pairs.Side("nightly x", NIGHTLY, binary=str(fake))
            server = pairs.Side("HEAD y", HEAD, binary=str(fake))
            cell = pairs.Cell("forward", client, server, kind="terminal")
            with mock.patch.object(pairs, "LINK_S", 8.0), mock.patch.object(pairs, "SCREEN_S", 2.0):
                return pairs.run_cell(cell, str(Path(tmp) / "w"), 0)

    def test_a_terminal_read_back_through_the_link_passes(self):
        cell = self.run_cell("")
        self.assertTrue(cell.ok, cell.reason)
        self.assertEqual(cell.remote_build, "fffffffffff")
        self.assertIsNotNone(cell.read_ms)
        self.assertRegex(cell.line(), GATE + r"terminal Mac nightly x -> Cloud HEAD y \(linked in \d+ ms")

    def test_a_marker_never_read_back_is_red(self):
        cell = self.run_cell("blank")
        self.assertFalse(cell.ok or cell.unjudged)
        self.assertIn("marker was not read back", cell.reason)
        self.assertRegex(cell.line(), r"^red forward: terminal ")

    def test_a_client_without_the_carrier_route_is_unjudged_not_a_pass(self):
        cell = self.run_cell("nocarrier")
        self.assertFalse(cell.ok)
        self.assertTrue(cell.unjudged, cell.reason)
        self.assertIn("refused the carrier route", cell.reason)
        self.assertRegex(cell.line(), r"^unjudged forward: terminal ")


if __name__ == "__main__":
    unittest.main()
