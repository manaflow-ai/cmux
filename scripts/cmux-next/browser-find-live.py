#!/usr/bin/env python3
"""Check Find against a real Chromium tab in an isolated, running tagged DEBUG app.

    python3 scripts/cmux-next/browser-find-live.py --tag TAG [--app PATH]

Uses only the app's debug socket. Opens a loopback page and checks the actual
match positions, independent of the counter in the find bar.
"""

import argparse
from http.server import BaseHTTPRequestHandler
import os
import re
from socketserver import TCPServer
import threading

from bench_debug_rpc import debug_rpc
import build_names
from state_wait import wait_until


class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        page = b"""<!doctype html><title>Find fixture</title>
        <style>p { margin: 4000px 0 }</style>
        <p id="first">Quartz Bay</p><p id="second">Quartz Inlet</p>
        <p id="only">Larkspur Point</p>"""
        self.send_response(200)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(page)))
        self.end_headers()
        self.wfile.write(page)

    def log_message(self, *args):
        pass


def control_socket(tag, app):
    """The tagged app's control socket as its own identity names it (build_names): the app at
    `app` when given, else the reload build of `tag`; its state folder first, then its link."""
    home = os.path.expanduser("~")
    if app:
        name = build_names.of_app(app, home)["socket"]
    else:
        bundle_id = build_names.DEV_PREFIX + "." + re.sub(r"[^a-z0-9]+", ".", tag.lower()).strip(".")  # reload.sh's id
        name = build_names.names(bundle_id, tag, home)["socket"]
    paths = build_names.socket_paths(name, home)
    return next((path for path in paths if os.path.exists(path)), paths[-1])


def check(socket_path, url):
    def call(method, **params):
        result = debug_rpc(socket_path, method, params, timeout=20)
        if "error" in result:
            raise RuntimeError(result["error"])
        return result

    opened = call("action.run", action="openBrowser.chromium", args={"url": url}, focus=True)
    tab = opened["created"][0]

    def read(script):
        return call("browser.page.eval", tab=tab, script=script)["value"]

    wait_until(lambda: read("location.href") == url and read("!!document.getElementById('only')"),
               "Chromium fixture", timeout=30)
    failures = []

    def expect_visible(name, step):
        script = f"""(() => {{
            const r = document.getElementById('{name}').getBoundingClientRect();
            return r.top >= 0 && r.bottom <= innerHeight;
        }})()"""
        visible = wait_until(lambda: read(script), step, timeout=12, raise_on_timeout=False)
        print("PASS" if visible else "FAIL", step, "scrollY", read("scrollY"), flush=True)
        if not visible:
            failures.append(step)

    call("debug.key", key="f", modifiers=["command"])
    for letter in "larkspur":
        call("debug.key", key=letter)
    expect_visible("only", "typing reveals the sole match")
    read("window.scrollTo(0, 0)")
    call("debug.key", key="return")
    expect_visible("only", "Return reveals the sole match again")
    call("debug.key", key="escape")
    read("window.scrollTo(0, 0)")
    call("action.run", action="find", args={"text": "Quartz"})
    expect_visible("first", "find passes its text and reveals the first match")
    call("action.run", action="findNext")
    expect_visible("second", "Find Next reveals the second match")
    call("action.run", action="findNext")
    expect_visible("first", "Find Next wraps to the first match")
    call("action.run", action="findPrevious")
    expect_visible("second", "Find Previous wraps to the second match")
    # Returning focus to the page must not reopen Find at the first result.
    call("debug.key", key="f", modifiers=["command"])
    call("debug.key", key="escape")

    def dismissed():
        return not any(t["class"] == "FindPillButton" for t in call("debug.first_click")["targets"])

    if not wait_until(dismissed, "Find dismissed", timeout=12, raise_on_timeout=False):
        failures.append("Escape closes Find")
    expect_visible("second", "Escape keeps the current match in view")
    if failures:
        raise SystemExit("Failed: " + ", ".join(failures))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True)
    parser.add_argument("--app", help="the tagged app bundle (default: the reload build of --tag)")
    args = parser.parse_args()
    if not re.fullmatch(r"[a-zA-Z0-9_-]+", args.tag):
        parser.error("provide an isolated dev build tag")
    with TCPServer(("127.0.0.1", 0), Fixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            check(control_socket(args.tag, args.app), f"http://127.0.0.1:{server.server_address[1]}/")
        finally:
            server.shutdown()
