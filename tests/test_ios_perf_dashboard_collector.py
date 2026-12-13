#!/usr/bin/env python3
"""The iPhone performance dashboard's collector, cmux-next-ios/scripts/perf-dashboard.py, over real HTTP.

Aziz, 2026-12-06: the page stood at "Connecting" with every chart empty. Two functions in its script
were both named `describe` (the status line's and, added later, the benchmark scenario's): the later
one replaced the first, so the status line, the phone's label and the "Waiting for the phone" hint were
never written. Here the collector runs as a person runs it, takes a post as the app's sampler sends it
(PerfDashboardSampler.swift) and gives it back to the page; the page's script names each function once
and, where node is installed, is run against the collector to read its status line.

Run: python3 tests/test_ios_perf_dashboard_collector.py
"""
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "cmux-next-ios", "scripts", "perf-dashboard.py")

PAGE_DRIVER = r"""
const fs = require("fs"), http = require("http");
const base = process.argv[2], nodes = {};
// A stand-in page: every element and every member of one is an object that takes any read, write or call.
const make = () => { const target = function () {}; const own = { textContent: "", hidden: false, value: "", disabled: false };
  return new Proxy(target, {
    get: (t, k) => k in own ? own[k] : k === Symbol.toPrimitive ? () => 0 : k === Symbol.iterator ? function* () {} : k === "then" ? undefined
      : k === "length" ? 0 : ["children", "options", "childNodes"].includes(k) ? [] : typeof k === "symbol" ? undefined : (own[k] = make()),
    set: (t, k, v) => { own[k] = v; return true; }, has: () => true, apply: () => make(), construct: () => make() }); };
const node = id => nodes[id] || (nodes[id] = make());
global.document = make(); document.getElementById = node;
global.window = global; global.addEventListener = () => {}; global.matchMedia = () => ({ matches: false, addEventListener() {} });
global.getComputedStyle = () => ({ getPropertyValue: () => "#888888" }); global.devicePixelRatio = 1;
global.requestAnimationFrame = f => setTimeout(f, 16); global.ResizeObserver = class { observe() {} };
global.location = { host: "127.0.0.1", hostname: "127.0.0.1", protocol: "http:", search: "", hash: "", href: base + "/", origin: base };
global.localStorage = { getItem: () => null, setItem() {} };
global.fetch = (path, options) => new Promise((resolve, reject) => {
  const request = http.request(base + path, { method: (options && options.method) || "GET", headers: (options && options.headers) || {} }, response => {
    let body = ""; response.on("data", d => body += d);
    response.on("end", () => resolve({ ok: response.statusCode < 300, status: response.statusCode, json: async () => JSON.parse(body), text: async () => body })); });
  request.on("error", reject); request.end((options && options.body) || undefined); });
const said = [];
process.on("unhandledRejection", e => said.push("rejection: " + (e && e.message)));
try { eval(fs.readFileSync(process.argv[3], "utf8")); } catch (e) { said.push("threw: " + e.message); }
const started = Date.now();
(function look() {
  const text = node("statusText").textContent;
  if (text !== said[said.length - 1]) said.push(text);
  if (/^Receiving/.test(text) || Date.now() - started > 12000) { console.log(JSON.stringify(said)); process.exit(0); }
  setTimeout(look, 100);
})();
"""


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


class PerfDashboardCollector(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.mkdtemp(prefix="perf-dashboard-test-")
        self.addCleanup(shutil.rmtree, self.directory, True)
        self.port = free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.server = subprocess.Popen(
            [sys.executable, "-I", SCRIPT, "--port", str(self.port), "--bind", "127.0.0.1", "--dir", self.directory],
            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
        self.addCleanup(self.stop)
        deadline = time.time() + 20
        while True:
            try:
                self.get("/samples?since=0")
                break
            except OSError:
                if self.server.poll() is not None or time.time() > deadline:
                    self.fail(f"the collector did not start: {self.server.stderr.read() if self.server.poll() is not None else 'no answer in 20 s'}")
                time.sleep(0.1)

    def stop(self):
        self.server.terminate()
        try:
            self.server.wait(5)
        except subprocess.TimeoutExpired:
            self.server.kill()
        self.server.stderr.close()

    def get(self, path):
        with urllib.request.urlopen(self.base + path, timeout=5) as response:
            return response.read().decode()

    def post(self, path, value):
        request = urllib.request.Request(self.base + path, json.dumps(value).encode(), {"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=5) as response:
            return response.status

    def sample(self, at, events=()):
        # One second as PerfDashboardCore.sample() writes it.
        return {
            "t": at, "dt": 1.0, "active": True, "thermal": 0, "lowPower": False, "battery": 0.8, "charging": True,
            "mem": {"footprintMB": 112.5, "residentMB": 240.0, "availableMB": 2900.0, "warnings": 0},
            "cpu": {"process": 38.2, "main": 21.4, "threads": 41},
            "frames": {"fps": 118.0, "targetFps": 120.0, "dropped": 2, "hitchMsPerS": 4.1, "longestMs": 24.9, "stall50": 0, "stall250": 0},
            "gauges": {"chat.rows": 600}, "counts": {"chat.pagesIn": 2},
            "events": [{"t": at, "name": name, "detail": detail} for name, detail in events],
        }

    def page_script(self):
        scripts = re.findall(r"<script[^>]*>(.*?)</script>", self.get("/"), re.S)
        self.assertEqual(len(scripts), 1, "the page has one script")
        return scripts[0]

    def test_a_post_from_the_app_is_kept_and_given_to_the_page(self):
        empty = json.loads(self.get("/samples?since=0"))
        self.assertEqual((empty["samples"], empty["lastRt"]), ([], 0))
        now = time.time()
        body = {"v": 1, "device": {"model": "iPhone17,4", "os": "iOS 27.2", "bundle": "dev.cmux.mobile", "session": "abcd1234"},
                "samples": [self.sample(now - 1, [("perf.start", "")]), self.sample(now, [("chat.bench", "stream fling-up")])]}
        self.assertEqual(self.post("/ingest", body), 200)
        got = json.loads(self.get("/samples?since=0"))
        self.assertEqual(len(got["samples"]), 2)
        self.assertEqual(got["device"]["model"], "iPhone17,4")
        last = got["samples"][-1]
        self.assertEqual((last["mem"]["footprintMB"], last["cpu"]["main"], last["frames"]["longestMs"]), (112.5, 21.4, 24.9))
        self.assertEqual(last["gauges"], {"chat.rows": 600})
        self.assertEqual(last["events"][0]["name"], "chat.bench")
        self.assertGreater(got["lastRt"], now - 5)
        # Only what came after the page's last read.
        self.assertEqual(json.loads(self.get(f"/samples?since={got['next']}"))["samples"], [])
        self.assertIn("112.5", self.get("/export.csv"))

    def test_a_second_sent_twice_is_kept_once(self):
        # The app posts again what it had no answer for within 3 s; the first post may have arrived all the same.
        now = time.time()
        device = {"model": "iPhone17,4", "session": "abcd1234"}
        first = {"v": 1, "device": device, "samples": [self.sample(now - 2), self.sample(now - 1)]}
        again = {"v": 1, "device": device, "samples": [self.sample(now - 2), self.sample(now - 1), self.sample(now)]}
        self.assertEqual((self.post("/ingest", first), self.post("/ingest", again)), (200, 200))
        self.assertEqual(len(json.loads(self.get("/samples?since=0"))["samples"]), 3)
        with open(os.path.join(self.directory, os.listdir(self.directory)[0])) as handle:
            self.assertEqual(len(handle.read().splitlines()), 3, "the file has each second once")
        # Another launch's second at the same instant is its own.
        other = {"v": 1, "device": {"model": "iPhone17,4", "session": "ffff0000"}, "samples": [self.sample(now)]}
        self.assertEqual(self.post("/ingest", other), 200)
        self.assertEqual(len(json.loads(self.get("/samples?since=0"))["samples"]), 4)

    def test_what_held_the_main_thread_is_kept_within_bounds(self):
        # A second with a stall, as PerfDashboardCore.sample() writes it since the stall sampler posts too.
        now = time.time()
        second = self.sample(now)
        second.update({
            "screen": "chat",
            "ledger": {"frames": 58, "moving": 40, "cpuP50": 3.1, "cpuP99": 41.5, "cpuMax": 118.2, "over16": 2, "late": 1, "lateMs": 103.4, "slow": 0},
            "holds": {"n": 3, "ms": 160.5, "cpuMs": 139.0, "maxMs": 120.3, "n25": 1, "n100": 1},
            "causes": [{"c": "ChatTranscriptList.reload()", "ms": 120.3, "cpu": 80.1, "n": 1}, {"c": 7, "ms": 1}, "no"],
            "roots": [{"c": "FrameClock.tick(_:)", "ms": 120.3}],
            "stalls": [{"t": now, "ms": 120.3, "cpuMs": 118.0, "stacks": 28, "gapMs": 4.6, "tracking": True, "screen": "chat",
                        "parts": [{"c": "ChatTranscriptList.reload()", "ms": 120.3, "stack": "f ← g ← " + "x" * 5000, "more": {"no": 1}}],
                        "roots": [{"c": "FrameClock.tick(_:)", "ms": 120.3}], "title": "not a field"},
                       {"ms": "long"}],
        })
        self.assertEqual(self.post("/ingest", {"v": 1, "device": {"model": "iPhone17,4"}, "samples": [second, dict(self.sample(now + 1), screen="A chat's title")]}), 200)
        first, after = json.loads(self.get("/samples?since=0"))["samples"]
        self.assertEqual((first["screen"], first["ledger"]["lateMs"], first["holds"]["maxMs"]), ("chat", 103.4, 120.3))
        self.assertEqual(first["causes"], [{"c": "ChatTranscriptList.reload()", "ms": 120.3, "n": 1, "cpu": 80.1}])
        self.assertEqual(len(first["stalls"]), 1, "a stall with no length is dropped")
        stall = first["stalls"][0]
        self.assertEqual((stall["ms"], stall["cpuMs"], stall["stacks"], stall["tracking"], stall["screen"]), (120.3, 118.0, 28, True, "chat"))
        self.assertEqual(sorted(stall), ["cpuMs", "gapMs", "ms", "parts", "roots", "screen", "stacks", "t", "tracking"], "only the known fields")
        self.assertEqual(sorted(stall["parts"][0]), ["c", "ms", "stack"])
        self.assertEqual(len(stall["parts"][0]["stack"]), 2400, "a stack is cut to its bound")
        self.assertNotIn("screen", after, "a screen is one of the app's fixed words, never free text")
        # The file a script reads later has them too, and the page's export still works.
        with open(os.path.join(self.directory, os.listdir(self.directory)[0]), encoding="utf-8") as handle:
            rows = [json.loads(line) for line in handle]
        self.assertEqual(rows[0]["sample"]["stalls"][0]["parts"][0]["c"], "ChatTranscriptList.reload()")
        self.assertIn("112.5", self.get("/export.csv"))

    def test_the_pages_script_names_each_function_once(self):
        names = re.findall(r"^\s*(?:async\s+)?function\s+([A-Za-z_$][\w$]*)\s*\(", self.page_script(), re.M)
        twice = sorted({name for name in names if names.count(name) > 1})
        self.assertEqual(twice, [], "a later function of the same name replaces the earlier one (the status line stood at Connecting)")
        self.assertIn("describe", names)

    @unittest.skipUnless(shutil.which("node"), "node is not installed: the page's script is not run here")
    def test_the_page_says_waiting_and_then_receiving(self):
        script = os.path.join(self.directory, "page.js")
        driver = os.path.join(self.directory, "driver.js")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write(self.page_script())
        with open(driver, "w", encoding="utf-8") as handle:
            handle.write(PAGE_DRIVER)
        page = subprocess.Popen(["node", driver, self.base, script], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        time.sleep(2.5)
        self.post("/ingest", {"v": 1, "device": {"model": "iPhone17,4"}, "samples": [self.sample(time.time())]})
        out, err = page.communicate(timeout=30)
        said = json.loads(out.strip().splitlines()[-1]) if out.strip() else []
        self.assertIn("Waiting for the phone", said, f"the status line with no sample yet: {said} {err[-400:]}")
        self.assertTrue(said and said[-1].startswith("Receiving"), f"the status line after a sample arrived: {said} {err[-400:]}")
        self.assertFalse([line for line in said if line.startswith(("threw", "rejection"))], said)


if __name__ == "__main__":
    unittest.main()
