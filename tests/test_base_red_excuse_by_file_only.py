"""The owned ws-check producer's ", N by file only" description is read, not refused "names no failed steps"."""
import importlib.util
import pathlib
import unittest

SPEC = importlib.util.spec_from_file_location(
    "base_red_excuse", pathlib.Path(__file__).resolve().parents[1] / "scripts" / "ci" / "base_red_excuse.py")
bre = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bre)


class ByFileOnly(unittest.TestCase):
    def test_the_owned_producers_by_file_only_form_is_read(self):
        said = "13 failed after discounting 8 on main 5ed07df8, 1 by file only: test_land_judge_engine.py 8/8"
        found = bre.WS_CHECK_LONG_DESCRIPTION.fullmatch(said)
        self.assertIsNotNone(found)
        self.assertEqual(found.groups(), ("13", "8", "5ed07df8", None, "test_land_judge_engine.py 8/8"))

    def test_the_flaky_form_still_reads(self):
        said = "1 failed after discounting 9 on main 67c96e79, 7 flaky: test_timing_asserts.py"
        self.assertEqual(bre.WS_CHECK_LONG_DESCRIPTION.fullmatch(said).group(4), "7")


if __name__ == "__main__":
    unittest.main()
