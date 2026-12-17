"""The iOS simulator `ios` jobs spill to hosted Macs through vars.CI_IOS_SIM_RUNNER.

Leo, 2026-12-16: "how about utilizing our other macs?"; Blacksmith and Namespace are "NOT PAID BECAUSE WE'RE
SPONSORED ... THERE'S NO REASON TO TURN IT OFF"; "these should all be warm and <1min!". The Blacksmith macOS-26 image
carries Xcode_27.2.app beside its default (probe run 49935568164, 2026-12-16), so the pin in xcode-pins.txt is served
there with no install; `scripts/select-ci-xcode.sh` picks it by macOS major.
"""
import pathlib
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
JOBS = {
    ".github/workflows/pr-pipeline.yml": "  ios:\n",
    ".github/workflows/cmux-next-pr-pipeline-ios-batch.yml": "  ios:\n",
}
SPILL = "vars.CI_IOS_SIM_RUNNER != '' && vars.CI_IOS_SIM_RUNNER ||"
PER_RUN = "fromJSON(format('[\"cmux-{0}-{1}-mac\",\"cmux-sim-1\""


class IosSimSpill(unittest.TestCase):
    def runs_on(self, path, header):
        text = (ROOT / path).read_text()
        block = text[text.index(header):]
        line = next(l for l in block.splitlines() if l.startswith("    runs-on:"))
        return line

    def test_spill_variable_comes_before_the_per_run_grant(self):
        for path, header in JOBS.items():
            line = self.runs_on(path, header)
            self.assertIn(SPILL, line, path)
            self.assertLess(line.index(SPILL), line.index(PER_RUN), path)

    def test_the_pin_is_one_a_blacksmith_image_carries(self):
        pins = (ROOT / "scripts/ci/xcode-pins.txt").read_text()
        self.assertIn("26       27.2", pins)


if __name__ == "__main__":
    unittest.main()
