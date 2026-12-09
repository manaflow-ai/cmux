"""vdisplay.m gives each virtual display its own serial, so a 120 Hz request is not refused beside a 60 Hz holder.

2026-12-09: step 970b2bf3 (split-scale nightly) failed on cmux29 and cmux-austin-mini-1 with "CGVirtualDisplay
unavailable" while a "mini-ops 60 Hz" display was already main: the fixed vendor/product/serial triple of the second
display collided. The test compiles the marked serial function out of VDISPLAY_M with the C compiler (no AppKit)."""
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

VDISPLAY_M = pathlib.Path(__file__).resolve().parent / "vdisplay.m"


def serials(pairs):
    source = VDISPLAY_M.read_text(encoding="utf-8")
    block = re.search(r"// BEGIN vdisplay_serial\n(.*?)// END vdisplay_serial", source, re.S)
    assert block, "vdisplay.m lost its vdisplay_serial block"
    cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if cc is None:
        raise unittest.SkipTest("no C compiler")
    calls = "".join(f'printf("%u\\n", vdisplaySerial({hz}, {w}, {h}, {pid}));' for hz, w, h, pid in pairs)
    program = f"#include <stdio.h>\n{block.group(1)}\nint main(void) {{ {calls} return 0; }}\n"
    with tempfile.TemporaryDirectory() as tmp:
        src, exe = pathlib.Path(tmp, "s.c"), pathlib.Path(tmp, "s")
        src.write_text(program, encoding="utf-8")
        subprocess.run([cc, "-Wall", "-Werror", str(src), "-o", str(exe)], check=True)
        return [int(x) for x in subprocess.run([str(exe)], check=True, capture_output=True, text=True).stdout.split()]


class VDisplaySerialTest(unittest.TestCase):
    def test_a_second_display_never_shares_the_first_ones_serial(self):
        got = serials([(60, 1920, 1080, 4242), (120, 1920, 1200, 4243), (120, 1920, 1200, 4244), (60, 1920, 1200, 4242),
                       (120, 1920, 1080, 4242)])
        self.assertEqual(len(set(got)), len(got))

    def test_the_serial_is_stable_and_never_zero(self):
        a, b, zero = serials([(120, 1920, 1200, 7), (120, 1920, 1200, 7), (0, 0, 0, 0)])
        self.assertEqual(a, b)
        self.assertNotEqual(zero, 0)

    def test_the_old_fixed_serial_is_gone(self):
        self.assertNotIn("serialNum = 1;", VDISPLAY_M.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
