"""The restore journey's seed pieces (rj_seed.py).

  python3 -I scripts/cmux-next/tests/test_rj_seed.py
"""
import os, subprocess, sys, tempfile, time, unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import rj_seed  # noqa: E402


class CounterCommandTest(unittest.TestCase):
    def run_counter(self, pidfile):
        proc = subprocess.Popen(["/bin/sh", "-c", rj_seed.counter_command(pidfile)], stdout=subprocess.PIPE,
                                start_new_session=True)
        try:
            deadline = time.time() + 5
            while time.time() < deadline and not os.path.exists(pidfile):
                time.sleep(0.05)
            first = proc.stdout.readline().decode().strip()
        finally:
            os.killpg(proc.pid, 9)
            proc.wait()
        return first

    def test_a_path_with_a_space_gets_the_pid(self):
        # A fleet step's checkout: /Library/Application Support/cmux-build-worker/... (2026-11-28 relaunch-shift runs).
        with tempfile.TemporaryDirectory() as tmp:
            out = os.path.join(tmp, "Application Support", "it's here")
            os.makedirs(out)
            pidfile = os.path.join(out, "counter-run.pid")
            first = self.run_counter(pidfile)
            self.assertTrue(os.path.exists(pidfile), "the counter wrote no pidfile at a path with a space")
            self.assertTrue(open(pidfile).read().strip().isdigit())
            self.assertEqual(first, "rj-tick-1")
            self.assertEqual(os.listdir(tmp), ["Application Support"], "nothing written beside the path")

    def test_a_plain_path(self):
        with tempfile.TemporaryDirectory() as tmp:
            pidfile = os.path.join(tmp, "counter.pid")
            self.assertEqual(self.run_counter(pidfile), "rj-tick-1")
            self.assertTrue(os.path.exists(pidfile))


class TranscriptTest(unittest.TestCase):
    PROMPTS = ["rj chat turn 0 x", "rj chat turn 1 x"]

    def test_an_attached_page_without_rows_is_not_loaded(self):
        self.assertFalse(rj_seed.transcript_loaded({"sessionId": "s", "transcript": []}, self.PROMPTS))

    def test_half_loaded_rows_are_not_loaded(self):
        rows = [{"text": "rj chat turn 0 x"}, {"text": "echo: rj chat turn 0 x"}]
        self.assertFalse(rj_seed.transcript_loaded({"transcript": rows}, self.PROMPTS))

    def test_every_turn_and_echo_is_loaded(self):
        rows = [{"text": t} for p in self.PROMPTS for t in (p, f"echo: {p}")] + [{"text": "rj live other"}]
        self.assertTrue(rj_seed.transcript_loaded({"transcript": rows}, self.PROMPTS))
        self.assertEqual(len(rj_seed.seeded_transcript({"transcript": rows})), 4)

    def test_first_lines_only(self):
        self.assertEqual(rj_seed.seeded_transcript({"transcript": [{"text": "rj chat turn 0 x\nmore"}]}), ["rj chat turn 0 x"])


class SpacesTest(unittest.TestCase):
    def test_reply(self):
        self.assertTrue(rj_seed.spaces_on_reply_ok({"path": "sidebar.showSpaces", "value": True}))
        self.assertFalse(rj_seed.spaces_on_reply_ok({"error": "unknown path"}))
        self.assertFalse(rj_seed.spaces_on_reply_ok(None))


if __name__ == "__main__":
    unittest.main()
