"""device-hub-logs.py prints the hub's `relay entitlement` and `relay mint` lines, and nothing else."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/cmux-next/device-hub-logs.py"


def event(ts, message):
    return {"timestamp": ts, "$metadata": {"message": message, "url": "https://hub.example/v1/me", "coloCode": "SJC"}}


class DeviceHubLogs(unittest.TestCase):
    def run_on(self, events):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "events.json"
            path.write_text(json.dumps(events))
            out = subprocess.run([sys.executable, "-I", str(SCRIPT), "--events", str(path)], capture_output=True, text=True, check=True).stdout
        head, *rest = out.splitlines()
        return json.loads(head), "\n".join(rest)

    def test_paid_with_no_key_names_the_cause(self):
        head, body = self.run_on([
            event(1, "relay entitlement: paid"),
            event(2, "relay mint: platform failed (status 502 turn_mint_failed)"),
            event(3, "relay mint: none (no local key)"),
            event(4, "relay mint: local failed (turn 401)"),
        ])
        self.assertEqual((head["entitlement_lines"], head["mint_lines"]), (1, 3))
        for line in ("relay entitlement: paid", "relay mint: platform failed (status 502 turn_mint_failed)",
                     "relay mint: none (no local key)", "relay mint: local failed (turn 401)"):
            self.assertIn(f"| {line} | /v1/me | - | SJC |", body)

    def test_lines_off_the_shape_are_never_printed(self):
        head, body = self.run_on([
            event(1, "relay mint: local failed (token=abc/def?x)"),
            event(2, "relay mint: other (x)"),
            event(3, "relay entitlement: paid user 42"),
        ])
        self.assertEqual((head["entitlement_lines"], head["mint_lines"]), (0, 0))
        self.assertNotIn("abc", body)
        self.assertNotIn("user 42", body)

    def test_routes_table_hides_ids_and_reads_wall_time(self):
        dev = "6f1c2a9e-4b7d-4e0a-9c3f-1a2b3c4d5e6f"
        inv = lambda ms, cpu, status, path: {"timestamp": 1, "$workers": {
            "eventType": "fetch", "entrypoint": "UserDo", "outcome": "ok", "wallTimeMs": ms, "cpuTimeMs": cpu,
            "event": {"request": {"url": f"https://hub.example{path}", "method": "GET"}, "response": {"status": status}}}}
        head, body = self.run_on([inv(15000, 3, 101, "/v1/user/ws"), inv(20, 2, 101, "/v1/user/ws"),
                                  inv(40, 30, 200, f"/v1/devices/{dev}/mac-screen")])
        self.assertIn("| UserDo | GET | /v1/user/ws | 101 | ok | 2 | 15000 / 15000 / 15000 | 3 / 3 |", body)
        self.assertIn("| UserDo | GET | /v1/devices/:id/mac-screen | 200 | ok | 1 |", body)
        self.assertNotIn(dev, body)

    def test_socket_open_lines_are_timed(self):
        ev = lambda m: {"timestamp": 1, "$metadata": {"type": "cf-worker", "message": m}, "$workers": {"eventType": "fetch"}}
        head, body = self.run_on([ev("device-hub: socket open 101 in 40 ms"), ev("device-hub: socket open 101 in 14900 ms"),
                                  ev("device-hub: socket open failed in 15001 ms"), ev("device-hub: socket accepted in 3 ms (31 sockets)"),
                                  ev("device-hub: socket open 101 in 9 ms for someone@example.com")])
        self.assertIn("| socket open (Worker) | 101 | 2 | ", body)
        self.assertIn("/ 14900 | - |", body)
        self.assertIn("| socket open (Worker) | failed | 1 | ", body)
        self.assertIn("| socket accepted (User DO) | 101 | 1 | 3 / 3 / 3 | 31 / 31 |", body)
        self.assertNotIn("example.com", body)

    def test_event_shapes_name_fields_never_values(self):
        dev = "6f1c2a9e-4b7d-4e0a-9c3f-1a2b3c4d5e6f"
        head, body = self.run_on([{"timestamp": 1, "$metadata": {"type": "cf-worker", "message": "secret text"},
                                   "$workers": {"eventType": "fetch", "wallTimeMs": 7, dev: {"x": 1},
                                                "event": {"request": {"url": f"https://hub.example/v1/devices/{dev}"}}}}])
        self.assertIn("| cf-worker | fetch | 1 |", body)
        self.assertIn("$workers.wallTimeMs (1)", body)
        self.assertIn("$workers.event.request.url (1)", body)
        self.assertNotIn(dev, body)
        self.assertNotIn("secret text", body)


if __name__ == "__main__":
    unittest.main()
