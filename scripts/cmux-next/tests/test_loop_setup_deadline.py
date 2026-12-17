import importlib.util, pathlib, sys, unittest
HERE = pathlib.Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("loop_mod", HERE.parent / "loop.py")
loop = importlib.util.module_from_spec(spec); sys.modules["loop_mod"] = loop; spec.loader.exec_module(loop)


class SetupDeadline(unittest.TestCase):
    def test_fresh_setup_stays_setup(self):
        s = {"slot": "a", "ready": False, "busy": False, "last": {"ok": False, "ts": 1000.0, "error": "x"}}
        self.assertEqual(loop.slot_phase(s, 1000.0 + 600)[0], "setup")

    def test_stalled_setup_is_unhealthy_with_the_error(self):
        s = {"slot": "a", "ready": False, "busy": False, "last": {"ok": False, "ts": 1000.0, "error": "disk floor"}}
        phase, why = loop.slot_phase(s, 1000.0 + loop.SETUP_DEADLINE_S + 60)
        self.assertEqual(phase, "unhealthy")
        self.assertIn("disk floor", why)

    def test_stalled_busy_setup_is_unhealthy(self):
        s = {"slot": "b", "ready": False, "busy": True, "busy_since": 1000.0, "owner": "setup by x"}
        self.assertEqual(loop.slot_phase(s, 1000.0 + loop.SETUP_DEADLINE_S + 1)[0], "unhealthy")

    def test_ready_slot_is_untouched(self):
        s = {"slot": "a", "ready": True, "busy": False, "last": {"ok": True, "ts": 1.0}}
        self.assertEqual(loop.slot_phase(s, 1e9)[0], "free")


if __name__ == "__main__":
    unittest.main()
