#!/usr/bin/env python3
"""Exercise pair-e2e attachment selection without launching the expensive payload leg, and the terminal
leg against a fake phone whose composer runs a real shell."""

import importlib.util
import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
PAIR_E2E = ROOT / "scripts/ci/cmux_next_pair_e2e.py"
SPEC = importlib.util.spec_from_file_location("cmux_next_pair_e2e", PAIR_E2E)
PAIR = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(PAIR)


class PairE2EGuardTests(unittest.TestCase):
    def test_image_receipts_require_real_optimized_bytes_at_both_destinations(self):
        with tempfile.TemporaryDirectory() as root:
            root = str(Path(root).resolve())
            picked = Path(root, "picked", ".cmux", "attachments", "phone-1", "proof.jpg")
            sent = Path(root, "sent", ".cmux", "attachments", "phone-1", "proof.jpg")
            picked.parent.mkdir(parents=True)
            sent.parent.mkdir(parents=True)
            picked.write_bytes(b"optimized-image")
            sent.write_bytes(picked.read_bytes())
            count = picked.stat().st_size
            dimensions = subprocess.CompletedProcess([], 0, "pixelWidth: 2048\npixelHeight: 1536\n")
            with patch.object(PAIR.subprocess, "run", return_value=dimensions):
                ready = PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={picked}")
                self.assertEqual(ready["bytes"], count)
                self.assertEqual(ready["width"], 2048)
                event = f"readback=image-ab123 original=100 destination={root}/sent"
                self.assertEqual(PAIR.attachment_image_sent(root, event, ready), ready)
                sent.write_bytes(b"x" * count)
                with self.assertRaisesRegex(ValueError, "altered"):
                    PAIR.attachment_image_sent(root, event, ready)
                with self.assertRaisesRegex(ValueError, "expected destination"):
                    PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={sent}")
                with self.assertRaisesRegex(ValueError, "byte count"):
                    PAIR.attachment_image_ready(root, f"original={count} payload={count} confirmed={count} sent={count} path={picked}")
                with self.assertRaisesRegex(ValueError, "byte count"):
                    PAIR.attachment_image_ready(root, f"original=100 payload=1 confirmed=1 sent=1 path={picked}")
                with self.assertRaisesRegex(ValueError, "read-back"):
                    PAIR.attachment_image_sent(root, event.replace("/sent", "/picked"), ready)
                with self.assertRaisesRegex(ValueError, "read-back"):
                    PAIR.attachment_image_sent(root, event, None)
            dimensions.stdout = "pixelWidth: 4096\npixelHeight: 3072\n"
            with patch.object(PAIR.subprocess, "run", return_value=dimensions):
                with self.assertRaisesRegex(ValueError, "dimensions"):
                    PAIR.attachment_image_ready(root, f"original=100 payload={count} confirmed={count} sent={count} path={picked}")

    def test_connect_timeline_skips_attachment_and_normal_run_records_failure(self):
        calls = []

        def attach_leg():
            calls.append("attachment")
            return False

        self.assertTrue(
            PAIR.run_attachment_leg(True, True, True, attach_leg),
            "connect-timeline-only run must not invoke attachment",
        )
        self.assertEqual(calls, [])
        self.assertFalse(
            PAIR.run_attachment_leg(True, True, False, attach_leg),
            "ordinary run must fail when attachment leg fails",
        )
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(
            PAIR.run_attachment_leg(True, False, False, attach_leg),
            "runs without attachment capability must keep the leg neutral",
        )
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(PAIR.run_attachment_leg(False, True, False, attach_leg))
        self.assertEqual(calls, ["attachment"])
        self.assertTrue(PAIR.run_attachment_leg(True, True, False, lambda: True))


class FakeTerminalPhone:
    """The phone of the terminal leg: AXe's tree (composer, send, ^C, the screen-text probe), a composer
    that runs each sent line in a real shell (as the paired Mac's terminal would) and draws its output,
    `less` on an alternate screen that `q` leaves, and a `sleep 600` only the key bar's ^C ends."""

    def __init__(self, ctrl_c_works=True):
        self.real_run = subprocess.run
        self.screen, self.saved, self.typed, self.busy = ["rig@mac ~ %"], None, "", None
        self.ctrl_c_works = ctrl_c_works

    def node(self, ident, label=""):
        return {"AXUniqueId": ident, "AXLabel": label, "frame": {"x": 10, "y": 10, "width": 20, "height": 20}}

    def run(self, argv, *args, **kwargs):
        if argv[:2] == ["axe", "describe-ui"]:
            nodes = [self.node(i) for i in ("terminal.composer.field", "terminal.composer.send", "terminal.key.ctrl-c")]
            nodes.append(self.node("debug.terminal.screenText", "\n".join(self.screen[-24:])))
            return subprocess.CompletedProcess(argv, 0, json.dumps([{"AXUniqueId": "root", "children": nodes}]), "")
        if argv[:2] == ["axe", "type"]:
            self.typed += argv[2]
        elif argv[:2] == ["axe", "tap"]:
            self.tapped = getattr(self, "next_tap", None)
        return subprocess.CompletedProcess(argv, 0, "", "")

    def tap(self, ident):
        if ident == "terminal.composer.send":
            line, self.typed = self.typed, ""
            self.send(line)
        elif ident == "terminal.key.ctrl-c" and self.busy and self.ctrl_c_works:
            self.busy = None
            self.screen.append("^C")

    def send(self, line):
        if self.saved is not None:  # less's screen
            if line == "q":
                self.screen, self.saved = self.saved, None
            return
        self.screen.append(f"$ {line}")
        if self.busy:
            return  # the shell is still in the sleep: the line waits in the tty
        if line.startswith("sleep 600"):
            self.busy = line
            return
        if line.endswith("| less"):
            out = self.real_run(["bash", "-c", line[: -len("| less")]], capture_output=True, text=True).stdout
            self.saved, self.screen = self.screen, out.splitlines()[:24]
            return
        out = self.real_run(["bash", "-c", line], capture_output=True, text=True, timeout=30).stdout
        self.screen.extend(out.splitlines())


class TerminalLegTests(unittest.TestCase):
    def drive(self, phone):
        class Log:
            def wait_at(self, pattern, timeout, since=0.0):
                m = pattern.search("demo step: live-terminal shown, state attached")
                return (since, m) if m else None

        def tap(udid, ident, timeout=20):
            phone.tap(ident)
            return True

        notes, clock = [], [0.0]

        def sleep(seconds):
            clock[0] += seconds

        with tempfile.TemporaryDirectory() as out, \
                patch.object(PAIR.shutil, "which", return_value="/usr/bin/axe"), \
                patch.object(PAIR.subprocess, "run", side_effect=phone.run), \
                patch.object(PAIR, "_ui_tap", side_effect=tap), \
                patch.object(PAIR.time, "sleep", side_effect=sleep), \
                patch.object(PAIR.time, "monotonic", side_effect=lambda: clock[0]):
            ok = PAIR.terminal_leg(["xcrun", "simctl"], "UDID", "dev.cmux.mobile.t", {}, Log(), lambda name: f"{name}.png",
                                   out, notes.append, background=0, mark_dir=out)
        return ok, notes

    def test_six_steps_pass_on_a_phone_that_drives_the_shell(self):
        ok, notes = self.drive(FakeTerminalPhone())
        self.assertTrue(ok, "\n".join(notes))
        self.assertRegex(notes[-1], r"^- terminal: PASSED: echo-round-trip ok, burst-scrollback ok, alt-screen ok, "
                                    r"ctrl-c ok, replay-after-reconnect ok, post-reconnect-input ok$")

    def test_a_ctrl_c_that_does_not_reach_the_shell_fails_the_leg(self):
        ok, notes = self.drive(FakeTerminalPhone(ctrl_c_works=False))
        self.assertFalse(ok)
        self.assertTrue(any(n.startswith("- terminal ctrl-c: FAIL") for n in notes), "\n".join(notes))

    def test_typed_lines_never_match_their_own_checks(self):
        # Each check is a computed value: a phone that only echoes what was typed (no shell) passes nothing.
        phone = FakeTerminalPhone()
        phone.send = lambda line: phone.screen.append(f"$ {line}")
        ok, notes = self.drive(phone)
        self.assertFalse(ok)
        self.assertFalse(any(re.match(r"- terminal [a-z-]+: PASSED", n) and "preflight" not in n for n in notes),
                         "\n".join(notes))


class OptionsOnce(unittest.TestCase):
    """Each command-line option is declared once. 2026-12-01: a merge left `--flaps` declared twice, so argparse
    refused every pair-e2e run at startup ("conflicting option string: --flaps"), the CI job and the always-on
    ios-live pairs' holds included."""

    def test_every_option_is_declared_once(self):
        import collections
        import re
        text = (ROOT / "scripts" / "ci" / "cmux_next_pair_e2e.py").read_text()
        names = re.findall(r'add_argument\(\s*"(--[a-z0-9-]+)"', text)
        self.assertIn("--hold", names)
        twice = sorted(n for n, c in collections.Counter(names).items() if c > 1)
        self.assertEqual(twice, [], f"declared more than once: {twice}")


if __name__ == "__main__":
    unittest.main()
