#!/usr/bin/env python3
"""Screen Sharing clipboard, end to end: images and files both ways between a Linux X11 host and the Mac viewer.

Leo, 2026-11-29: "ok well the hetzner thing was quite uncomfy the clipboard was not shared to the screen sharing thing etc"

Run by .github/workflows/screen-share-clipboard-e2e.yml: a Linux job hosts (`cmux-rd linux-host` on an Xvfb display,
signed in as the staging agent account on the development device hub) and a macOS VM job views (a tagged DEBUG app
signed in as the same account, the Mac Screen pane in Full Control, then View Only). The two jobs cannot reach each
other, so they talk only through the product under test: each step is a copy on one side that the other side waits
for on its own clipboard. Every item's bytes come from the run's seed, so each side knows what the other must get.

    screen_share_clipboard_e2e.py host-enable --rd BIN --hub URL --name NAME       (STACK_EMAIL, STACK_PASSWORD)
    screen_share_clipboard_e2e.py host --seed S --out DIR [--display :99] [--ready-timeout 5400] [--view-window 360]
    screen_share_clipboard_e2e.py viewer --app APP --tag TAG --target NAME --pb PB --seed S --out DIR

The steps (H the Linux host, V the Mac viewer; text items are markers, the rest is what is checked):
  1. V opens the host in Full Control and copies the text `ready`.            H sees it on the X clipboard.
  2. H copies PNG A (xclip image/png).                                        V's pasteboard gets A: sha256 equal.
  3. V copies `got-A`; H copies file F1 (text/uri-list).                      V's pasteboard names a file: sha256 equal.
  4. V copies PNG B (NSPasteboard public.png).                                H's X clipboard has image/png B.
  5. H copies `got-B`; V copies file F2 (a Finder-style file URL).            H's X clipboard names F2: sha256 equal,
                                                                              staged 0700/0600 (#68956).
  6. H copies `got-F2`. V closes the tab and opens the host View Only. V copies PNG D and watches its pasteboard;
     H keeps copying new PNGs C1, C2, ... and watches its X clipboard. Nothing may cross either way.
Each side writes OUT/result.json ({role, ok, checks: [{name, ok, ...}]}) and exits 0 only when every check passed.
Stdlib only; the pure parts are tested by test_screen_share_clipboard_e2e.py. Prints no secret and no token.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from pathlib import Path

# The development Stack project (staging), the one DEBUG apps and the development device hub take
# (scripts/ci/cloud_capture_provision.py STAGING_PROJECT_ID); a publishable client key is public.
STACK_API = "https://api.stack-auth.com/api/v1"
STACK_PROJECT = "454ecd03-1db2-4050-845e-4ce5b0cd9895"
STACK_CLIENT_KEY = "pck_xb63160bwe9699vtxfzfj6emmxpafg5mkjrtp6ehzxv5g"
DEV_HUB = "https://cmux-device-hub-dev.debussy.workers.dev"  # DeviceHubSettings.developmentHubURL

MARKERS = ("ready", "got-A", "got-B", "got-F2")
STEP_TIMEOUT_S = 90
VIEW_WATCH_S = 45


# --- pure parts (tested) ---------------------------------------------------------------------------------------------

def marker(seed: str, name: str) -> str:
    """The text one side copies to tell the other a step is done; unique to the run."""
    if name not in MARKERS:
        raise ValueError(f"unknown marker {name}")
    return f"ssclip-{seed}-{name}"


def stream(seed: str, label: str, n: int) -> bytes:
    """n deterministic bytes for (seed, label): both jobs derive the same items without talking."""
    out, i = bytearray(), 0
    while len(out) < n:
        out += hashlib.sha256(f"{seed}/{label}/{i}".encode()).digest()
        i += 1
    return bytes(out[:n])


def png(seed: str, label: str, width: int = 160, height: int = 96) -> bytes:
    """A valid RGB PNG whose pixels come from (seed, label)."""
    noise = stream(seed, "png-" + label, width * height * 3)
    rows = b"".join(b"\x00" + noise[y * width * 3:(y + 1) * width * 3] for y in range(height))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))


def file_item(seed: str, label: str) -> tuple[str, bytes]:
    """(name, bytes) of a file step: a name with a space (a real copy's) and a size past one 16 KiB part."""
    size = 200_000 + int.from_bytes(stream(seed, "size-" + label, 2), "big")
    return f"ssclip {label}.bin", stream(seed, "file-" + label, size)


def sha(data: bytes | None) -> str | None:
    return None if data is None else hashlib.sha256(data).hexdigest()


def uri_list(paths: list[str]) -> bytes:
    """text/uri-list (RFC 2483) of absolute paths, CRLF after each."""
    return "".join("file://" + urllib.parse.quote(p) + "\r\n" for p in paths).encode()


def parse_uris(data: bytes) -> list[str]:
    """The local paths a text/uri-list or x-special/gnome-copied-files names (comments and the gnome verb skipped)."""
    out = []
    for line in data.decode("utf-8", "replace").splitlines():
        line = line.strip()
        if not line or line.startswith("#") or line in ("copy", "cut"):
            continue
        parsed = urllib.parse.urlparse(line)
        if parsed.scheme == "file" and parsed.netloc in ("", "localhost"):
            out.append(urllib.parse.unquote(parsed.path))
    return out


def staging_verdict(path: str, uid: int, xdg_runtime_dir: str | None, modes: dict[str, int],
                    symlink_root: bool) -> tuple[bool, str]:
    """Whether a received file was staged privately (#68956): under $XDG_RUNTIME_DIR/cmux-rd-clipboard or
    <tmp>/cmux-rd-clipboard-UID, its folders 0700, the file 0600, the root not a symlink. `modes` holds the
    permission bits of root, folder and file."""
    folder = os.path.dirname(path)
    root = os.path.dirname(folder)
    where_ok = bool(xdg_runtime_dir) and root == os.path.join(xdg_runtime_dir, "cmux-rd-clipboard")
    where_ok = where_ok or os.path.basename(root) == f"cmux-rd-clipboard-{uid}"
    if not where_ok:
        return False, f"staged under {root}, not $XDG_RUNTIME_DIR/cmux-rd-clipboard or cmux-rd-clipboard-{uid}"
    if symlink_root:
        return False, f"{root} is a symlink"
    want = {"root": 0o700, "folder": 0o700, "file": 0o600}
    bad = [f"{k} {oct(modes.get(k, -1))} (want {oct(v)})" for k, v in want.items() if modes.get(k) != v]
    return (not bad), ("; ".join(bad) if bad else f"{root}: 0700/0700/0600")


class Checks:
    def __init__(self, out: Path, role: str):
        self.out, self.data = out, {"role": role, "ok": False, "checks": []}
        out.mkdir(parents=True, exist_ok=True)

    def add(self, name: str, ok: bool, **detail) -> bool:
        self.data["checks"].append({"name": name, "ok": bool(ok), **detail})
        print(("PASS " if ok else "FAIL ") + name + " " + json.dumps(detail, sort_keys=True)[:400], flush=True)
        self.write()
        return bool(ok)

    def write(self) -> None:
        checks = self.data["checks"]
        self.data["ok"] = bool(checks) and all(c["ok"] for c in checks)
        (self.out / "result.json").write_text(json.dumps(self.data, indent=1, sort_keys=True))

    def finish(self) -> int:
        self.write()
        print(json.dumps({"role": self.data["role"], "ok": self.data["ok"]}), flush=True)
        return 0 if self.data["ok"] else 1


def wait_for(probe, seconds: float, step: float = 0.5):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        value = probe()
        if value:
            return value
        time.sleep(step)
    return None


# --- host: the staging token for `linux-host enable` -------------------------------------------------------------------

def _stack(method: str, path: str, body: dict | None = None, form: dict | None = None,
           headers: dict | None = None) -> tuple[int, dict]:
    data, ctype = None, None
    if body is not None:
        data, ctype = json.dumps(body).encode(), "application/json"
    elif form is not None:
        data, ctype = urllib.parse.urlencode(form).encode(), "application/x-www-form-urlencoded"
    req = urllib.request.Request(STACK_API + path, data=data, method=method)
    for k, v in {"x-stack-project-id": STACK_PROJECT, "x-stack-access-type": "client",
                 "x-stack-publishable-client-key": STACK_CLIENT_KEY, **(headers or {})}.items():
        req.add_header(k, v)
    if ctype:
        req.add_header("content-type", ctype)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            parsed = json.loads(resp.read() or b"{}")
            return resp.status, parsed if isinstance(parsed, dict) else {}
    except urllib.error.HTTPError as error:
        return error.code, {}
    except (OSError, ValueError):
        return 0, {}


def host_enable(args) -> int:
    """Signs in as the agent account (a session for this run only), hands the access token to
    `cmux-rd linux-host enable` on its stdin, and signs that session out again: the host keeps its own device key."""
    email, password = os.environ.get("STACK_EMAIL", ""), os.environ.get("STACK_PASSWORD", "")
    if not email or not password:
        print("host-enable: STACK_EMAIL and STACK_PASSWORD are required", file=sys.stderr)
        return 2
    status, body = _stack("POST", "/auth/password/sign-in", body={"email": email, "password": password})
    access, refresh = body.get("access_token"), body.get("refresh_token")
    if status != 200 or not access or not refresh:
        print(f"host-enable: the staging sign-in refused the agent account (HTTP {status})", file=sys.stderr)
        return 1
    try:
        done = subprocess.run([args.rd, "linux-host", "enable", "--stack-token-file", "-", "--hub", args.hub,
                               "--name", args.name], input=access, capture_output=True, text=True, timeout=600)
    finally:
        access = None
        s, b = _stack("POST", "/auth/oauth/token", form={"grant_type": "refresh_token", "refresh_token": refresh,
                                                          "client_id": STACK_PROJECT, "client_secret": STACK_CLIENT_KEY})
        if s == 200 and b.get("access_token"):
            _stack("DELETE", "/auth/sessions/current", headers={"x-stack-access-token": b["access_token"],
                                                               "x-stack-refresh-token": refresh})
    print(done.stdout.strip())
    if done.returncode:
        print(f"host-enable: cmux-rd linux-host enable exited {done.returncode}: {done.stderr.strip()[-600:]}",
              file=sys.stderr)
    return done.returncode


# --- host: the X11 clipboard ------------------------------------------------------------------------------------------

class X11:
    def __init__(self, display: str, work: Path):
        self.env = dict(os.environ, DISPLAY=display)
        self.work = work
        work.mkdir(parents=True, exist_ok=True)

    def put(self, target: str, data: bytes, name: str) -> None:
        path = self.work / name
        path.write_bytes(data)
        # xclip forks and keeps owning CLIPBOARD until another owner takes it.
        subprocess.run(["xclip", "-selection", "clipboard", "-t", target, "-i", str(path)], env=self.env,
                       check=True, timeout=20, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def get(self, target: str) -> bytes | None:
        try:
            r = subprocess.run(["xclip", "-selection", "clipboard", "-t", target, "-o"], env=self.env,
                               capture_output=True, timeout=10)
        except subprocess.TimeoutExpired:
            return None
        return r.stdout if r.returncode == 0 else None

    def targets(self) -> list[str]:
        t = self.get("TARGETS")
        return t.decode("utf-8", "replace").split() if t else []

    def text(self) -> str:
        if not ({"UTF8_STRING", "STRING", "TEXT", "text/plain"} & set(self.targets())):
            return ""
        return (self.get("UTF8_STRING") or b"").decode("utf-8", "replace")

    def show(self, png_path: Path) -> None:
        # On the host's own screen, which the viewer streams and the recording shows.
        if shutil.which("display"):
            subprocess.Popen(["display", "-geometry", "+760+60", "-resize", "300%", str(png_path)], env=self.env,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)


def host(args) -> int:
    seed, out = args.seed, Path(args.out)
    checks = Checks(out, "host")
    x = X11(args.display, out / "work")
    say = lambda line: print(f"host: {line}", flush=True)  # noqa: E731

    say(f"waiting up to {args.ready_timeout} s for the viewer's ready marker")
    if not checks.add("viewer connected in Full Control (ready marker arrived)",
                      wait_for(lambda: x.text() == marker(seed, "ready"), args.ready_timeout, 1.0)):
        return checks.finish()

    a = png(seed, "A")
    x.put("image/png", a, "A.png")
    say(f"copied PNG A sha256 {sha(a)}")
    if not checks.add("viewer got PNG A (its got-A marker)",
                      wait_for(lambda: x.text() == marker(seed, "got-A"), STEP_TIMEOUT_S)):
        return checks.finish()

    name, data = file_item(seed, "F1")
    f1 = out / "work" / name
    f1.write_bytes(data)
    x.put("text/uri-list", uri_list([str(f1)]), "F1.uris")
    say(f"copied file {name!r} sha256 {sha(data)} ({len(data)} bytes)")

    b = png(seed, "B")
    got = wait_for(lambda: (lambda d: d if d == b else None)(x.get("image/png") if "image/png" in x.targets() else None),
                   STEP_TIMEOUT_S * 2)
    checks.add("viewer to host: PNG B on the X11 clipboard, byte-exact", got == b, want=sha(b), got=sha(got),
               targets=x.targets())
    if got != b:
        return checks.finish()
    (out / "host-received-B.png").write_bytes(got)
    x.show(out / "host-received-B.png")
    x.put("UTF8_STRING", marker(seed, "got-B").encode(), "got-B.txt")

    f2_name, f2_data = file_item(seed, "F2")

    def staged_f2():
        if "text/uri-list" not in x.targets():
            return None
        for path in parse_uris(x.get("text/uri-list") or b""):
            if os.path.basename(path) == f2_name and os.path.isfile(path):
                return path
        return None

    path = wait_for(staged_f2, STEP_TIMEOUT_S * 2)
    content = Path(path).read_bytes() if path else None
    gnome = x.get("x-special/gnome-copied-files") or b""
    checks.add("viewer to host: file F2 named on the X11 clipboard, byte-exact", content == f2_data,
               want=sha(f2_data), got=sha(content), path=path, targets=x.targets(),
               gnome_names_it=bool(path) and path in parse_uris(gnome))
    if not path:
        return checks.finish()
    folder, root = os.path.dirname(path), os.path.dirname(os.path.dirname(path))
    modes = {k: stat.S_IMODE(os.lstat(p).st_mode) for k, p in (("root", root), ("folder", folder), ("file", path))}
    ok, why = staging_verdict(path, os.getuid(), os.environ.get("XDG_RUNTIME_DIR"), modes, os.path.islink(root))
    checks.add("host stages received files privately (#68956)", ok, why=why, root=root,
               xdg_runtime_dir=os.environ.get("XDG_RUNTIME_DIR"))
    x.put("UTF8_STRING", marker(seed, "got-F2").encode(), "got-F2.txt")
    say("control steps done; View Only window starts")

    # View Only: the viewer reconnects with scope view and copies PNG D; this side keeps copying new PNGs.
    d = png(seed, "D")
    leaked, copies = None, 0
    end = time.monotonic() + args.view_window
    time.sleep(10)
    while time.monotonic() < end:
        if "image/png" in x.targets() and x.get("image/png") == d:
            leaked = "PNG D"
            break
        copies += 1
        x.put("image/png", png(seed, f"C{copies}"), f"C{copies}.png")
        time.sleep(5)
    checks.add("View Only: nothing from the viewer reaches the X11 clipboard", leaked is None, leaked=leaked,
               host_copies_meanwhile=copies, window_s=args.view_window)
    return checks.finish()


# --- viewer: the Mac app and its pasteboard ---------------------------------------------------------------------------

class Viewer:
    def __init__(self, args, out: Path):
        self.args, self.out = args, out
        self.cli = str(Path(args.app, "Contents", "Resources", "bin", "cmux"))
        self.socket = f"/tmp/cmux-debug-{args.tag}.sock"
        self.env = {**os.environ, "CMUX_SOCKET_PATH": self.socket, "CMUX_NEXT_SOCKET_PATH": self.socket}
        self.log = open(out / "driver.log", "a", encoding="utf-8")

    def run(self, argv: list[str], timeout: float = 60) -> tuple[int, str]:
        try:
            r = subprocess.run(argv, env=self.env, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return 124, ""
        self.log.write(f"$ {' '.join(argv[:5])} -> {r.returncode}\n{r.stdout[-1500:]}{r.stderr[-800:]}\n")
        self.log.flush()
        return r.returncode, r.stdout

    def cmux(self, *words: str, timeout: float = 60) -> tuple[int, str]:
        return self.run([self.cli, *words], timeout)

    def call(self, method: str, params: dict, timeout: float = 30):
        code, out = self.cmux("app", "call", method, json.dumps(params), timeout=timeout)
        return as_json(out) if code == 0 else None

    def pb(self, *words: str) -> tuple[int, str]:
        return self.run([self.args.pb, *words], 20)

    def pb_count(self) -> int:
        code, out = self.pb("count")
        return int(out.strip()) if code == 0 and out.strip().isdigit() else -1

    def pb_text(self) -> str:
        return self.pb("get-text")[1].rstrip("\n")

    def pb_png(self) -> bytes | None:
        path = self.out / "work" / "pb-out.png"
        code, _ = self.pb("get-png", str(path))
        return path.read_bytes() if code == 0 and path.exists() else None

    def tabs(self) -> list[dict]:
        state = self.call("mac_screen.state", {}) or {}
        return [t for t in state.get("tabs") or [] if isinstance(t, dict)]

    def open_tab(self, scope: str) -> dict | None:
        before = {t.get("tab") for t in self.tabs()}
        self.cmux("tab", "new-mac-screen", "--device", self.args.target, "--scope", scope, "--autoconnect", timeout=90)

        def streaming():
            for t in self.tabs():
                if t.get("tab") not in before and t.get("has_frame") is True and t.get("scope") == scope:
                    return t
            return None

        return wait_for(streaming, 180, 1.0)

    def close_tab(self, row: dict) -> None:
        store = row.get("store_tab")
        if isinstance(store, str) and store:
            self.cmux("tab", store, "close", timeout=30)


def as_json(text: str):
    for line in reversed((text or "").strip().splitlines()):
        try:
            return json.loads(line)
        except ValueError:
            continue
    return None


def viewer(args) -> int:
    out = Path(args.out)
    checks = Checks(out, "viewer")
    (out / "work").mkdir(parents=True, exist_ok=True)
    v = Viewer(args, out)
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from app_launch_env import launch_env  # the app must not take itself for another cmux's child

    creds = os.environ.get("SSCLIP_CREDENTIALS_FILE", "")
    launch = ["/usr/bin/open", "-W", "-n", "--env", f"CMUX_NEXT_SOCKET_PATH={v.socket}",
              "--env", "CMUX_NEXT_ALLOW_SECOND_INSTANCE=1", "--env", "CMUX_NEXT_TEST_WINDOW_FRAME=0,0,1440,900"]
    if creds:
        launch += ["--env", f"CMUX_AUTH_CREDENTIALS_FILE={creds}", "--env", "CMUX_DEV_AUTH_PROFILE=agent",
                   "--env", "CMUX_DEV_AUTH_REPLACE_SESSION=1"]
    launch += ["--stdout", str(out / "app.stdout"), "--stderr", str(out / "app.stderr"), args.app,
               "--args", "--skip-onboarding"]
    subprocess.Popen(launch, env=launch_env(v.env), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    up = wait_for(lambda: (as_json(v.cmux("app", "identify", "--json", timeout=15)[1]) or {}).get("pid"), 240, 2)
    if not checks.add("app launched on its socket", up):
        return checks.finish()

    def target_row():
        code, text = v.cmux("device", "list", "--json", "--no-probe", timeout=60)
        listed = as_json(text) if code == 0 else None
        rows = [r for value in (listed or {}).values() if isinstance(value, list) for r in value if isinstance(r, dict)]
        return next((r for r in rows if r.get("name") == args.target
                     and (r.get("state") == "connected" or r.get("online") is True)), None)

    row = wait_for(target_row, args.wait_online_s, 10)
    device = (row or {}).get("id") or (row or {}).get("device_id")
    checks.add("Linux host listed online in the account's devices", row, device=device, os=(row or {}).get("os"),
               keys=sorted(row or {}))
    (out / "device.json").write_text(json.dumps({"id": device}))
    if not row:
        return checks.finish()

    recorder = None
    if args.record:
        # The viewer Mac's screen from here to the end (screencapture finishes the movie on SIGINT).
        recorder = subprocess.Popen(["screencapture", "-x", "-v", "-V", "1500", args.record],
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        return viewer_steps(args, v, checks)
    finally:
        if recorder and recorder.poll() is None:
            recorder.send_signal(signal.SIGINT)
            try:
                recorder.wait(timeout=30)
            except subprocess.TimeoutExpired:
                recorder.kill()


def viewer_steps(args, v: "Viewer", checks: Checks) -> int:
    seed, out = args.seed, Path(args.out)
    tab = v.open_tab("full")
    if not checks.add("Full Control tab streams the host", tab, phase=(tab or {}).get("phase")):
        return checks.finish()
    time.sleep(3)  # the bridge's first pasteboard look is a baseline, not a change

    def pasteboard_text(name: str):
        return v.pb_text() == marker(seed, name)

    def copy_text(name: str) -> None:
        v.pb("set-text", marker(seed, name))

    copy_text("ready")
    a = png(seed, "A")
    got = wait_for(lambda: (lambda p: p if p == a else None)(v.pb_png()), STEP_TIMEOUT_S * 2)
    checks.add("host to viewer: PNG A on the Mac pasteboard, byte-exact", got == a, want=sha(a), got=sha(got),
               types=v.pb("types")[1].split())
    if got != a:
        return checks.finish()
    (out / "viewer-received-A.png").write_bytes(got)
    copy_text("got-A")

    f1_name, f1_data = file_item(seed, "F1")

    def pasted_f1():
        for path in v.pb("get-files")[1].splitlines():
            if os.path.basename(path) == f1_name and os.path.isfile(path):
                return path
        return None

    path = wait_for(pasted_f1, STEP_TIMEOUT_S)
    content = Path(path).read_bytes() if path else None
    checks.add("host to viewer: file F1 on the Mac pasteboard, byte-exact", content == f1_data,
               want=sha(f1_data), got=sha(content), path=path)
    if content != f1_data:
        return checks.finish()

    b = png(seed, "B")
    (out / "work" / "B.png").write_bytes(b)
    v.pb("set-png", str(out / "work" / "B.png"))
    if not checks.add("host got PNG B (its got-B marker)", wait_for(lambda: pasteboard_text("got-B"), STEP_TIMEOUT_S * 2)):
        return checks.finish()

    f2_name, f2_data = file_item(seed, "F2")
    f2 = out / "work" / f2_name
    f2.write_bytes(f2_data)
    v.pb("set-files", str(f2))
    if not checks.add("host got file F2 (its got-F2 marker)", wait_for(lambda: pasteboard_text("got-F2"), STEP_TIMEOUT_S * 2)):
        return checks.finish()

    # View Only: the same host, scope view. Nothing may cross either way.
    v.close_tab(tab)
    wait_for(lambda: not any(t.get("tab") == tab.get("tab") for t in v.tabs()), 30)
    view = v.open_tab("view")
    if not checks.add("View Only tab streams the host", view, phase=(view or {}).get("phase")):
        return checks.finish()
    time.sleep(3)
    d = png(seed, "D")
    (out / "work" / "D.png").write_bytes(d)
    v.pb("set-png", str(out / "work" / "D.png"))
    copied = v.pb_count()
    time.sleep(VIEW_WATCH_S)
    after = v.pb_count()
    checks.add("View Only: nothing from the host reaches the Mac pasteboard", after == copied, count_after_copy=copied,
               count_after_watch=after, watch_s=VIEW_WATCH_S, png_now=sha(v.pb_png()), d=sha(d))
    v.close_tab(view)
    return checks.finish()


def viewer_cleanup(args) -> int:
    """Removes the run's Linux device from the account and signs the app out, then quits it. Best effort."""
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    v = Viewer(args, out)
    device = None
    try:
        device = json.loads((out / "device.json").read_text()).get("id")
    except (OSError, ValueError):
        pass
    if device:
        print("remove device:", json.dumps(v.call("debug.device_hub", {"action": "remove", "device": device}, 60)))
    v.cmux("app", "call", "action.run", json.dumps({"action": "palette.auth.signOut", "args": {}, "origin": "script"}),
           timeout=60)
    v.cmux("app", "call", "debug.quit", "{}", timeout=20)
    return 0


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = p.add_subparsers(dest="role", required=True)
    e = sub.add_parser("host-enable")
    e.add_argument("--rd", required=True)
    e.add_argument("--hub", default=DEV_HUB)
    e.add_argument("--name", required=True)
    h = sub.add_parser("host")
    h.add_argument("--seed", required=True)
    h.add_argument("--out", required=True)
    h.add_argument("--display", default=os.environ.get("DISPLAY", ":99"))
    h.add_argument("--ready-timeout", type=int, default=5400)
    h.add_argument("--view-window", type=int, default=360)
    for name in ("viewer", "viewer-cleanup"):
        w = sub.add_parser(name)
        w.add_argument("--app", required=True)
        w.add_argument("--tag", required=True)
        w.add_argument("--target", required=True)
        w.add_argument("--pb", required=True)
        w.add_argument("--seed", required=True)
        w.add_argument("--out", required=True)
        w.add_argument("--wait-online-s", type=int, default=1800)
        w.add_argument("--record", default="", help="a .mov path: screencapture -v of the viewer Mac's screen")
    args = p.parse_args(argv)
    if hasattr(args, "seed") and not re.fullmatch(r"[A-Za-z0-9-]{1,64}", args.seed):
        p.error("--seed is a plain word")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    return {"host-enable": host_enable, "host": host, "viewer": viewer, "viewer-cleanup": viewer_cleanup}[args.role](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
