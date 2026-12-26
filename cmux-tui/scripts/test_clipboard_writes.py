"""Run from cmux-tui with CMUX_TUI_BIN pointing to the client under test."""

import base64
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import struct
import subprocess
import tempfile
import termios
import time
import unittest


BIN = Path(os.environ.get("CMUX_TUI_BIN", "target/debug/cmux-tui")).resolve()


class ClipboardWrites(unittest.TestCase):
    def capture(self, pane):
        # Capture the outer PTY instead of changing the developer's clipboard.
        with tempfile.TemporaryDirectory() as home:
            config = Path(home) / "cmux-tui.json"
            config.write_text(json.dumps({"pane": pane}))
            env = {k: v for k, v in os.environ.items() if not k.startswith("CMUX_")}
            env.update(HOME=home, SHELL="/bin/sh", TERM="xterm-256color",
                       XDG_STATE_HOME=home, CMUX_TUI_CONFIG=str(config))
            args = [BIN, "--socket", home + "/test.sock", "--session", "clipboard-test"]
            master, slave = pty.openpty()
            try:
                fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 32, 120, 0, 0))
                with subprocess.Popen([*args, "--ephemeral"], env=env, cwd=home,
                                      stdin=slave, stdout=slave, stderr=slave,
                                      start_new_session=True) as client:
                    try:
                        self.read_until(master, b"\x1b[?1049h")
                        # Only the shell can produce the final marker. Mix a read,
                        # a PRIMARY write and an invalid payload with a UTF-8 copy.
                        os.write(master, b"printf '\\033]52;c;?\\007\\033]52;p;QUJD\\007"
                                         b"\\033]52;c;!!!\\007\\033]52;c;5Lit5paH\\007'; "
                                         b"echo ready$((20+22))\r")
                        return self.read_until(master, b"ready42")
                    finally:
                        subprocess.run([*args, "server", "stop", "--force"], env=env,
                                       capture_output=True, timeout=5, check=False)
                        if client.poll() is None:
                            client.terminate()
            finally:
                os.close(master)
                os.close(slave)

    def read_until(self, fd, marker):
        output = bytearray()
        deadline = time.monotonic() + 10
        while marker not in output:
            remaining = max(0, deadline - time.monotonic())
            self.assertTrue(select.select([fd], [], [], remaining)[0], f"missing {marker!r}")
            output.extend(os.read(fd, 65536))
        return output

    def test_default_blocks_program_writes(self):
        self.assertNotIn(b"\x1b]52;", self.capture({}))

    def test_opt_in_forwards_only_standard_text(self):
        output = self.capture({"allow_clipboard_write": True})
        self.assertEqual(output.count(b"\x1b]52;"), 1)
        copies = re.findall(rb"\x1b\]52;c;([A-Za-z0-9+/=]+)\x07", output)
        self.assertEqual([base64.b64decode(x) for x in copies], ["中文".encode()])


if __name__ == "__main__":
    unittest.main()
