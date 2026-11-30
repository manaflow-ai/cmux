"""`idle_cost_load.wait_checkpointed`: a seeder's read waits for a checkpoint of the running daemon."""
import importlib
import os
import sys
import tempfile
import threading
import time
import unittest

HERE = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, HERE)
icl = importlib.import_module("idle_cost_load")


class WaitCheckpointed(unittest.TestCase):
    def test_returns_after_the_second_checkpoint_write(self):
        with tempfile.TemporaryDirectory() as home:
            path = os.path.join(home, icl.PROJECTED)

            def checkpoints():
                for _ in range(2):
                    time.sleep(0.6)
                    with open(path, "w") as handle:
                        handle.write("{}")
                    os.utime(path, ns=(time.time_ns(), time.time_ns()))

            writer = threading.Thread(target=checkpoints)
            writer.start()
            took = icl.wait_checkpointed(home, wait=10)
            writer.join()
            self.assertGreaterEqual(took, 1.0)

    def test_quiet_daemon_returns_after_an_interval(self):
        with tempfile.TemporaryDirectory() as home:
            old = icl.CHECKPOINT_EVERY
            icl.CHECKPOINT_EVERY = -9.5  # quiet bound 0.5 s
            try:
                self.assertLess(icl.wait_checkpointed(home, wait=10), 3)
            finally:
                icl.CHECKPOINT_EVERY = old

    def test_bounded(self):
        with tempfile.TemporaryDirectory() as home:
            with self.assertRaises(RuntimeError):
                icl.wait_checkpointed(home, wait=0.5)


if __name__ == "__main__":
    unittest.main()
