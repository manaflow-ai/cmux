#!/usr/bin/env python3
"""split-scale-bench.py's stall rows: a stall keeps its main-thread CPU and the frames of our own images past the
leaf (Chromium's allocator, a Foundation format call), and the report names those frames with atos, so a slow cell
says which cmux code its frames went to."""
import importlib.util
import os
import sys
import tempfile
import types
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))


def load():
    argv, sys.argv = sys.argv, [sys.argv[0], "--app", "/nonexistent.app"]  # the bench parses on import
    stubs = {} if sys.platform == "darwin" else {
        "bench_memory": types.ModuleType("bench_memory"), "bench_power": types.SimpleNamespace(wipe_state=None)}
    for name, stub in stubs.items():
        sys.modules.setdefault(name, stub)
    try:
        spec = importlib.util.spec_from_file_location("split_scale_bench_stalls", os.path.join(HERE, "split-scale-bench.py"))
        bench = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(bench)
        return bench
    finally:
        sys.argv = argv
        for name, stub in stubs.items():
            if sys.modules.get(name) is stub:
                del sys.modules[name]


def stack():
    """A stall like nightly ccdd85861's s4-browser-w30 split_right: 14 leaf frames in Chromium and Foundation, then ours."""
    details = [{"image": "Chromium Embedded Framework", "image_offset": 0x1000 + i, "symbol": "X"} for i in range(10)]
    details += [{"image": "Foundation", "image_offset": 0x2000 + i, "symbol": "String.init(format:)"} for i in range(4)]
    details += [{"image": "CmuxNextApp", "image_offset": 0x541b10c, "symbol": None},
                {"image": "libcmux_app_ffi.dylib", "image_offset": 0xd7c58, "symbol": None},
                {"image": "CmuxNextApp", "image_offset": 0x541ad4c, "symbol": "named.by.dladdr"}]
    return {"duration_ms": 181.6, "cpu_ms": 12.04, "task": None,
            "frames": ["%s +%d" % (d["image"], d["image_offset"]) for d in details], "frame_details": details}


class FakeRun:
    def __init__(self, reply):
        self.reply = reply

    def rpc(self, method, params=None):
        return self.reply


class Stalls(unittest.TestCase):
    def setUp(self):
        self.bench = load()

    def read(self):
        return self.bench.hangs_read(FakeRun({"count": 1, "total_ms": 181.6, "max_ms": 181.6, "records": [stack()]}))

    def test_keeps_cpu_and_our_frames_past_the_leaf(self):
        top = self.read()["top"][0]
        self.assertEqual(len(top["frames"]), 14)
        self.assertEqual(top["cpu_ms"], 12.0)
        self.assertEqual(top["own"], [{"image": "CmuxNextApp", "offset": "0x541b10c"},
                                      {"image": "libcmux_app_ffi.dylib", "offset": "0xd7c58"},
                                      {"image": "CmuxNextApp", "offset": "0x541ad4c", "symbol": "named.by.dladdr"}])

    def test_atos_names_unnamed_frames_once_per_image(self):
        results = {"raw": {"s4-browser-w30": {"split_right": [{"stalls": self.read()}]}}}
        calls = []
        def atos(path, addresses):
            calls.append((os.path.basename(path), addresses))
            return ["Pane.layout() (in CmuxNextApp) (Pane.swift:12)" if path.endswith("CmuxNextApp") else "0xd7c58"]
        with tempfile.TemporaryDirectory() as app:
            for sub in ("Contents/MacOS", "Contents/Frameworks"):
                os.makedirs(os.path.join(app, sub))
            open(os.path.join(app, "Contents/MacOS/CmuxNextApp"), "w").close()
            open(os.path.join(app, "Contents/Frameworks/libcmux_app_ffi.dylib"), "w").close()
            named = self.bench.symbolicate_stalls(results, app, run_atos=atos)
        self.assertEqual(named, 1)
        self.assertEqual(sorted(calls), [("CmuxNextApp", [hex(self.bench.ATOS_SLIDE + 0x541b10c)]),
                                         ("libcmux_app_ffi.dylib", [hex(self.bench.ATOS_SLIDE + 0xd7c58)])])
        own = results["raw"]["s4-browser-w30"]["split_right"][0]["stalls"]["top"][0]["own"]
        self.assertEqual(own[0]["symbol"], "Pane.layout() (in CmuxNextApp) (Pane.swift:12)")
        self.assertNotIn("symbol", own[1])  # atos echoed the address: no name
        self.assertEqual(own[2]["symbol"], "named.by.dladdr")


if __name__ == "__main__":
    unittest.main()
