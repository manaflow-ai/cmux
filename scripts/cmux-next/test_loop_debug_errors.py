#!/usr/bin/env python3
"""loop.py: a failed Debug build's error keeps real compiler diagnostics, not echoed script source.

2026-12-14: a keep-warm log's "Debug build failed" error kept every line containing "error", so 24
`echo "error: ... needs Python 3.10+"` lines (the Xcode run-script phase's own source, echoed in the build log)
filled the 3000-char cap and read as the cause; the real clang errors sat above them.
Run: python3 scripts/cmux-next/test_loop_debug_errors.py
"""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

# Lines as they stood in a keep-warm log.
CLANG_1 = ("/work/slot-a/Packages/macOS/CmuxNext/CEFShim/src/browser_host_main.mm:132:3: "
           "error: no matching function for call to 'CefPostDelayedTask'")
CLANG_2 = ("/cache/cef/cef-159.0.0-cmux.2/include/base/internal/cef_bind_internal.h:"
           "1470:11: error: static assertion failed: Capturing lambdas and stateful functors are intentionally not supported.")
ECHOED = [
    'echo \\"error: HomeRulesWireTypesPlugin needs Python 3.10+ (brew install python)\\" >&2',
    'echo \\"error: WindowRulesWireTypesPlugin needs Python 3.10+ (brew install python)\\" >&2',
]
CARGO = "error[E0599]: no method named `frobnicate` found for struct `Pane`"
LEADING = "error: Build input file cannot be found: '/x/Info.plist'"


def failed_message(lines):
    """The RuntimeError text debug_build raises when its build prints `lines` and yields no app."""
    names = ("build_env", "low_priority", "run_marked")
    saved = {n: getattr(loop, n) for n in names}
    loop.build_env = lambda p, state: {}
    loop.low_priority = lambda argv, state: argv
    loop.run_marked = lambda argv, out, **kw: (
        subprocess.CompletedProcess(argv, 65, stdout="\n".join(lines) + "\n", stderr=""), {})
    try:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            p = {"checkout": root, "cache": root / "cache", "dd_debug": root / "dd"}
            with unittest.TestCase().assertRaises(RuntimeError) as cm:
                loop.debug_build(p, {"slot": "a"})
        return str(cm.exception)
    finally:
        for n, fn in saved.items():
            setattr(loop, n, fn)


class DebugBuildFailure(unittest.TestCase):
    def setUp(self):
        noise = ["note: Run script build phase 'Plugin' will be run"] + ECHOED * 12
        self.msg = failed_message(noise[:7] + [CLANG_1, CLANG_2] + noise[7:] + [CARGO, LEADING])

    def test_keeps_compiler_errors(self):
        self.assertIn(CLANG_1, self.msg)
        self.assertIn(CLANG_2[:120], self.msg)

    def test_keeps_cargo_and_leading_errors(self):
        self.assertIn(CARGO, self.msg)
        self.assertIn(LEADING, self.msg)

    def test_drops_echoed_script_source(self):
        self.assertNotIn("needs Python 3.10+", self.msg)

    def test_starts_with_failure_name(self):
        self.assertTrue(self.msg.startswith("Debug build failed:"), self.msg[:80])


if __name__ == "__main__":
    unittest.main()
