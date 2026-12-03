#!/usr/bin/env python3
"""side-instance.sh cli-env and agents-ready: the copy's bundled CLI reaches the copy's own acpmux, or fails fast.

chat-move-nightly-readback runs 46204739404, 46212427562 and 46217165940 failed "cannot start the chat: no acpmux
daemon at /tmp/acpmux-501/<hash>.sock": the step's runner had its own ACPMUX_HOME, the rig passed it to the copy's
CLI, and the CLI dialed a daemon the copy never started. cli-env names the copy's identity with those names unset;
agents-ready tells the two failures apart before a readback spends its budget: exit 1 when the copy's app or its
acpmux fails (the product's), exit 2 when the app's acpmux answers but the CLI dials another daemon (the caller's).
"""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/side-instance.sh"

BUDDY = """#!/bin/sh
# PlistBuddy stand-in: -c "Print :KEY" PLIST, from KEY=VALUE lines in PLIST.
key="${2#Print :}"
line="$(grep "^$key=" "$3")" || exit 1
echo "${line#*=}"
"""

# The bundled CLI stand-in: records the ACPMUX_* and CMUX_* names it was given, then answers from STUB_* files.
CLI = """#!/bin/sh
env | grep -E '^(ACPMUX_|CMUX_SOCKET_PATH|CMUX_BUNDLE_ID|CMUX_TAG)' | sort >"$STUB_DIR/seen.$1"
case "$1" in
  app) cat "$STUB_DIR/health.json"; exit "$(cat "$STUB_DIR/health.code")" ;;
  acp) cat "$STUB_DIR/acp.txt"; exit "$(cat "$STUB_DIR/acp.code")" ;;
esac
exit 64
"""


def health(app_ok=True, models_ok=True):
    return json.dumps({"ok": app_ok and models_ok, "checks": [
        {"name": "app", "ok": app_ok, "reason": "ok" if app_ok else "acpmux.none", "detail": ""},
        {"name": "models", "ok": models_ok, "reason": "ok" if models_ok else "acpmux.unreachable",
         "detail": "" if models_ok else "connect refused"},
        {"name": "relay", "ok": False, "reason": "relay.refused", "detail": "not this question"},
    ]})


class SideAgentsReady(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="side-agents-ready-")).resolve()
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "PlistBuddy").write_text(BUDDY)
        (bin_dir / "PlistBuddy").chmod(0o755)
        root = self.tmp / "side root"
        self.copy = root / "chatmove" / "cmux chat move.app"
        (self.copy / "Contents/Resources/bin").mkdir(parents=True)
        cli = self.copy / "Contents/Resources/bin/cmux"
        cli.write_text(CLI)
        cli.chmod(0o755)
        self.sock = str(self.tmp / "ctl.sock")
        (root / "chatmove" / ".side-instance").write_text(f"app={self.copy}\nsocket={self.sock}\n")
        self.plist = self.copy / "Contents/Info.plist"
        self.plist.write_text("CFBundleIdentifier=com.cmuxterm.app.nightly.side-chatmove-abc123\n")
        self.stub = self.tmp / "stub"
        self.stub.mkdir()
        self.env = {**os.environ, "CMUX_SIDE_ROOT": str(root), "SIDE_INSTANCE_PLISTBUDDY": str(bin_dir / "PlistBuddy"),
                    "STUB_DIR": str(self.stub), "ACPMUX_HOME": "/runner/_work/_temp/acpmux",
                    "ACPMUX_SOCKET": "/runner/acpmux.sock", "ACPMUX_SESSION_ID": "runner-session",
                    "CMUX_TAG": "runner-tag"}
        self.answer(health(), 0, "running", 0)

    def answer(self, health_json, health_code, acp_text, acp_code):
        (self.stub / "health.json").write_text(health_json)
        (self.stub / "health.code").write_text(str(health_code))
        (self.stub / "acp.txt").write_text(acp_text)
        (self.stub / "acp.code").write_text(str(acp_code))

    def run_side(self, *words):
        return subprocess.run(["bash", str(SCRIPT), *words], capture_output=True, text=True, env=self.env, timeout=60)

    def test_cli_env_names_the_copy_and_drops_the_runners_acpmux(self):
        done = self.run_side("cli-env", "chatmove")
        self.assertEqual(done.returncode, 0, done.stderr)
        shown = subprocess.run(["bash", "-c", done.stdout + "env"], capture_output=True, text=True, env=self.env,
                               check=True).stdout.splitlines()
        found = dict(line.partition("=")[::2] for line in shown)
        self.assertEqual(found.get("CMUX_SOCKET_PATH"), self.sock)
        self.assertEqual(found.get("CMUX_BUNDLE_ID"), "com.cmuxterm.app.nightly.side-chatmove-abc123")
        for gone in ("ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_SESSION_ID", "CMUX_TAG"):
            self.assertNotIn(gone, found)

    def test_cli_env_keeps_the_copys_own_tag(self):
        self.plist.write_text(self.plist.read_text() + "LSEnvironment:CMUX_TAG=my tag\n")
        done = self.run_side("cli-env", "chatmove")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("export CMUX_TAG=my\\ tag", done.stdout)

    def test_ready_when_app_and_cli_reach_the_copys_daemon(self):
        done = self.run_side("agents-ready", "chatmove", "--timeout", "0")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("agents ready", done.stdout)
        seen = (self.stub / "seen.acp").read_text()
        self.assertNotIn("ACPMUX_HOME", seen)
        self.assertIn(f"CMUX_SOCKET_PATH={self.sock}", seen)

    def test_copys_acpmux_failing_is_exit_1(self):
        self.answer(health(models_ok=False), 1, "running", 0)
        done = self.run_side("agents-ready", "chatmove", "--timeout", "0")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("models: acpmux.unreachable", done.stderr)
        self.assertNotIn("relay", done.stderr)

    def test_cli_dialing_another_daemon_is_exit_2(self):
        self.answer(health(), 1, "no acpmux daemon at /tmp/acpmux-501/0123.sock (run `acpmux daemon`)", 1)
        done = self.run_side("agents-ready", "chatmove", "--timeout", "0")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertIn("no acpmux daemon at /tmp/acpmux-501/0123.sock", done.stderr)

    def test_no_app_answering_is_exit_1(self):
        self.answer("cmux: no app at the socket", 3, "running", 0)
        done = self.run_side("agents-ready", "chatmove", "--timeout", "0")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("no app at the socket", done.stderr)


if __name__ == "__main__":
    unittest.main()
