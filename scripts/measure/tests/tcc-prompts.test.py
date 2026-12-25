#!/usr/bin/env python3
"""tcc_prompts.py names the app and service of a request that prompts, and stays silent on preflights."""
import importlib.util
import os
import tempfile
import unittest

here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("tcc_prompts", os.path.join(here, "..", "cu-driver-eval", "tcc_prompts.py"))
tp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tp)


def request(msg, service, preflight, app, value, pid=1843):
    t = f"2026-12-16 00:37:35.0 Df tccd[{pid}:2dc1] [com.apple.TCC:access]"
    return [
        f"{t} AUTHREQ_CTX: msgID={msg}, function=<private>, service={service}, preflight={preflight}, query=1",
        f"{t} AUTHREQ_ATTRIBUTION: msgID={msg}, attribution={{responsible={{TCCDProcess: identifier={app}, pid=9, auid=501}}, "
        f"requesting={{TCCDProcess: identifier=com.apple.WebKit.GPU, pid=2392, auid=501}}, }},",
        f"{t} AUTHREQ_RESULT: msgID={msg}, authValue={value}, authReason=0, authVersion=1, desired_auth=0, error=(null),",
    ]


class TccPrompts(unittest.TestCase):
    def test_a_denied_safari_preflight_is_silent(self):
        out = tp.detect(request("2392.2", "kTCCServiceMicrophone", "yes", "com.apple.Safari", 0))
        self.assertEqual(out, {"prompts": [], "candidates": []})

    def test_a_request_left_not_determined_is_a_prompt_naming_app_and_service(self):
        out = tp.detect(request("1922.6", "kTCCServiceMicrophone", "no", "com.cmuxterm.app.nightly", 1))
        self.assertEqual(out["prompts"], [{"app": "com.cmuxterm.app.nightly", "service": "kTCCServiceMicrophone", "requests": 1}])

    def test_an_allowed_request_is_silent(self):
        self.assertEqual(tp.detect(request("1.1", "kTCCServiceScreenCapture", "no", "x.y", 2))["prompts"], [])

    def test_a_system_alert_trial_lists_the_not_determined_preflights(self):
        lines = request("1922.6", "kTCCServiceMicrophone", "yes", "com.cmuxterm.app.nightly", 1)
        self.assertEqual(tp.detect(lines, ['{"cause": "ok"}'])["candidates"], [])
        loud = tp.detect(lines, ['{"cause": "system_alert"}'])
        self.assertEqual(loud["candidates"][0]["app"], "com.cmuxterm.app.nightly")

    def test_exit_code_is_6_on_a_prompt(self):
        with tempfile.NamedTemporaryFile("w", suffix=".log") as f:
            f.write("\n".join(request("1.1", "kTCCServiceCamera", "no", "a.b", 1)))
            f.flush()
            self.assertEqual(tp.main([f.name]), 6)


if __name__ == "__main__":
    unittest.main()
