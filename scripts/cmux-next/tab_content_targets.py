#!/usr/bin/env python3
"""The targets of the tab-content check: Google Chrome, Terminal.app and Ghostty, driven beside the cmux bench app.

Aziz, 2026-12-07: every kind of cmux tab shows its content as fast as the best app for that kind does on the same Mac
at the same moment. So the targets run next to the cmux build, on the same pages and the same shell, round by round.

  Chrome    Google Chrome, headed, its own profile folder, driven over its DevTools socket (CDP): a new tab on a URL,
            a switch to a background tab, a switch to a discarded tab (through a three-file extension made here, since
            CDP has no discard), and a relaunch that restores the session
  Terminal  Terminal.app opening a settings file whose command is the bench shell
  Ghostty   one Ghostty started here on a config whose command is the bench shell; each round opens a folder in it

The bench shell is the account's own `zsh -il` with its own startup files, read through a ZDOTDIR made here whose
`.zshenv` writes `spawn` and whose first prompt writes `prompt` (wall clock, `$EPOCHREALTIME`) to one log: what a new
terminal of either app starts, plus two lines of marks.

Every process started here is ended by its PID; nothing is ended by name. Nothing here posts a key or a click.
"""

from __future__ import annotations

import base64, json, os, plistlib, shutil, socket, struct, subprocess, time, urllib.request

TERMINAL = "/System/Applications/Utilities/Terminal.app"


def find_app(name: str, variable: str) -> str:
    """Where app `name` is: the path in environment `variable` (a copy kept outside /Applications, as on a Mac whose
    account may not install there), else /Applications, else ~/Applications; /Applications' path when nowhere."""
    places = [os.environ.get(variable) or "", f"/Applications/{name}", os.path.expanduser(f"~/Applications/{name}")]
    return next((place for place in places if place and os.path.isdir(place)), f"/Applications/{name}")


CHROME = find_app("Google Chrome.app", "TAB_CONTENT_CHROME_APP")
GHOSTTY = find_app("Ghostty.app", "TAB_CONTENT_GHOSTTY_APP")


# ---------------------------------------------------------------- a WebSocket client (CDP), standard library only

class WebSocket:
    def __init__(self, url: str, timeout: float = 30.0):
        rest = url.split("://", 1)[1]
        host, _, path = rest.partition("/")
        name, _, port = host.partition(":")
        self.sock = socket.create_connection((name, int(port or 80)), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET /{path} HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                           f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            more = self.sock.recv(4096)
            if not more:
                raise OSError("the DevTools socket closed during the handshake")
            head += more
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise OSError(f"no WebSocket upgrade: {head[:80]!r}")
        self.buffer = head.split(b"\r\n\r\n", 1)[1]

    def send(self, text: str):
        data = text.encode()
        mask = os.urandom(4)
        size = len(data)
        head = b"\x81" + (bytes([0x80 | size]) if size < 126 else bytes([0x80 | 126]) + struct.pack(">H", size) if size < 65536
                          else bytes([0x80 | 127]) + struct.pack(">Q", size))
        self.sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def _read(self, count: int) -> bytes:
        while len(self.buffer) < count:
            more = self.sock.recv(65536)
            if not more:
                raise OSError("the DevTools socket closed")
            self.buffer += more
        out, self.buffer = self.buffer[:count], self.buffer[count:]
        return out

    def recv(self, timeout: float = 30.0) -> str:
        self.sock.settimeout(timeout)
        message = b""
        while True:
            first, second = self._read(2)
            size = second & 0x7F
            if size == 126:
                size = struct.unpack(">H", self._read(2))[0]
            elif size == 127:
                size = struct.unpack(">Q", self._read(8))[0]
            mask = self._read(4) if second & 0x80 else None
            data = self._read(size)
            if mask:
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
            opcode = first & 0x0F
            if opcode == 0x8:
                raise OSError("the DevTools socket was closed by Chrome")
            if opcode == 0x9:  # ping
                self.sock.sendall(b"\x8a\x80" + os.urandom(4))
                continue
            if opcode in (0x0, 0x1, 0x2):
                message += data
                if first & 0x80:
                    return message.decode("utf-8", "replace")

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


# ---------------------------------------------------------------- Google Chrome

EXTENSION = {
    "manifest.json": json.dumps({"manifest_version": 3, "name": "cmux bench tabs", "version": "1", "permissions": ["tabs"],
                                 "background": {"service_worker": "sw.js"}}),
    "sw.js": "// kept alive by nothing: the bench talks to page.html\n",
    "page.html": "<!doctype html><title>cmux bench tabs</title><script src=page.js></script>",
    "page.js": ("globalThis.benchTab = async (token) => (await chrome.tabs.query({})).find((t) => (t.url || t.pendingUrl || '').includes('n=' + token));\n"
                "globalThis.benchDiscard = async (token) => { const t = await benchTab(token); if (!t) return 'no tab'; const d = await chrome.tabs.discard(t.id); return d && d.discarded ? 'discarded' : 'refused'; };\n"
                "globalThis.benchActivate = async (token) => { const t = await benchTab(token); if (!t) return 'no tab'; await chrome.tabs.update(t.id, {active: true}); return 'ok'; };\n"
                "globalThis.benchState = async (token) => { const t = await benchTab(token); return t ? JSON.stringify({discarded: t.discarded, active: t.active, status: t.status}) : 'no tab'; };\n"
                "globalThis.benchClose = async (token) => { const t = await benchTab(token); if (t) await chrome.tabs.remove(t.id); return 'ok'; };\n"),
}


class Chrome:
    """One headed Google Chrome on its own profile. `error` says why it is not there (not installed, did not start)."""

    def __init__(self, out: str, app: str = CHROME):
        self.app, self.out = app, out
        self.binary = os.path.join(app, "Contents/MacOS/Google Chrome")
        self.profile = os.path.join(out, "chrome-profile")
        self.extension = os.path.join(out, "chrome-extension")
        self.process = self.ws = self.error = self.helper = None
        self.ids = 0
        self.version = None

    def start(self, restore: bool = False) -> bool:
        if not os.path.exists(self.binary):
            self.error = f"Google Chrome is not installed on this Mac ({self.app})"
            return False
        os.makedirs(self.profile, exist_ok=True)
        if not restore:
            os.makedirs(self.extension, exist_ok=True)
            for name, text in EXTENSION.items():
                with open(os.path.join(self.extension, name), "w") as handle:
                    handle.write(text)
        state = os.path.join(self.profile, "Local State")
        if not os.path.exists(state):
            # chrome://discards is one of Chrome's internal debugging pages, which a fresh profile keeps off.
            with open(state, "w") as handle:
                json.dump({"internal_only_uis_enabled": True}, handle)
        port_file = os.path.join(self.profile, "DevToolsActivePort")
        if os.path.exists(port_file):
            os.remove(port_file)
        args = [self.binary, f"--user-data-dir={self.profile}", "--remote-debugging-port=0", "--no-first-run",
                "--no-default-browser-check", "--disable-search-engine-choice-screen", "--password-store=basic",
                "--use-mock-keychain",
                # The cmux window may cover Chrome's: a covered Chrome window still draws (it is not counted as hidden).
                "--disable-features=DisableLoadExtensionCommandLineSwitch,CalculateNativeWinOcclusion,MacWebContentsOcclusion",
                "--disable-backgrounding-occluded-windows",
                f"--load-extension={self.extension}", "--window-size=900,700", "--window-position=980,460"]
        if restore:
            args += ["--restore-last-session", "--hide-crash-restore-bubble"]
        self.spawned_at = time.time()
        with open(os.path.join(self.out, "chrome.log"), "ab") as log:
            self.process = subprocess.Popen(args, stdout=log, stderr=log)
        deadline = time.monotonic() + 60
        while time.monotonic() < deadline and not os.path.exists(port_file):
            if self.process.poll() is not None:
                self.error = f"Chrome exited at once ({self.process.returncode})"
                return False
            time.sleep(0.05)
        try:
            with open(port_file) as handle:
                port, path = handle.read().split("\n")[:2]
            self.port = int(port)
            self.ws = WebSocket(f"ws://127.0.0.1:{self.port}{path}")
            self.version = (self.call("Browser.getVersion") or {}).get("product")
        except (OSError, ValueError) as error:
            self.error = f"Chrome's DevTools socket did not open: {error}"
            return False
        return True

    def call(self, method: str, params: dict | None = None, session: str | None = None, timeout: float = 30.0) -> dict:
        self.ids += 1
        message = {"id": self.ids, "method": method, "params": params or {}}
        if session:
            message["sessionId"] = session
        deadline = time.monotonic() + timeout
        try:
            self.ws.send(json.dumps(message))
            while time.monotonic() < deadline:
                reply = json.loads(self.ws.recv(max(0.1, deadline - time.monotonic())))
                if reply.get("id") == self.ids:
                    return reply.get("result") if "result" in reply else {"error": reply.get("error")}
        except (OSError, ValueError) as error:  # a timeout is an OSError: the caller's round is lost, not the run
            return {"error": f"{method}: {type(error).__name__}: {error}"}
        return {"error": f"{method}: no reply in {timeout} s"}

    def helper_session(self) -> str | None:
        """A session on the extension's own page (it holds the `tabs` permission): made once, in a background tab."""
        if self.helper:
            return self.helper
        if getattr(self, "helper_error", None):
            return None
        deadline = time.monotonic() + 8
        ext = None
        while time.monotonic() < deadline and not ext:
            for target in (self.call("Target.getTargets") or {}).get("targetInfos") or []:
                url = str(target.get("url", ""))
                if url.startswith("chrome-extension://") and url.endswith("/sw.js"):
                    ext = url.split("/")[2]
                    break
            else:
                time.sleep(0.2)
        if not ext:
            self.helper_error = "the bench extension did not load (this Chrome refused --load-extension)"
            return None
        made = self.call("Target.createTarget", {"url": f"chrome-extension://{ext}/page.html", "background": True})
        attached = self.call("Target.attachToTarget", {"targetId": made.get("targetId"), "flatten": True})
        self.helper = attached.get("sessionId")
        time.sleep(0.5)
        return self.helper

    def tabs(self, function: str, token: str) -> str:
        session = self.helper_session()
        if not session:
            return getattr(self, "helper_error", "no helper")
        reply = self.call("Runtime.evaluate", {"expression": f"{function}({json.dumps(token)})", "awaitPromise": True,
                                               "returnByValue": True}, session=session)
        return str(((reply or {}).get("result") or {}).get("value") or reply)

    def target_of(self, token: str) -> str | None:
        """The page target whose address carries `token` (a discarded tab comes back under a new target id)."""
        for target in (self.call("Target.getTargets") or {}).get("targetInfos") or []:
            if target.get("type") == "page" and f"n={token}" in str(target.get("url", "")):
                return target.get("targetId")
        return None

    def activate(self, token: str, target: str | None = None) -> str:
        """Shows the tab of `token`: through the extension when it loaded, else by its target."""
        if self.helper_session():
            return self.tabs("benchActivate", token)
        target = self.target_of(token) or target
        if target:
            self.call("Target.activateTarget", {"targetId": target})
            return "ok (by target)"
        return "no tab"

    def close_token(self, token: str):
        if self.helper_session():
            self.tabs("benchClose", token)
        else:
            target = self.target_of(token)
            if target:
                self.close_tab(target)

    # Chrome's own discards page: the row of the tab whose address carries the token, its [Urgent Discard] link. Each
    # step is one synchronous read: a background page's timers are throttled, so nothing here waits inside the page.
    DISCARDS_ROW = """(() => {
      const main = document.querySelector('discards-main');
      const tab = main && main.shadowRoot && main.shadowRoot.querySelector('discards-tab');
      if (!(tab && tab.shadowRoot && tab.shadowRoot.querySelector('tr'))) return 'loading';
      const row = Array.from(tab.shadowRoot.querySelectorAll('tr')).find((r) => r.innerText.includes('n=' + %s));
      if (!row) return 'no tab';
      if (%s) {
        const link = Array.from(row.querySelectorAll('div')).find((d) => d.textContent.trim() === '[Urgent Discard]');
        if (!link) return 'no discard link';
        link.click();
        return 'asked';
      }
      return /\\bdiscarded\\b/.test(row.innerText) ? 'discarded' : 'row: ' + row.innerText.replace(/\\s+/g, ' ').slice(0, 160);
    })()"""

    def discards_page(self, token: str, click: bool) -> str:
        reply = self.call("Runtime.evaluate", {"expression": self.DISCARDS_ROW % (json.dumps(token), "true" if click else "false"),
                                               "returnByValue": True}, session=self.discards, timeout=10)
        return str(((reply or {}).get("result") or {}).get("value") or reply)[:200]

    def discard(self, token: str) -> str:
        """Discards the background tab of `token`: `chrome.tabs.discard` through the extension when this Chrome loaded
        it, else the [Urgent Discard] link of the tab's row on Chrome's own chrome://discards page."""
        if self.helper_session():
            return self.tabs("benchDiscard", token)
        if not getattr(self, "discards", None):
            made = self.call("Target.createTarget", {"url": "chrome://discards", "background": True})
            self.discards = (self.call("Target.attachToTarget", {"targetId": made.get("targetId"), "flatten": True}) or {}).get("sessionId")
        if not self.discards:
            return "no chrome://discards page"
        state, deadline = "loading", time.monotonic() + 10
        while state == "loading" and time.monotonic() < deadline:
            state = self.discards_page(token, click=True)
            if state == "loading":
                time.sleep(0.2)
        if state != "asked":
            return state
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            state = self.discards_page(token, click=False)
            if state == "discarded":
                break
            time.sleep(0.2)
        return state

    def new_tab(self, url: str, background: bool = False) -> dict:
        return self.call("Target.createTarget", {"url": url, "background": background})

    def close_tab(self, target: str):
        self.call("Target.closeTarget", {"targetId": target})

    def quit(self, wait: float = 20.0):
        """Chrome's own quit (the session is saved for a restore), then the process by its PID if it stayed."""
        if self.ws:
            try:
                self.ws.send(json.dumps({"id": 10_000_000, "method": "Browser.close"}))
            except OSError:
                pass
            self.ws.close()
        self.ws = self.helper = self.discards = None
        if self.process:
            try:
                self.process.wait(wait)
            except subprocess.TimeoutExpired:
                self.process.terminate()
                try:
                    self.process.wait(10)
                except subprocess.TimeoutExpired:
                    self.process.kill()
        self.process = None


# ---------------------------------------------------------------- the bench shell and the terminals

# The bench shell is the account's own zsh on its own startup files, as a new terminal of any app starts it: each file
# here writes its mark and then reads the account's file of the same name.
ZSHENV = ('zmodload zsh/datetime\n'
          'print -r -- "spawn $EPOCHREALTIME $$ ${BENCH_TOKEN:-none} ${TERM_PROGRAM:-none}" >> "$ZDOTDIR/marks.log"\n'
          '[[ -r "$HOME/.zshenv" ]] && source "$HOME/.zshenv"\n')
ZPROFILE = '[[ -r "$HOME/.zprofile" ]] && source "$HOME/.zprofile"\n'
ZLOGIN = '[[ -r "$HOME/.zlogin" ]] && source "$HOME/.zlogin"\n'
ZSHRC = ('[[ -r "$HOME/.zshrc" ]] && source "$HOME/.zshrc"\n'
         'bench_first_prompt() {\n'
         '  print -r -- "prompt $EPOCHREALTIME $$ ${BENCH_TOKEN:-none} ${TERM_PROGRAM:-none}" >> "$ZDOTDIR/marks.log"\n'
         '  precmd_functions=(${precmd_functions:#bench_first_prompt})\n'
         '  if [[ -n "$BENCH_EXIT" ]]; then ( sleep 0.5; kill -HUP $$ ) &! fi\n'
         '}\n'
         'precmd_functions+=(bench_first_prompt)\n')


class BenchShell:
    """The ZDOTDIR every terminal's shell starts on, and the marks its shells wrote."""

    def __init__(self, out: str):
        self.home = os.path.join(out, "zdot")
        os.makedirs(self.home, exist_ok=True)
        for name, text in ((".zshenv", ZSHENV), (".zprofile", ZPROFILE), (".zshrc", ZSHRC), (".zlogin", ZLOGIN)):
            with open(os.path.join(self.home, name), "w") as handle:
                handle.write(text)
        self.log = os.path.join(self.home, "marks.log")
        open(self.log, "a").close()

    def command(self, token: str, exits: bool = True) -> str:
        """The shell command a terminal runs for one round."""
        return (f"/usr/bin/env ZDOTDIR={self.home} BENCH_TOKEN={token} " + ("BENCH_EXIT=1 " if exits else "") + "/bin/zsh -il")

    def marks(self, token: str) -> dict:
        """{"spawn": wall seconds, "prompt": wall seconds} of `token`'s shell, each when written."""
        return parse_marks(open(self.log).read(), token)

    def wait(self, token: str, timeout: float = 20.0) -> dict:
        deadline = time.monotonic() + timeout
        while True:
            found = self.marks(token)
            if "prompt" in found or time.monotonic() >= deadline:
                return found
            time.sleep(0.01)


def parse_marks(text: str, token: str) -> dict:
    """The first `spawn` and `prompt` lines of `token` in a marks log (pure)."""
    out: dict = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) >= 4 and parts[3] == token and parts[0] in ("spawn", "prompt") and parts[0] not in out:
            try:
                out[parts[0]] = float(parts[1])
            except ValueError:
                continue
            out.setdefault("term", parts[4] if len(parts) > 4 else None)
    return out


class TerminalApp:
    """Terminal.app: each round opens a settings file whose command is the bench shell (a new window on that command;
    the window closes when the shell ends). Terminal keeps the settings set, named `cmux bench tab content`."""

    name = "Terminal.app"

    def __init__(self, out: str, shell: BenchShell, app: str = TERMINAL):
        self.app, self.out, self.shell = app, out, shell
        self.error = None if os.path.isdir(app) else f"Terminal.app is not at {app}"
        self.started_here = False

    def start(self) -> bool:
        return self.error is None

    def open(self, token: str) -> float:
        """Asks for one new window on the bench shell; the wall time just before the ask."""
        path = os.path.join(self.out, "cmux bench tab content.terminal")
        with open(path, "wb") as handle:
            plistlib.dump({"name": "cmux bench tab content", "type": "Window Settings", "ProfileCurrentVersion": 2.07,
                           "CommandString": self.shell.command(token), "RunCommandAsShell": True, "shellExitAction": 0,
                           "columnCount": 100, "rowCount": 30}, handle)
        began = time.time()
        subprocess.run(["/usr/bin/open", "-g", "-a", self.app, path], check=False, capture_output=True, timeout=30)
        return began

    def stop(self):
        pass  # every window's shell ended itself; Terminal.app is the Mac's own and is left as found


class Ghostty:
    """One Ghostty started here on a config whose command is the bench shell; each round opens a folder in it, which
    Ghostty answers with a new window (or tab) on that command."""

    name = "Ghostty"

    def __init__(self, out: str, shell: BenchShell, app: str = GHOSTTY):
        self.app, self.out, self.shell = app, out, shell
        self.binary = os.path.join(app, "Contents/MacOS/ghostty")
        self.error = None if os.path.exists(self.binary) else f"Ghostty is not installed on this Mac ({app})"
        self.process = None
        self.token_file = os.path.join(out, "ghostty-token")
        self.folder = os.path.join(out, "ghostty-cwd")

    def start(self) -> bool:
        if self.error:
            return False
        os.makedirs(self.folder, exist_ok=True)
        launcher = os.path.join(self.out, "ghostty-shell.sh")
        with open(launcher, "w") as handle:
            # The round's token is read when the shell starts: the config's command is fixed for the app's life.
            handle.write(f"#!/bin/sh\nexec /usr/bin/env ZDOTDIR={self.shell.home} BENCH_TOKEN=\"$(cat '{self.token_file}')\" BENCH_EXIT=1 /bin/zsh -il\n")
        os.chmod(launcher, 0o755)
        config = os.path.join(self.out, "ghostty.conf")
        with open(config, "w") as handle:
            handle.write(f"command = {launcher}\nwindow-save-state = never\nquit-after-last-window-closed = false\n"
                         "confirm-close-surface = false\nauto-update = off\nshell-integration = none\n")
        with open(self.token_file, "w") as handle:
            handle.write("ghostty-start")
        with open(os.path.join(self.out, "ghostty.log"), "ab") as log:
            self.process = subprocess.Popen([self.binary, "--config-default-files=false", f"--config-file={config}"],
                                            stdout=log, stderr=log)
        if not self.shell.wait("ghostty-start", 30).get("prompt"):
            self.error = "Ghostty started here drew no first prompt in 30 s"
            self.stop()
            return False
        return True

    def open(self, token: str) -> float:
        with open(self.token_file, "w") as handle:
            handle.write(token)
        began = time.time()
        subprocess.run(["/usr/bin/open", "-g", "-a", self.app, self.folder], check=False, capture_output=True, timeout=30)
        return began

    def stop(self):
        if self.process and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(10)
            except subprocess.TimeoutExpired:
                self.process.kill()
        self.process = None


def open_overhead(rounds: int = 5) -> float | None:
    """The median milliseconds `/usr/bin/open` takes to hand a file to an app that is already running and return
    (Terminal.app and Ghostty rounds start with it; a cmux round starts on the app's socket)."""
    times = []
    for _ in range(rounds):
        began = time.monotonic()
        done = subprocess.run(["/usr/bin/open", "-g", "-a", "Finder", "/private/tmp"], check=False, capture_output=True, timeout=30)
        if done.returncode == 0:
            times.append((time.monotonic() - began) * 1000)
    times.sort()
    return round(times[len(times) // 2], 1) if times else None


def app_version(app: str) -> str | None:
    try:
        with open(os.path.join(app, "Contents/Info.plist"), "rb") as handle:
            return str(plistlib.load(handle).get("CFBundleShortVersionString"))
    except (OSError, ValueError):
        return None


def remove(path: str):
    shutil.rmtree(path, ignore_errors=True)


def reachable(url: str) -> bool:
    try:
        with urllib.request.urlopen(url, timeout=5) as reply:
            return reply.status == 200
    except OSError:
        return False
