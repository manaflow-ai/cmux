#!/usr/bin/env python3
"""idle_cost_load.read_chat: a seeder reads a chat while its daemon runs, from a checkpoint after the chat's
last change, never after the stop. Since cmux#65644 acpmux's shutdown writes no session.json, so a chat made
in the 30 s before a stop has none (2026-11-30: split-scale nightly steps measured 0 of 312 cells on it)."""

from __future__ import annotations

import os
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(HERE))
import idle_cost_load as icl  # noqa: E402

SID = "01a22d5f-647b-7040-8f2b-66247fd383ee"


def chat_folder(home: str) -> str:
    folder = os.path.join(home, "sessions", SID)
    os.makedirs(os.path.join(folder, "events"))
    with open(os.path.join(folder, "events", "000001.ndjson"), "wb") as handle:
        handle.write(b'{"turn": 0}\n')
    return folder


def write_meta(folder: str, body: bytes, at: float | None = None):
    path = os.path.join(folder, "session.json")
    with open(path, "wb") as handle:
        handle.write(body)
    if at is not None:
        os.utime(path, (at, at))


class ReadChatTests(unittest.TestCase):
    def test_no_session_json_names_the_stop(self):
        with tempfile.TemporaryDirectory() as home:
            chat_folder(home)
            with self.assertRaisesRegex(RuntimeError, "read it before the stop"):
                icl.read_chat(home, SID, wait=0.2)

    def test_waits_for_the_checkpoint_after_the_last_change(self):
        with tempfile.TemporaryDirectory() as home:
            folder = chat_folder(home)
            changed = time.time()
            write_meta(folder, b'{"turns": 1}', at=changed - 60)  # an older checkpoint's image
            later = threading.Timer(0.6, write_meta, (folder, b'{"turns": 3}'))
            later.start()
            try:
                got = icl.read_chat(home, SID, wait=5, fresh_after=changed)
            finally:
                later.cancel()
            self.assertEqual(got["meta"], b'{"turns": 3}')
            self.assertEqual(list(got["events"]), ["000001.ndjson"])

    def test_an_older_image_is_taken_when_no_newer_checkpoint_comes(self):
        with tempfile.TemporaryDirectory() as home:
            folder = chat_folder(home)
            write_meta(folder, b'{"turns": 3}', at=time.time() - 5)
            got = icl.read_chat(home, SID, wait=0.3, fresh_after=time.time())
            self.assertEqual(got["meta"], b'{"turns": 3}')

    def test_a_stopped_peer_refuses_the_read(self):
        peer = icl.PeerDaemon.__new__(icl.PeerDaemon)
        peer.process, peer.home, peer.changed_at = None, "/nonexistent", 0.0
        with self.assertRaisesRegex(RuntimeError, "read before stop"):
            peer.read_chat(SID)


if __name__ == "__main__":
    unittest.main()
