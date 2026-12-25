#!/usr/bin/env python3
"""cmux NEXT Stable's UI tests: a person's first session, driven on the real signed app (stable-next.yml).

The app is the exact DMG stable publishes (Developer ID, or ad hoc in a dry run), launched from a
fresh home by scripts/ci/fresh_home_launch_smoke.py (the first workspace's composer must work, Home must open
and draw from there, no crash). Then, in the same launch and from Home, this runs the session a new user has, through the app's release control socket (the methods
every release build serves: action.run, snapshot.get, browser.page.state, browser.page.eval,
settings.open, palette.query, system.ping, renderers.list, renderers.profile) and the CLI the app bundles
(Contents/Resources/bin/cmux), and checks each step's result in the app's own state, not only that a
call returned:

  terminal   New Tab opens a terminal tab in the shown workspace
  echo       a command typed into that terminal runs in its shell and its output is on screen
  split      Split Right adds a pane beside it
  chromium   a page served on 127.0.0.1 loads in a Chromium tab (title and URL)
  webkit     the same page loads in a WebKit tab
  markdown   a Markdown file opened in the shown pane (file.open) renders its content (its page's DOM holds it)
  cli_open   `cmux open FILE` with the bundled CLI shows that file's tab, selected
  diff       the diff viewer opened there on a git repo (openDiffViewer) renders its change (the same)
  code       a Python file opened there renders in the code editor page (cmux.editor; the same)
  text       a plain text file renders in the same editor page (the same)
  image      a PNG opens in an image tab whose document holds the decoded image at its size (browser.page.eval)
  pdf        a PDF opens in a tab whose document is the PDF viewer (its content type and plugin element)
  palette    the command palette finds Settings
  settings   Settings opens
  sidebar    the sidebar hides and shows again
  close      Close Tab removes the selected tab
  home       Home shows again
  alive      the app answers a ping in under 2 s after all of it
  quit       Quit ends the app with status 0 within 30 s

A screenshot after each step (shot-<n>-<step>.png) and a screen recording of the whole session
(session.mov) are evidence, never the verdict (screencapture may lack the Screen Recording grant). An unattended run
on a Mac without the MDM screen-capture bypass takes neither (the smoke's screenshot_refusal).
The report (report.json "journey") lists every step with its detail.

markdown, diff, code and text read the viewer page's DOM node count with renderers.profile, which a release build
serves only with the hidden CMUXPageProfiler default: the app is launched with -CMUXPageProfiler YES (the
argument domain; nothing is written). A viewer that only draws its frame, the blank-page class of bug
(the page's config call fails, its script throws, a chunk is missing), stays far under the bound. image and
pdf open in WebKit tabs, read with browser.page.eval: a tab that never loaded its file has no such document.

Usage: stable_next_ui_journey.py --dmg DMG|--app APP --out DIR [--seconds S] [--startup-timeout S]
Exit 0: every step passed and the app never crashed. 1: a step failed or the app crashed.
3: it could not run (no GUI session, no app, a signing keychain present).
"""
from __future__ import annotations

import http.server
import importlib.util
import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time
import zlib
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
from ci_process_tree import terminate as terminate_tree  # noqa: E402

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("fresh_home_launch_smoke", HERE / "fresh_home_launch_smoke.py")
smoke = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(smoke)

TITLE = "cmux stable ui journey"
ECHO_OUTPUT = "cmux-stable-42"
# The typed command holds $((6*7)), never "-42": only the shell's output matches.
ECHO_COMMAND = "echo cmux-stable-$((6*7))"
STEP_TIMEOUT = 45.0
# The viewer fixtures and the DOM node counts they must reach. Measured on 1.0.0-nightly.4680110030101
# (a fleet Mac, renderers.profile Nodes): the markdown page holds 67 nodes for an empty file and 868 to 935
# for these 200 items; the diff page 131 for a clean repo, 1294 for a 1-line change and 1397 to 2819 for this
# 120-line one (it draws only the rows its pane shows). A page whose script never ran holds fewer still.
MARKDOWN_ITEMS = 200
MARKDOWN_MIN_NODES = 400
DIFF_LINES = 120
DIFF_MIN_NODES = 600
# The code and text editor page (cmux.editor), same build and host: 825 nodes for CODE_FUNCTIONS functions, 1044
# for TEXT_LINES lines and 1526 for an empty file; 30 to 90 with the page's script removed (its frame only).
CODE_FUNCTIONS = 80
TEXT_LINES = 150
EDITOR_MIN_NODES = 300
# The image fixture's size: the image tab's <img> reports it once WebKit decoded the file's header.
IMAGE_SIZE = (320, 200)
# What a WebKit file tab's document is: its type, its images' (complete, width, height), its plugin elements.
FILE_DOCUMENT_SCRIPT = ("JSON.stringify({type: document.contentType, images: [...document.images].map("
                        "i => [i.complete, i.naturalWidth, i.naturalHeight]), embeds: document.embeds.length})")
VIEWER_TIMEOUT = 60.0
PROFILER_ARGS = ["-CMUXPageProfiler", "YES"]
RECORD_SECONDS = 600
_UNREAD = object()  # Journey._refused before the capture gate is read


class Journey:
    def __init__(self, process, socket_path: Path, env: dict, app: Path, out: Path | None, report: dict):
        self.process, self.socket_path, self.env, self.app = process, socket_path, env, app
        self.out = out
        self.report = report
        self.steps: list[dict] = []
        self.cli = app / "Contents" / "Resources" / "bin" / "cmux"
        self.recorder = None
        # The smoke's own capture gate: `screencapture` from a CI job is charged to the runner's bash, so on a screen
        # nobody watches macOS leaves '"bash" is requesting to bypass the system private window picker' up for days.
        self.refusal = smoke.screenshot_refusal
        self._refused = _UNREAD

    # --- transport ---------------------------------------------------------------------------
    def call(self, method: str, params: dict | None = None, timeout: float = 30.0) -> dict:
        """One request on the release control socket: the result, or {"error": ...}."""
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
                sock.settimeout(timeout)
                sock.connect(str(self.socket_path))
                sock.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                buffer = b""
                while b"\n" not in buffer:
                    chunk = sock.recv(1 << 20)
                    if not chunk:
                        break
                    buffer += chunk
            reply = json.loads(buffer.split(b"\n", 1)[0])
        except (OSError, ValueError) as error:
            return {"error": str(error)}
        if reply.get("ok") is False or "error" in reply and reply.get("error"):
            return {"error": reply.get("error")}
        result = reply.get("result")
        return result if isinstance(result, dict) else {"value": result}

    def run_action(self, action: str, args: dict | None = None, timeout: float = STEP_TIMEOUT) -> dict:
        params = {"action": action, "focus": True}
        if args:
            params["args"] = args
        return self.call("action.run", params, timeout=timeout)

    def cmux(self, *argv: str, timeout: float = 60.0) -> tuple[int, str]:
        """The app's own CLI, in the app's environment, so it reaches this build's session."""
        try:
            done = run_bounded([str(self.cli), *argv], env={**self.env, "CMUX_NEXT_SOCKET_PATH": str(self.socket_path)},
                                  cwd=self.env["HOME"], capture_output=True, text=True, timeout=timeout)
            return done.returncode, (done.stdout + done.stderr).strip()
        except (OSError, subprocess.SubprocessError) as error:
            return 127, str(error)

    @staticmethod
    def wait(probe, seconds: float = STEP_TIMEOUT, every: float = 0.5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            value = probe()
            if value:
                return value
            time.sleep(every)
        return None

    # --- state reads -------------------------------------------------------------------------
    def snap(self) -> dict:
        return self.call("snapshot.get")

    def shown_panes(self, snap: dict | None = None) -> list[dict]:
        topology = (snap or self.snap()).get("topology") or {}
        shown = {w.get("workspace") for w in topology.get("windows") or [] if isinstance(w, dict) and w.get("visible")}
        panes = []
        for workspace in topology.get("workspaces") or []:
            if isinstance(workspace, dict) and workspace.get("id") in shown:
                for screen in workspace.get("screens") or []:
                    panes.extend(p for p in (screen or {}).get("panes") or [] if isinstance(p, dict))
        return panes

    def shown_tabs(self) -> list[dict]:
        return [t for p in self.shown_panes() for t in p.get("tabs") or [] if isinstance(t, dict)]

    def selected_tabs(self) -> list[dict]:
        return [t for p in self.shown_panes() for t in p.get("tabs") or []
                if isinstance(t, dict) and t.get("id") == p.get("selected_tab")]

    # --- evidence ----------------------------------------------------------------------------
    def capture_refused(self) -> str | None:
        """Why this run takes no screenshot or recording (the gate, read once and said once), or None."""
        if self._refused is _UNREAD:
            self._refused = self.refusal()
            if self._refused:
                smoke.log(f"journey: no screenshots or session recording: {self._refused}")
        return self._refused

    def shot(self, name: str) -> None:
        if self.out is None or shutil.which("screencapture") is None or self.capture_refused():
            return
        path = self.out / f"shot-{len(self.steps):02d}-{name}.png"
        try:
            run_bounded(["screencapture", "-x", str(path)], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20)
        except (OSError, subprocess.SubprocessError):
            pass

    def start_recording(self) -> None:
        if self.out is None or shutil.which("screencapture") is None or self.capture_refused():
            return
        try:
            self.recorder = subprocess.Popen(["screencapture", "-x", "-v", "-V", str(RECORD_SECONDS), str(self.out / "session.mov")],
                                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL, start_new_session=True)
        except OSError:
            self.recorder = None

    def stop_recording(self) -> None:
        if self.recorder is None or self.recorder.poll() is not None:
            return
        self.recorder.send_signal(signal.SIGINT)  # screencapture finishes the movie on SIGINT
        try:
            self.recorder.wait(timeout=20)
        except subprocess.TimeoutExpired:
            terminate_tree(self.recorder)

    def step(self, name: str, ok: bool, detail=None) -> bool:
        self.steps.append({"step": name, "ok": bool(ok), "detail": detail})
        smoke.log(f"journey {name:9s} {'ok' if ok else 'FAIL'} {json.dumps(detail, default=str)[:400] if detail is not None else ''}")
        self.shot(name)
        return bool(ok)

    # --- the session -------------------------------------------------------------------------
    def serve_page(self) -> tuple[http.server.ThreadingHTTPServer, str]:
        root = Path(self.env["TMPDIR"]) / "www"
        root.mkdir(parents=True, exist_ok=True)
        (root / "index.html").write_text(f"<!doctype html><title>{TITLE}</title><h1>{TITLE}</h1>", encoding="utf-8")

        class Handler(http.server.SimpleHTTPRequestHandler):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, directory=str(root), **kwargs)

            def log_message(self, *_args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()
        return server, f"http://127.0.0.1:{server.server_address[1]}/"

    def page_loaded(self, url: str):
        state = self.call("browser.page.state")
        return state if state.get("title") == TITLE and str(state.get("url", "")).startswith(url) else None

    def viewer_nodes(self, host: str) -> dict | None:
        """The newest shown cmux-page://HOST/ page and its DOM node count, once one is shown."""
        listed = self.call("renderers.list", {"interval_ms": 0})
        pages = [p for p in listed.get("pages") or [] if isinstance(p, dict)
                 and str(p.get("url", "")).startswith(f"cmux-page://{host}/") and not p.get("hidden")]
        if not pages:
            return None
        page = max(pages, key=lambda p: int(p.get("browser") or 0))
        profile = self.call("renderers.profile", {"browser": page.get("browser")}, timeout=50)
        nodes = (profile.get("metrics") or {}).get("Nodes")
        return {"browser": page.get("browser"), "url": page.get("url"), "nodes": nodes,
                "error": profile.get("error")}

    def open_in_shown_pane(self, action: str, args: dict) -> dict:
        """Runs ACTION in the pane the shown workspace selects last (the File menu's and the pane toolbar's path),
        over this app's own socket. The CLI's own open is the cli_open step."""
        panes = self.shown_panes()
        if not panes:
            return {"error": "no shown pane"}
        params = {"action": action, "args": args, "focus": True, "wait": True, "target": "pane:" + str(panes[-1].get("id"))}
        return self.call("action.run", params, timeout=STEP_TIMEOUT)

    def cli_open_step(self, path: Path) -> None:
        """`cmux open --focus true FILE` with the bundled CLI, as a person types it: the file's tab must show, selected.

        `--focus true`: the CLI sends focus for a person in a terminal and none for an agent or a script (no terminal),
        and this subprocess has none; without focus the app keeps the view and the tab opens unselected, which the
        reply's `background` says (a fleet Mac, 2026-12-02: "opened", and nothing on screen).
        `--app-socket`: the CLI reads the app's socket from its bundle (or CMUX_SOCKET_PATH, which the app sets in its
        own terminals), never from CMUX_NEXT_SOCKET_PATH, the variable the smoke launches the app with. Without it the
        CLI asked the build's default socket, and on a host where another copy of the build ran there it answered
        "opened" for that copy while this app showed nothing (a fleet Mac, 2026-12-02)."""
        code, text = self.cmux("--app-socket", str(self.socket_path), "open", "--focus", "true", str(path))
        names = file_tab_titles(path)
        tab = self.wait(lambda: next((t for t in self.selected_tabs() if str(t.get("title") or "") in names), None),
                        VIEWER_TIMEOUT) if code == 0 else None
        self.step("cli_open", bool(tab), {"status": code, "reply": text[-400:], "tab": tab,
                                          "selected": [{k: t.get(k) for k in ("id", "kind", "page", "title")} for t in self.selected_tabs()]})

    def viewer_step(self, name: str, host: str, opened: dict, minimum: int) -> None:
        """Passes once the viewer's DOM holds at least MINIMUM nodes; the last reading is the detail."""
        last: dict = {}

        def rendered():
            reading = self.viewer_nodes(host)
            if reading is not None:
                last.clear()
                last.update(reading)
            return reading if reading and isinstance(reading.get("nodes"), (int, float)) and reading["nodes"] >= minimum else None

        done = self.wait(rendered, VIEWER_TIMEOUT, every=1.0) if "error" not in opened else None
        detail = {"open": opened, "min_nodes": minimum, "page": last or None}
        if not done:  # what was there instead: every renderer page, and the selected tabs
            listed = self.call("renderers.list", {"interval_ms": 0})
            detail["pages"] = [{k: p.get(k) for k in ("browser", "url", "hidden")} for p in listed.get("pages") or []
                               if isinstance(p, dict)] or listed.get("error")
            detail["selected"] = [{k: t.get(k) for k in ("id", "kind", "page", "title", "url")} for t in self.selected_tabs()]
        self.step(name, bool(done), detail)

    def file_document(self, tab: str | None) -> dict | None:
        """The file tab's document (FILE_DOCUMENT_SCRIPT), or None before it answers."""
        if not tab:
            return None
        value = self.call("browser.page.eval", {"tab": tab, "script": FILE_DOCUMENT_SCRIPT}).get("value")
        try:
            document = json.loads(value) if isinstance(value, str) else None
        except ValueError:
            return None
        return document if isinstance(document, dict) else None

    def file_tab_step(self, name: str, path: Path, expected) -> None:
        """Opens PATH in the shown pane; passes once its tab's document satisfies EXPECTED (image and PDF tabs)."""
        opened = self.open_in_shown_pane("file.open", {"path": str(path)})
        made = [str(i) for i in opened.get("created") or [] if str(i).startswith("tab_")]
        last: dict = {}

        def loaded():
            tab = made[-1] if made else next((str(t.get("id")) for t in self.selected_tabs()
                                              if str(t.get("url") or "").endswith("/" + path.name)), None)
            document = self.file_document(tab)
            last.update({"tab": tab, "document": document})
            return document if document and expected(document) else None

        done = self.wait(loaded, VIEWER_TIMEOUT, every=1.0) if "error" not in opened else None
        detail = {"open": opened, "read": last or None}
        if not done:
            detail["selected"] = [{k: t.get(k) for k in ("id", "kind", "page", "title", "url")} for t in self.selected_tabs()]
        self.step(name, bool(done), detail)

    def file_fixtures(self) -> dict[str, Path]:
        """A Python file, a text file, a PNG of IMAGE_SIZE and a one-page PDF, for the code, text, image and pdf steps."""
        root = Path(self.env["TMPDIR"]) / "viewers"
        root.mkdir(parents=True, exist_ok=True)
        files = {"code": root / "stable-journey.py", "text": root / "stable-journey.txt",
                 "image": root / "stable-journey.png", "pdf": root / "stable-journey.pdf"}
        files["code"].write_text("".join(f"def f{i}(x):\n    return x * {i}\n\n" for i in range(CODE_FUNCTIONS)), encoding="utf-8")
        files["text"].write_text("".join(f"plain text line {i}\n" for i in range(TEXT_LINES)), encoding="utf-8")
        files["image"].write_bytes(png(*IMAGE_SIZE))
        files["pdf"].write_bytes(pdf("cmux stable journey"))
        return files

    def viewer_fixtures(self) -> tuple[Path, Path]:
        """A Markdown file of MARKDOWN_ITEMS items and a git repo with DIFF_LINES changed lines."""
        root = Path(self.env["TMPDIR"]) / "viewers"
        repo = root / "repo"
        repo.mkdir(parents=True, exist_ok=True)
        doc = root / "stable-journey.md"
        doc.write_text("# cmux stable journey\n\n" + "".join(f"- item {i}\n" for i in range(MARKDOWN_ITEMS)), encoding="utf-8")
        git = ["git", "-C", str(repo), "-c", "user.email=journey@cmux.invalid", "-c", "user.name=journey",
               "-c", "commit.gpgsign=false", "-c", "init.defaultBranch=main"]
        (repo / "a.txt").write_text("".join(f"line {i}\n" for i in range(DIFF_LINES)), encoding="utf-8")
        for argv in (["init", "-q"], ["add", "a.txt"], ["commit", "-qm", "init"]):
            # Its own session, so a timeout stops git and anything it started (tests/test_ci_timeout_kills_tree.py).
            process = subprocess.Popen(git + argv, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                       start_new_session=True)
            try:
                process.wait(timeout=30)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass  # the group is gone (macOS answers EPERM, not ESRCH, when only a zombie is left)
                process.wait()
        (repo / "a.txt").write_text("".join(f"changed line {i}\n" for i in range(DIFF_LINES)), encoding="utf-8")
        return doc, repo

    def terminal_id(self, before: set[str]) -> str | None:
        code, text = self.cmux("terminal", "list", "--json")
        if code != 0:
            return None
        try:
            value = json.loads(text.splitlines()[-1])
        except (ValueError, IndexError):
            return None
        records = value if isinstance(value, list) else value.get("terminals") or value.get("items") or []
        ids = [str(r.get("id") or r.get("term_id") or "") for r in records if isinstance(r, dict)]
        fresh = [i for i in ids if i and i not in before]
        return (fresh or [i for i in ids if i] or [None])[-1]

    def run(self) -> list[str]:
        self.start_recording()
        try:
            self.session()
        finally:
            self.quit()
            self.stop_recording()
        self.report["journey"] = self.steps
        return [f"UI step {s['step']} failed: {json.dumps(s['detail'], default=str)[:300]}" for s in self.steps if not s["ok"]]

    def session(self) -> None:
        code, listed = self.cmux("terminal", "list", "--json")
        terms_before = set()
        if code == 0:
            terms_before = {part for part in listed.replace('"', " ").split() if part.startswith(("term_", "t_"))}
        opened = self.run_action("newTab")
        # From Home, New Tab opens a new workspace with one tab, so the shown tab count does not grow:
        # the tab the action made must be the one selected in a shown pane.
        made = [str(i) for i in opened.get("created") or [] if str(i).startswith("tab_")]
        shown = self.wait(lambda: made and made[-1] in {str(t.get("id")) for t in self.selected_tabs()})
        self.step("terminal", bool(shown) and "error" not in opened,
                  {"run": opened, "selected": [t.get("id") for t in self.selected_tabs()]})

        term = self.wait(lambda: self.terminal_id(terms_before), 30)
        typed = self.cmux("terminal", term, "write", "--text", ECHO_COMMAND + "\n") if term else (1, "no terminal id")
        seen = self.cmux("terminal", term, "screen", "wait", "--pattern", ECHO_OUTPUT, "--timeout-ms", "30000",
                         timeout=45) if term and typed[0] == 0 else (1, "not typed")
        self.step("echo", seen[0] == 0, {"terminal": term, "write": typed[1][-200:], "screen_wait": seen[1][-300:]})

        panes_before = len(self.shown_panes())
        split = self.run_action("splitRight")
        more = self.wait(lambda: len(self.shown_panes()) > panes_before)
        self.step("split", bool(more) and "error" not in split, {"run": split, "panes_before": panes_before,
                                                                 "panes_after": len(self.shown_panes())})

        server, page = self.serve_page()
        try:
            opened = self.run_action("openBrowser", {"url": page + "?chromium", "engine": "cef"}, timeout=90)
            state = self.wait(lambda: self.page_loaded(page + "?chromium"), 90)
            self.step("chromium", bool(state) and "error" not in opened,
                      {"run": opened, "state": state or self.call("browser.page.state")})
            opened = self.run_action("openBrowser", {"url": page + "?webkit", "engine": "webkit"})
            state = self.wait(lambda: self.page_loaded(page + "?webkit"))
            self.step("webkit", bool(state) and "error" not in opened,
                      {"run": opened, "state": state or self.call("browser.page.state")})
        finally:
            server.shutdown()

        doc, repo = self.viewer_fixtures()
        self.viewer_step("markdown", "cmux.markdown", self.open_in_shown_pane("file.open", {"path": str(doc)}), MARKDOWN_MIN_NODES)
        cli_doc = doc.with_name("stable-journey-cli.md")
        cli_doc.write_text("# cmux open\n\nOpened with the bundled CLI.\n", encoding="utf-8")
        self.cli_open_step(cli_doc)
        self.viewer_step("diff", "cmux.diff", self.open_in_shown_pane("openDiffViewer", {"path": str(repo)}), DIFF_MIN_NODES)
        files = self.file_fixtures()
        self.viewer_step("code", "cmux.editor", self.open_in_shown_pane("file.open", {"path": str(files["code"])}), EDITOR_MIN_NODES)
        self.viewer_step("text", "cmux.editor", self.open_in_shown_pane("file.open", {"path": str(files["text"])}), EDITOR_MIN_NODES)
        self.file_tab_step("image", files["image"], image_shown)
        self.file_tab_step("pdf", files["pdf"], pdf_shown)

        # palette.query needs a scope; a ranked row's own title must name Settings (the reply echoes the
        # query, so matching the whole reply would pass with no row at all).
        found = self.call("palette.query", {"scope": "root", "query": "Settings", "limit": 8})
        titles = [str(item.get("title") or "") for item in found.get("items") or [] if isinstance(item, dict)]
        self.step("palette", "error" not in found and any("Settings" in title for title in titles),
                  {"titles": titles, "error": found.get("error")})

        opened = self.call("settings.open", {"focus": True})
        self.step("settings", opened.get("opened") is True, {"run": opened})

        hidden = self.run_action("toggleSidebar")
        shown = self.run_action("toggleSidebar")
        self.step("sidebar", "error" not in hidden and "error" not in shown, {"hide": hidden, "show": shown})

        tabs = len(self.shown_tabs())
        closed = self.run_action("closeTab")
        fewer = self.wait(lambda: len(self.shown_tabs()) < tabs)
        self.step("close", bool(fewer) and "error" not in closed, {"run": closed, "tabs_before": tabs,
                                                                   "tabs_after": len(self.shown_tabs())})

        home = self.run_action("home.show")
        back = self.wait(lambda: any(t.get("page") == smoke.HOME_PAGE for t in self.selected_tabs()))
        self.step("home", bool(back) and "error" not in home, {"run": home})

        started = time.monotonic()
        ping = self.call("system.ping", timeout=10)
        ms = (time.monotonic() - started) * 1000
        self.step("alive", "error" not in ping and ms < 2000 and self.process.poll() is None,
                  {"ping_ms": round(ms), "reply": ping})
        errors = self.call("errors.list")
        self.report["app_errors"] = errors

    def quit(self) -> None:
        if self.process.poll() is not None:
            self.step("quit", False, {"detail": f"the app was gone before Quit (status {self.process.poll()})"})
            return
        reply = self.call("action.run", {"action": "quitEndEverything"}, timeout=20)
        try:
            status = self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
            status = None
        self.step("quit", status == 0, {"run": reply, "exit_status": status})


def file_tab_titles(path: Path) -> set[str]:
    """Titles a tab opened on path may show: its file name, or for Markdown its first `# ` heading."""
    names = {path.name}
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeDecodeError):
        return names
    heading = next((line[2:].strip() for line in lines if line.startswith("# ")), "")
    return names | {heading} if heading else names


def image_shown(document: dict) -> bool:
    """An image tab's document: the PNG, decoded to IMAGE_SIZE."""
    return document.get("type") == "image/png" and document.get("images") == [[True, *IMAGE_SIZE]]


def pdf_shown(document: dict) -> bool:
    """A PDF tab's document: the PDF viewer's one plugin element."""
    return document.get("type") == "application/pdf" and document.get("embeds") == 1


def png(width: int, height: int) -> bytes:
    """An RGB PNG of WIDTH x HEIGHT (a gradient), from the standard library."""
    rows = b"".join(b"\x00" + bytes(c for x in range(width) for c in ((x * 255) // width, (y * 255) // height, 160))
                    for y in range(height))

    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def pdf(text: str) -> bytes:
    """A one-page PDF that shows TEXT, with a valid cross-reference table."""
    stream = f"BT /F1 36 Tf 72 700 Td ({text}) Tj ET".encode("latin-1")
    objects = [b"<< /Type /Catalog /Pages 2 0 R >>", b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
               b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>",
               b"<< /Length " + str(len(stream)).encode() + b" >>\nstream\n" + stream + b"\nendstream",
               b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>"]
    out, offsets = b"%PDF-1.4\n", []
    for number, body in enumerate(objects, 1):
        offsets.append(len(out))
        out += f"{number} 0 obj\n".encode() + body + b"\nendobj\n"
    table = len(out)
    out += f"xref\n0 {len(objects) + 1}\n0000000000 65535 f \n".encode() + b"".join(f"{o:010d} 00000 n \n".encode() for o in offsets)
    return out + f"trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n{table}\n%%EOF\n".encode()


def journey(process, socket_path, env, app, out, report) -> list[str]:
    return Journey(process, Path(socket_path), env, Path(app), Path(out) if out else None, report).run()


# The fresh home's login keychain (fresh_home_launch_smoke.login_keychain). Callers that load the smoke
# themselves call theirs: this module loads its own copy, whose CannotRun their main does not catch.
login_keychain = smoke.login_keychain


if __name__ == "__main__":
    smoke.AFTER_RENDER = journey
    smoke.PREPARE_HOME = login_keychain
    smoke.LAUNCH_ARGS = PROFILER_ARGS
    sys.exit(smoke.main())
