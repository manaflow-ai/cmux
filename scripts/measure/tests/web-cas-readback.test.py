#!/usr/bin/env python3
"""web-cas-readback.py (RFD 0166 F4): the settings it writes and the receipt it reads from updates.web.status.

`prepare` turns on `updates.webCas` at the given web channel and keeps the copy's other keys. `run` passes only on
`last_fetch.by == "cas"` (exit 0, wire_pct = range plus meta bytes over the archive), an archive fetch is a product
failure that names why cas missed (exit 1), and no fetch at all (webCas not read back, no last_fetch) is exit 3.
Run: python3 -I scripts/measure/tests/web-cas-readback.test.py
"""
import importlib.util
import io
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("wcr", HERE.parent / "web-cas-readback.py")
wcr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(wcr)

SETTLED = {"available": True, "phase": "idle", "last_check": "2026-12-01T07:00:00Z"}


def fake_rpc(web_cas, last_fetch):
    def rpc(path, method, params=None, timeout=30):
        if method == "system.identify":
            return {"pid": 42}
        if method == "settings.get":
            return {"value": web_cas}
        if method == "updates.web.check":
            return dict(SETTLED, pending=False)
        if method == "updates.web.status":
            return dict(SETTLED, last_fetch=last_fetch, active={"key": "k1"}, served="k1")
        return {"error": "unknown"}
    return rpc


class WebCasReadback(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        (self.tmp / "pid").write_text("42\n")
        (self.tmp / "sock").write_text("")
        self.args = SimpleNamespace(app=str(self.tmp / "x.app"), pid_file=str(self.tmp / "pid"),
                                    control_socket=str(self.tmp / "sock"), out=str(self.tmp / "out"),
                                    dmg="https://example/n.dmg", channel="every-merge")

    def run_with(self, web_cas, last_fetch):
        buf = io.StringIO()
        with mock.patch.object(wcr, "rpc", fake_rpc(web_cas, last_fetch)), \
                mock.patch.object(wcr, "wait_for", lambda probe, seconds, step=0.5: probe()), redirect_stdout(buf):
            code = wcr.run(self.args)
        line = [l for l in buf.getvalue().splitlines() if l.startswith("WEB_CAS_READBACK ")][-1]
        return code, json.loads(line.split(" ", 1)[1])

    def test_prepare_sets_cas_and_keeps_other_keys(self):
        config = self.tmp / "config"
        config.mkdir()
        (config / "cmux-next.json").write_text(json.dumps({"appearance": {"x": 1}, "updates": {"automatic": "on"}}))
        self.assertEqual(wcr.prepare(config, "nightly"), 0)
        root = json.loads((config / "cmux-next.json").read_text())
        self.assertEqual(root["updates"], {"automatic": "on", "webCas": True, "web": "nightly"})
        self.assertEqual(root["appearance"], {"x": 1})

    def test_cas_hit_passes_with_wire_pct(self):
        code, receipt = self.run_with(True, {"key": "k1", "by": "cas", "archive_bytes": 1000, "cas_miss": None,
                                             "cas": {"range_bytes": 200, "meta_bytes": 50, "tree_bytes": 4000}})
        self.assertEqual(code, 0)
        self.assertEqual(receipt["by"], "cas")
        self.assertEqual(receipt["wire_bytes"], 250)
        self.assertEqual(receipt["wire_pct"], 25.0)

    def test_archive_fetch_fails_naming_the_miss(self):
        code, receipt = self.run_with(True, {"key": "k1", "by": "archive", "archive_bytes": 1000,
                                             "cas_miss": "no bundled cmux CLI", "cas": None})
        self.assertEqual(code, 1)
        self.assertEqual(receipt["cas_miss"], "no bundled cmux CLI")
        self.assertEqual(receipt["wire_bytes"], 1000)

    def test_setting_not_read_back_is_rig_failure(self):
        code, receipt = self.run_with(False, None)
        self.assertEqual(code, 3)
        self.assertIn("webCas", receipt["error"])

    def test_no_fetch_is_rig_failure(self):
        code, receipt = self.run_with(True, None)
        self.assertEqual(code, 3)
        self.assertEqual(receipt["error"], "no last_fetch")


if __name__ == "__main__":
    unittest.main()
