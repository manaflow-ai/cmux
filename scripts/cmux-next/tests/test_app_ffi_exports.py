"""Every function in a shipped header survives the app library's prelink."""
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
BUILD = ROOT / "scripts/cmux-next/build-app-ffi.sh"


def declarations(header):
    # Read C prototypes independently of the build's allowed symbol prefixes.
    text = re.sub(r"/\*.*?\*/|//[^\n]*", "", header, flags=re.S)
    return set(re.findall(
        r"^[ \t]*(?!typedef\b)(?:[A-Za-z_]\w*[\s*]+)+([A-Za-z_]\w*)\s*\([^;{}]*\)\s*;",
        text, re.M,
    ))


class AppExports(unittest.TestCase):
    def test_shipped_header_functions_are_exported(self):
        entries = re.search(r"headers_in=\((.*?)\)\n", BUILD.read_text(), re.S)
        self.assertIsNotNone(entries)
        headers = re.findall(r'"\$crates/([^":]+):[^"\n]+"', entries[1])
        self.assertTrue(headers)
        exports = set(subprocess.check_output(
            ["bash", str(BUILD), "--list-exports"], text=True,
        ).splitlines())
        for relative in headers:
            with self.subTest(header=relative):
                names = declarations((ROOT / "cmux-tui/crates" / relative).read_text())
                self.assertTrue(names, "header contains no detected function declarations")
                self.assertFalse({"_" + n for n in names} - exports,
                                 "header declares a function absent from the exported-symbol list")

    def test_list_headers_is_the_build_header_list(self):
        entries = re.search(r"headers_in=\((.*?)\)\n", BUILD.read_text(), re.S)
        expected = [f"{ROOT}/cmux-tui/crates/{p}" for p in re.findall(r'"\$crates/([^"]+)"', entries[1])]
        listed = subprocess.check_output(["bash", str(BUILD), "--list-headers"], text=True).splitlines()
        self.assertEqual(listed, expected)

    def test_linux_shadow_reads_the_mac_build_lists(self):
        # The macOS cross shadow kept its own 3-header copy while the Mac build grew to 35, and failed
        # every feat-cmux-next run from 11-27 (exported_symbols, undefined_symbols). One list, read twice.
        cross = (ROOT / "scripts/ci/macos-cross.sh").read_text()
        ffi = re.search(r"^cmd_ffi\(\) \{\n(.*?)^\}", cross, re.S | re.M)
        self.assertIsNotNone(ffi)
        self.assertIn("build-app-ffi.sh\" --list-exports", ffi[1])
        self.assertNotRegex(ffi[1], r"include/[a-z_]+\.h", "cmd_ffi names a header: read build-app-ffi.sh's list")
        workflow = (ROOT / ".github/workflows/app-ffi-release.yml").read_text()
        step = workflow[workflow.index("- name: Compare with the Mac build"):]
        step = step[:step.index("\n      - name:", 1)]
        self.assertIn("build-app-ffi.sh --list-headers", step)
        self.assertNotRegex(step, r"include/[a-z_]+\.h", "the header comparison names a header: read --list-headers")

    def test_declarations_do_not_depend_on_prefix_or_line_wrapping(self):
        self.assertEqual(declarations('''
/* fake_call(); */
typedef void (*Callback)(void *);
void *another_api_create(void);
const uint8_t *another_api_bytes(
    size_t *len);
void other_api_callback(void (*callback)(void *));
'''), {"another_api_create", "another_api_bytes", "other_api_callback"})


if __name__ == "__main__":
    unittest.main()
