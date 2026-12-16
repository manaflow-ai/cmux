import json
import os
import tempfile
import threading
import time
import unittest
from unittest import mock

from cueval import runner


class ExternalAgentTest(unittest.TestCase):
    def test_the_task_goes_out_and_the_done_file_becomes_the_transcript(self):
        with tempfile.TemporaryDirectory() as d:
            log = os.path.join(d, "logs", "t-a-t0.jsonl")
            os.makedirs(os.path.dirname(log))
            ext = os.path.join(d, "logs", "external")

            def agent():
                while not os.path.exists(os.path.join(ext, "task.json")):
                    time.sleep(0.05)
                task = json.load(open(os.path.join(ext, "task.json")))
                self.assertEqual(task["instruction"], "save the form")
                with open(os.path.join(ext, "done.json"), "w") as f:
                    json.dump({"final_text": "saved", "tool_calls": [{"name": "click", "args": {"x": 1}}]}, f)

            t = threading.Thread(target=agent)
            t.start()
            tr = runner.run_external({"mcp": {"server_name": "cmux"}}, {}, "save the form", "m", 10, 60, log)
            t.join()
            self.assertIsNone(tr.error)
            self.assertEqual((tr.final_text, tr.turns, tr.tool_calls[0]["name"]), ("saved", 1, "click"))
            self.assertFalse(os.path.exists(os.path.join(ext, "task.json")))

    def test_no_done_file_in_time_is_an_error(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.dict(os.environ, {"CUEVAL_EXTERNAL_TIMEOUT_S": "0.3"}):
            tr = runner.run_external({}, {}, "x", "m", 10, 60, os.path.join(d, "l.jsonl"))
            self.assertIn("wrote no", tr.error)


if __name__ == "__main__":
    unittest.main()
