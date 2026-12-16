"""scripts/measure/ssvp-side-hub.py: a side copy whose device hub is not up says why.

screen-share-vs-pair.sh app=nightly read a host copy's hub as `NOT READY configured=true connecting=false
restoring=false running=false startup_error=null` and the presented leg then failed "the host app has no hub device
id", with nothing saying whether the copy was signed out (it never read or could not trade the staged session) or
signed in with a hub that stayed down. The line now carries the app's auth.status and the token store's state, and
never the account's email or a token.
"""
import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "measure" / "ssvp-side-hub.py"


def load():
    spec = importlib.util.spec_from_file_location("ssvp_side_hub", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


HUB_DOWN = {"hub": {"configured": True, "running": False, "startup_error": None, "restoring": False,
                    "connecting": False}}
HUB_UP = {"hub": {"configured": True, "running": True, "registered": True, "status": "ready",
                  "connection": "connected", "this_device": "dev-1", "devices": [{"id": "dev-1", "name": "Mac"}]}}


class SideHubTests(unittest.TestCase):
    def setUp(self):
        self.m = load()
        self.tmp = tempfile.mkdtemp()
        self.addCleanup(lambda: [os.remove(os.path.join(self.tmp, f)) for f in os.listdir(self.tmp)])

    def store(self, data):
        path = os.path.join(self.tmp, "credentials.json")
        with open(path, "w") as handle:
            json.dump(data, handle)
        return path

    def run_main(self, replies, store=""):
        calls = []

        def fake(vs, app, method, params):
            calls.append(method)
            return replies[method]

        out = []
        with mock.patch.object(self.m, "rpc", fake), mock.patch.object(self.m.time, "sleep", lambda s: None), \
                mock.patch.object(self.m, "app_log", lambda app, minutes: {"hub_log": ["device-hub: logged"]}), \
                mock.patch("builtins.print", lambda s: out.append(s)):
            self.m.main(["vs.py", "/x/copy.app", "--store", store, "--wait-s", "0"])
        return out[0], calls

    def test_a_hub_that_stays_down_reads_the_signed_out_account_and_the_untraded_session(self):
        store = self.store({"refreshToken": "secret-refresh"})
        line, calls = self.run_main({"mac_screen.state": HUB_DOWN, "auth.status": {
            "signed_in": False, "restoring": False, "email": "agent@example.com", "team_id": "t1"}}, store)
        self.assertTrue(line.startswith("NOT READY "), line)
        self.assertIn("auth_signed_in=false", line)
        self.assertIn("auth_restoring=false", line)
        self.assertIn('store="refresh token only"', line)
        self.assertNotIn("secret-refresh", line)
        self.assertNotIn("agent@example.com", line)
        self.assertNotIn("t1", line)
        self.assertEqual(calls, ["mac_screen.state", "auth.status"])

    def test_a_signed_in_copy_with_a_hub_down_says_so(self):
        store = self.store({"refreshToken": "r", "accessToken": "secret-access"})
        line, _ = self.run_main({"mac_screen.state": HUB_DOWN, "auth.status": {"signed_in": True, "restoring": False}},
                                store)
        self.assertIn("auth_signed_in=true", line)
        self.assertIn('store="refreshed"', line)
        self.assertNotIn("secret-access", line)

    def test_a_store_the_app_removed_reads_missing(self):
        line, _ = self.run_main({"mac_screen.state": HUB_DOWN, "auth.status": {"error": {"code": "method_not_found"}}},
                                os.path.join(self.tmp, "gone.json"))
        self.assertIn('auth_rpc_error="method_not_found"', line)
        self.assertIn('store="missing"', line)

    def test_a_ready_hub_asks_nothing_more_and_lists_no_devices(self):
        line, calls = self.run_main({"mac_screen.state": HUB_UP}, self.store({"refreshToken": "r"}))
        self.assertTrue(line.startswith("ready "), line)
        self.assertEqual(calls, ["mac_screen.state"])
        self.assertNotIn("devices", line)
        self.assertNotIn("dev-1", line)
        self.assertNotIn("store=", line)
        self.assertNotIn("hub_log", line)

    def test_a_hub_that_stays_down_carries_the_copys_device_hub_lines(self):
        line, _ = self.run_main({"mac_screen.state": HUB_DOWN, "auth.status": {"signed_in": True}})
        self.assertIn('hub_log=["device-hub: logged"]', line)

    def test_a_store_whose_refresh_token_the_app_dropped_reads_no_tokens(self):
        line, _ = self.run_main({"mac_screen.state": HUB_DOWN, "auth.status": {"signed_in": False}},
                                self.store({"other": "x"}))
        self.assertIn('store="no tokens"', line)

    def test_app_log_puts_the_auth_runtimes_lines_in_their_own_field(self):
        def fake_run(argv, **kw):
            if argv[0] == "pgrep":
                return mock.Mock(stdout="123\n")
            events = [{"subsystem": "com.cmuxterm.app.next", "category": "device-hub",
                       "eventMessage": "device hub not started: address set, signed in false, left hub false"}]
            events += [{"subsystem": "ai.manaflow.cmux", "category": "auth",
                        "eventMessage": f"Session validation timed out; preserving cached session {i}"}
                       for i in range(8)]
            return mock.Mock(stdout="\n".join(json.dumps(e) for e in events))

        with mock.patch.object(self.m.subprocess, "run", fake_run):
            row = self.m.app_log("/x/copy.app", 10)
        self.assertEqual(row["hub_log"],
                         ["device-hub: device hub not started: address set, signed in false, left hub false"])
        self.assertEqual(row["auth_log"], [f"auth: Session validation timed out; preserving cached session {i}"
                                           for i in range(2, 8)])

    def test_app_log_reads_only_the_copys_own_pids_and_keeps_the_last_lines(self):
        runs = []

        def fake_run(argv, **kw):
            runs.append(argv)
            if argv[0] == "pgrep":
                return mock.Mock(stdout="123\n456\n")
            events = [json.dumps({"category": "device-hub", "eventMessage": f"line {i}"}) for i in range(10)]
            events += [json.dumps({"category": "device-hub", "eventMessage": f"device hub list read: {n} devices"})
                       for n in (1, 2)]
            return mock.Mock(stdout="\n".join(["not json"] + events))

        with mock.patch.object(self.m.subprocess, "run", fake_run):
            row = self.m.app_log("/x/copy.app/", 10)
        self.assertEqual(runs[0][:2], ["pgrep", "-f"])
        self.assertEqual(runs[0][2], "/x/copy.app/Contents/MacOS/")
        self.assertIn("processIdentifier IN {123, 456}", runs[1][-1])
        self.assertIn('category IN {"device-hub", "share-host-device"}', runs[1][-1])
        self.assertIn('subsystem == "ai.manaflow.cmux" AND category == "auth"', runs[1][-1])
        self.assertEqual(row["hub_log"], [f"device-hub: line {i}" for i in range(2, 10)]
                         + ["device-hub: device hub list read: 2 devices"])

    def test_app_log_of_a_copy_that_is_gone_says_so(self):
        with mock.patch.object(self.m.subprocess, "run", lambda argv, **kw: mock.Mock(stdout="")):
            self.assertEqual(self.m.app_log("/x/copy.app", 10), {"hub_log": "the copy is not running"})

    def test_the_pair_script_hands_side_hub_the_staged_store(self):
        text = (ROOT / "scripts" / "measure" / "screen-share-vs-pair.sh").read_text()
        self.assertIn('side_store="$(cat "$out/token-store-path")"', text)
        self.assertIn('scripts/measure/ssvp-side-hub.py "$vs" "$side_app" --store "$side_store"', text)


if __name__ == "__main__":
    sys.exit(unittest.main())
