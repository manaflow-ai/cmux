# SPDX-License-Identifier: MIT
"""Task packs outside the repo (CUEVAL_TASK_DIRS) and their multi-page "site" fixture, without a model or display."""
import importlib.util
import json
import os
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock
from urllib.error import HTTPError
from urllib.request import Request, urlopen

if not __package__:  # Changed test files CI invokes this file directly.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from cueval import incremental as inc
from cueval import tasks as tasksmod

spec = importlib.util.spec_from_file_location("web_site", Path(__file__).resolve().parents[1] / "fixtures/web_site.py")
site = importlib.util.module_from_spec(spec)
spec.loader.exec_module(site)

TASK = {"id": "pack-chore", "split": "dev", "platforms": ["macos"], "instruction": "x",
        "setup": [{"fixture": "site", "name": "console", "site": "console"}], "checks": []}


def make_pack(d: str) -> str:
    pack = os.path.join(d, "pack")
    os.makedirs(os.path.join(pack, "sites", "console", "app"))
    with open(os.path.join(pack, "chore.json"), "w") as f:
        json.dump(TASK, f)
    Path(pack, "sites", "console", "index.html").write_text(
        "<html><head><title>Console</title></head><body><a href='app/token.html'>Token</a> {who}</body></html>")
    Path(pack, "sites", "console", "app", "token.html").write_text("<p>Token: <code>{bot_token}</code></p>")
    Path(pack, "secret.txt").write_text("outside the site")
    return pack


class SiteFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.pack = make_pack(self.tmp.name)
        self.state = os.path.join(self.tmp.name, "state.json")
        handler = site.make_handler(os.path.join(self.pack, "sites", "console"), self.state,
                                    {"bot_token": "xoxb-1-abc", "who": "<b>x</b>"})
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        self.addCleanup(self.server.server_close)
        t = threading.Thread(target=self.server.serve_forever, daemon=True)
        t.start()
        self.addCleanup(t.join)
        self.addCleanup(self.server.shutdown)
        self.url = f"http://127.0.0.1:{self.server.server_port}"

    def get(self, path):
        with urlopen(self.url + path, timeout=5) as r:
            return r.read().decode()

    def post(self, patch):
        req = Request(self.url + "/state", data=json.dumps(patch).encode(), headers={"Content-Type": "application/json"})
        with urlopen(req, timeout=5) as r:
            return r.status

    def test_pages_get_values_escaped_and_the_post_helper(self):
        index = self.get("/")
        self.assertIn("&lt;b&gt;x&lt;/b&gt;", index)
        self.assertLess(index.index("function post"), index.index("</head>"))
        self.assertIn("<code>xoxb-1-abc</code>", self.get("/app/token.html?x=1"))

    def test_nothing_outside_the_site_or_of_another_type_is_served(self):
        for path in ("/../../secret.txt", "/%2e%2e/secret.txt", "/missing.html", "/../chore.json"):
            with self.subTest(path=path), self.assertRaises(HTTPError) as err:
                self.get(path)
            self.assertEqual(err.exception.code, 404)

    def test_state_appears_on_the_first_visit_and_keeps_the_latest_post_per_key(self):
        self.assertFalse(os.path.exists(self.state))
        self.post({"_seq": 1, "visit": "/"})
        self.post({"_seq": 3, "scopes": ["chat:write"]})
        self.post({"_seq": 2, "scopes": []})
        self.post({"_seq": 4, "visit": "/app/token.html"})
        with open(self.state) as f:
            got = json.load(f)
        self.assertEqual((got["visited"], got["scopes"]), (["/", "/app/token.html"], ["chat:write"]))


class Packs(unittest.TestCase):
    def test_a_pack_loads_beside_the_repo_tasks_and_its_site_stays_inside_it(self):
        with tempfile.TemporaryDirectory() as d:
            pack = make_pack(d)
            with mock.patch.dict(os.environ, {tasksmod.TASK_DIRS_ENV: pack}):
                ids = [t["id"] for t in tasksmod.load_tasks(split="all")]
                self.assertIn("pack-chore", ids)
                self.assertGreater(len(ids), 1)
                self.assertEqual(tasksmod.site_root(TASK, "console"), os.path.realpath(os.path.join(pack, "sites", "console")))
                with self.assertRaises(SystemExit):
                    tasksmod.site_root(TASK, "../..")

    def test_the_same_id_in_two_folders_is_refused(self):
        with tempfile.TemporaryDirectory() as d:
            a, b = make_pack(os.path.join(d, "a")), make_pack(os.path.join(d, "b"))
            with mock.patch.dict(os.environ, {tasksmod.TASK_DIRS_ENV: os.pathsep.join([a, b])}),, \
                    self.assertRaises(SystemExit):
                tasksmod.load_tasks(split="all")

    def test_a_changed_page_moves_only_the_hash_of_the_tasks_that_serve_it(self):
        with tempfile.TemporaryDirectory() as d:
            pack = make_pack(d)
            with mock.patch.dict(os.environ, {tasksmod.TASK_DIRS_ENV: pack}):
                tasksmod.load_tasks(split="all")
                arm = {"id": "a"}
                other = {"id": "other", "setup": [{"fixture": "prefs", "name": "p"}]}
                before = (inc.case_hash(TASK, arm, "claude", "m", "macos", driver="r"),
                          inc.case_hash(other, arm, "claude", "m", "macos", driver="r"))
                Path(pack, "sites", "console", "app", "token.html").write_text("<p>changed {bot_token}</p>")
                after = (inc.case_hash(TASK, arm, "claude", "m", "macos", driver="r"),
                         inc.case_hash(other, arm, "claude", "m", "macos", driver="r"))
                self.assertNotEqual(before[0], after[0])
                self.assertEqual(before[1], after[1])
                names = [os.path.basename(p) for p in inc.fixture_files(TASK, "macos")]
                self.assertEqual(names, ["web_site.py", "token.html", "index.html"])


if __name__ == "__main__":
    unittest.main()
