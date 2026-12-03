#!/usr/bin/env python3
"""The grid parity leg's comparison (scripts/ci/ios_grid_parity.py): what counts as the phone showing the Mac's grid."""

import importlib.util
import os
import socket
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
SPEC = importlib.util.spec_from_file_location("ios_grid_parity", ROOT / "scripts/ci/ios_grid_parity.py")
PARITY = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PARITY)


def grid(cols, rows, lines, fg="#d8d9da", bg="#131415"):
    return {"size": {"cols": cols, "rows": rows}, "default_fg": fg, "default_bg": bg,
            "rows": [{"row": i, "runs": runs} for i, runs in enumerate(lines)]}


RED = [{"text": "red ", "fg": "#ff0000", "bg": None, "attrs": 1}, {"text": "ok", "fg": None, "bg": None, "attrs": 0}]


class GridParityTests(unittest.TestCase):
    def test_the_same_grid_matches(self):
        mac = grid(8, 2, [RED, [{"text": "$ ", "fg": None, "bg": None, "attrs": 0}]])
        result = PARITY.compare(mac, grid(8, 2, [RED, [{"text": "$", "fg": None, "bg": None, "attrs": 0}]]))
        self.assertTrue(result["ok"], result)
        self.assertEqual(result["cells"]["compared"], 16)

    def test_a_phone_sized_rewrap_is_not_the_mac_grid(self):
        # The projection: the phone re-wraps the Mac's 72 columns at its own 45.
        result = PARITY.compare(grid(72, 38, [RED]), grid(45, 38, [RED]))
        self.assertFalse(result["size"]["ok"])
        self.assertFalse(result["ok"])

    def test_a_color_the_phone_lost_fails_the_cell(self):
        plain = [{"text": "red ", "fg": None, "bg": None, "attrs": 1}, {"text": "ok", "fg": None, "bg": None, "attrs": 0}]
        result = PARITY.compare(grid(8, 1, [RED]), grid(8, 1, [plain]))
        self.assertFalse(result["cells"]["ok"])
        self.assertEqual(result["cells"]["differing"], 4)
        self.assertIn("0,0", result["diffs"][0])

    def test_other_default_colors_fail(self):
        result = PARITY.compare(grid(8, 1, [RED]), grid(8, 1, [RED], fg="#ffffff", bg="#000000"))
        self.assertTrue(result["cells"]["ok"])
        self.assertFalse(result["defaults"]["ok"])

    def test_a_wide_glyph_spans_its_hint(self):
        cells = PARITY.runs_to_cells([{"text": "界", "fg": None, "bg": None, "attrs": 0, "width_hint": 2},
                                      {"text": "x", "fg": None, "bg": None, "attrs": 0}], 4)
        self.assertEqual([c[0] for c in cells], ["界", "", "x", " "])

    def test_theme_lines_become_phone_grid_flags(self):
        args = PARITY.theme_args(["background = #101112", "foreground = #e0e0e0", "palette = 1=#ff5555", "cursor-color ="])
        self.assertEqual(args, ["--fg", "e0e0e0", "--bg", "101112", "--palette", "1=ff5555"])

    def test_less_top_line(self):
        self.assertEqual(PARITY.top_number(["", "line 0361", "line 0362"]), 361)
        self.assertIsNone(PARITY.top_number(["$ ls"]))


    def test_the_daemon_socket_is_the_one_that_answers_identify(self):
        # Run 46591925701: a guessed socket never answered and the leg's first read timed out.
        base = tempfile.mkdtemp(prefix="gp", dir="/tmp")
        silent, daemon = os.path.join(base, "cmux-app-t1.sock"), os.path.join(base, "cmux-app-t2.sock")
        servers = []
        for path, reply in ((silent, None), (daemon, b'{"id":1,"ok":true,"data":{}}\n')):
            server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            server.bind(path)
            server.listen(4)
            servers.append(server)

            def serve(server=server, reply=reply):
                while True:
                    try:
                        conn, _ = server.accept()
                    except OSError:
                        return
                    conn.recv(4096)
                    if reply:
                        conn.sendall(reply)
                    threading.Timer(2, conn.close).start()
            threading.Thread(target=serve, daemon=True).start()
        try:
            self.assertFalse(PARITY.answers_identify(silent, timeout=0.5))
            tried = []
            found = PARITY.daemon_socket("/nonexistent/cmux", "/nonexistent.sock", None, "t",
                                         {"TMPDIR": base}, tried=tried)
            self.assertEqual(found, daemon)
            self.assertIn(daemon, tried)
        finally:
            for server, path in zip(servers, (silent, daemon)):
                server.close()
                os.unlink(path)
            os.rmdir(base)


class Dump(unittest.TestCase):
    """`--dump PAIR_JSON` (scripts/ios-live `ios-live pair grid`): one look at an always-on pair."""

    def test_the_relaunch_and_the_hold_mark_setup_done(self):
        # Without it a reinstalled phone sits on setup's "Choose a space": no terminal, no probe.
        text = (ROOT / "scripts" / "ci" / "ios_grid_parity.py").read_text()
        self.assertIn('"-cmuxMobile.setupComplete", "YES",\n                                     "-cmux-mobile-no-restore"', text)
        self.assertIn('env["SIMCTL_CHILD_CMUX_MOBILE_FOCUS_MAC"] = str(pair["mac_id"])', text)
        # The phone opens the tab the Mac side reads, by its link (the demo gave up on the link at 120 s).
        self.assertIn('env["SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL"] = f"cmux://tab/{link}"', text)
        rig = (ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py").read_text()
        self.assertIn('held = ["-cmuxMobile.setupComplete", "YES"] if a.hold else []', rig)

    def test_the_daemon_socket_guess_never_walks_tmp_recursively(self):
        # A recursive glob under /tmp walked symlinked Xcode trees for 28+ minutes (aws-m4pro-7, 2026-12-02).
        text = (ROOT / "scripts" / "ci" / "ios_grid_parity.py").read_text()
        self.assertNotIn("recursive=True", text)

    def test_a_mac_with_no_terminal_says_so_and_touches_nothing(self):
        import json
        with tempfile.TemporaryDirectory() as d:
            pair = os.path.join(d, "pair.json")
            with open(pair, "w") as f:
                json.dump({"socket": os.path.join(d, "none.sock"), "tag": "t", "mac_app": "/nonexistent.app",
                           "udid": "U", "phone_bundle": "b"}, f)
            answer = PARITY.dump(pair, str(ROOT))
        self.assertFalse(answer["ok"])
        self.assertEqual(answer["error"], "no terminal tab on the Mac")

    def test_the_cli_names_dump(self):
        text = (ROOT / "scripts/ci/ios_grid_parity.py").read_text()
        self.assertIn('"--dump"', text)  # scripts/ios-live/host.sh pair-grid looks for it


if __name__ == "__main__":
    unittest.main()
