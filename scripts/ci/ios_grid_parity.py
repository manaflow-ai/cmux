"""The iOS grid parity leg of pair-e2e (a `Pair-E2E-Grid-Parity: 1` trailer on the commit under test, or
`cmux_next_pair_e2e.py --grid-parity`).

Leo, 2026-11-30: "it was scrolling line by line, the phone got the resized like 59 or whatever 72 38 39 32 etc
thing from the mac and then the mac itself was feeding that representation to the phone". The phone's terminal is
the Mac's terminal: this leg checks it on a real tagged Mac app and a paired simulator.

- The Mac's grid is cmux-tui's own `render-state` (spec/render.md): a render attach to the terminal on the app's
  daemon, which never claims a size, kept current from its `render-delta`s.
- The phone's grid is its Ghostty surface: the app's DEBUG grid probe (`-cmux-mobile-grid-probe`,
  TerminalGridProbe.swift) writes a GHOSTSNP READY snapshot of the surface and its theme into the app's Documents,
  and ghostty-vt's `phone_grid` example turns that into the same rows of runs the Mac's render-state has.

Checks, each a row of the summary and of grid-parity.json:
  1. size: the phone's grid is the Mac terminal's grid (rows and columns), which is the grid the phone claimed.
  2. cells: the same text and the same resolved colors and attributes, cell by cell, every row, on a shell screen
     of 16-color, 256-color and true-color lines.
  3. default colors: the phone's terminal background and foreground are the Mac terminal's.
  4. scroll: in a full-screen app (less) a one-row drag on the phone scrolls the Mac's terminal by exactly one row
     (three drags up, one down), and after each the phone shows the Mac's screen cell for cell.
Screens of both sides (the Mac window and the phone) go to screens/grid-parity-*.png.
"""

import base64, glob, itertools, json, os, re, socket, subprocess, threading, time

# A shell screen that exercises the palette: 16 colors, bold and dim, the 256-color cube and true color.
COLOR_SCRIPT = (
    "clear; for i in $(seq 0 7); do printf '\\033[3%dmfg%d \\033[1mbold\\033[22m \\033[4%dm bg \\033[0m"
    " \\033[9%dmbright%d\\033[0m \\033[2mdim\\033[0m row %02d\\n' $i $i $i $i $i $i; done;"
    " for i in 21 46 93 160 202 226 244 250; do printf '\\033[38;5;%dmc256-%03d\\033[0m \\033[48;5;%dm   \\033[0m"
    " \\033[38;2;%d;100;200mrgb-%03d\\033[0m\\n' $i $i $i $i $i; done; printf 'GRID-PARITY-READY\\n'"
)
LESS_LINES = 400


def runs_to_cells(runs, cols):
    """One row's runs (`{text, fg, bg, attrs, width_hint?}`) as `cols` cells `(text, fg, bg, attrs)`."""
    cells = []
    for run in runs:
        text = run.get("text") or ""
        style = (run.get("fg"), run.get("bg"), int(run.get("attrs") or 0))
        hint = run.get("width_hint")
        chars = list(text)
        if hint is not None and hint != len(chars):
            # A wide grapheme: the run's text spans `hint` columns; keep the text in the first cell.
            cells.append((text,) + style)
            cells.extend([("",) + style] * max(0, int(hint) - 1))
            continue
        cells.extend((ch,) + style for ch in chars)
    blank = (" ", None, None, 0)
    return (cells + [blank] * max(0, cols - len(cells)))[:cols]


def grid_cells(state):
    """A render-state-shaped dict as `(cols, rows, [[cell]])`."""
    size = state.get("size") or {}
    cols, rows = int(size.get("cols") or 0), int(size.get("rows") or 0)
    by_row = {int(r.get("row", i)): r.get("runs") or [] for i, r in enumerate(state.get("rows") or [])}
    return cols, rows, [runs_to_cells(by_row.get(y, []), cols) for y in range(rows)]


def row_text(cells):
    return "".join(c[0] or "" for c in cells).rstrip()


def compare(mac, phone, limit=12):
    """Mac and phone grids (render-state-shaped): `{ok, size, cells, defaults, diffs}`. `diffs` lists the first
    `limit` differing cells as `row,col: mac=... phone=...`."""
    mc, mr, mrows = grid_cells(mac)
    pc, pr, prows = grid_cells(phone)
    out = {"size": {"mac": [mc, mr], "phone": [pc, pr], "ok": (mc, mr) == (pc, pr) and mc > 0 and mr > 0}}
    diffs, cells = [], 0
    for y in range(min(mr, pr)):
        for x in range(min(mc, pc)):
            cells += 1
            a, b = mrows[y][x], prows[y][x]
            if a != b:
                if len(diffs) < limit:
                    diffs.append(f"{y},{x}: mac={a!r} phone={b!r}")
                out.setdefault("differing", 0)
                out["differing"] += 1
    out["cells"] = {"compared": cells, "differing": out.pop("differing", 0)}
    out["cells"]["ok"] = out["cells"]["differing"] == 0 and cells > 0
    defaults = {k: {"mac": mac.get(k), "phone": phone.get(k)} for k in ("default_fg", "default_bg")}
    out["defaults"] = dict(defaults, ok=all(str(v["mac"]).lower() == str(v["phone"]).lower() for v in defaults.values()))
    out["diffs"] = diffs
    out["mac_text"] = [row_text(r) for r in mrows]
    out["phone_text"] = [row_text(r) for r in prows]
    out["ok"] = out["size"]["ok"] and out["cells"]["ok"] and out["defaults"]["ok"]
    return out


def theme_args(lines):
    """`phone_grid` flags for the phone surface's theme lines (`background = #...`, `palette = N=#...`)."""
    fg = bg = None
    palette = []
    for line in lines or []:
        key, _, value = (part.strip() for part in line.partition("="))
        if key == "foreground" and value:
            fg = value
        elif key == "background" and value:
            bg = value
        elif key == "palette" and "=" in value:
            index, _, color = value.partition("=")
            if index.strip().isdigit() and color.strip():
                palette.append(f"{index.strip()}={color.strip().lstrip('#')}")
    args = []
    if fg:
        args += ["--fg", fg.lstrip("#")]
    if bg:
        args += ["--bg", bg.lstrip("#")]
    if palette:
        args += ["--palette", ",".join(palette)]
    return args


class MacGrid:
    """A render attach to one surface on the Mac app's daemon: its current `render-state`, kept from deltas."""

    def __init__(self, path, surface):
        self.surface = surface
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(30)
        self.sock.connect(path)
        self.file = self.sock.makefile("r")
        self.lock = threading.Lock()
        self.state = None
        self.frames = 0
        self.scrolls = []
        self.error = None
        self.next_id = 100
        self.identify = self._request({"cmd": "identify"})
        self._send({"id": 2, "cmd": "attach-surface", "surface": surface, "mode": "render"})
        self.thread = threading.Thread(target=self._read, daemon=True)
        self.thread.start()

    def _send(self, payload):
        self.sock.sendall((json.dumps(payload) + "\n").encode())

    def _request(self, payload):
        payload = dict(payload, id=1)
        self._send(payload)
        while True:
            line = self.file.readline()
            if not line:
                raise RuntimeError("daemon closed")
            message = json.loads(line)
            if message.get("id") == 1:
                if not message.get("ok"):
                    raise RuntimeError(f"{payload['cmd']}: {message.get('error')}")
                return message.get("data") or {}

    def _read(self):
        self.sock.settimeout(None)
        try:
            for line in self.file:
                message = json.loads(line)
                event = message.get("event")
                if message.get("surface") not in (None, self.surface):
                    continue
                with self.lock:
                    if event == "render-state":
                        self.state = {k: message.get(k) for k in ("size", "cursor", "default_fg", "default_bg", "rows")}
                        self.frames += 1
                    elif event == "render-delta" and self.state is not None:
                        for key in ("size", "default_fg", "default_bg"):
                            if message.get(key) is not None:
                                self.state[key] = message[key]
                        rows = message.get("rows") or []
                        if message.get("full"):
                            self.state["rows"] = rows
                        else:
                            keep = {int(r["row"]): r for r in self.state.get("rows") or []}
                            keep.update({int(r["row"]): r for r in rows})
                            self.state["rows"] = [keep[k] for k in sorted(keep)]
                        self.state["cursor"] = message.get("cursor")
                        self.frames += 1
                    elif event == "scroll-changed":
                        self.scrolls.append(message)
                    elif event == "detached":
                        self.error = "detached"
                        return
                    elif not event and message.get("id") == 2 and not message.get("ok"):
                        self.error = f"attach-surface: {message.get('error')}"
                        return
        except (OSError, ValueError) as error:
            self.error = f"{type(error).__name__}: {error}"

    def snapshot(self):
        with self.lock:
            return json.loads(json.dumps(self.state)) if self.state else None, self.frames

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass


def answers_identify(path, timeout=5.0):
    """True when `path` is a cmux-tui daemon socket: it answers `identify` within `timeout`."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
            sock.settimeout(timeout)
            sock.connect(path)
            sock.sendall(b'{"id":1,"cmd":"identify"}\n')
            buf = b""
            while b"\n" not in buf:
                chunk = sock.recv(65536)
                if not chunk:
                    return False
                buf += chunk
            return bool(json.loads(buf.split(b"\n", 1)[0]).get("ok"))
    except (OSError, ValueError):
        return False


def daemon_pid_sockets(rpc):
    """The Unix sockets the app's own daemon process holds open (`debug.daemon` names its pid)."""
    try:
        pid = int((rpc("debug.daemon", timeout=15) or {}).get("pid") or 0)
    except Exception:  # noqa: BLE001  an older app has no debug.daemon pid; the other ways remain
        return []
    if not pid:
        return []
    try:
        out = subprocess.run(["/usr/sbin/lsof", "-a", "-p", str(pid), "-U", "-Fn"], capture_output=True, text=True,
                             stdin=subprocess.DEVNULL, timeout=20).stdout
    except (OSError, subprocess.TimeoutExpired):
        return []
    return [line[1:] for line in out.splitlines() if line.startswith("n/") and line.endswith(".sock")]


def daemon_socket(cli, app_sock, session, tag, env, rpc=None, tried=None):
    """The Mac app's daemon socket, the first candidate that answers `identify`: the sockets the app's daemon
    process holds (its pid from `debug.daemon`), the app CLI's `identify` for the home session, then a
    `cmux-app-TAG*.sock` under the app's TMPDIR or /tmp. The app runs its daemon with a per-build state dir and
    runtime scope, so a guessed path can be another listener that never answers (run 46591925701: the leg's
    first daemon read timed out after 30 s)."""
    candidates = list(daemon_pid_sockets(rpc)) if rpc else []
    try:
        named = ["--session", session] if session else []
        done = subprocess.run([cli, "--json", "--app-socket", app_sock, *named, "identify"], env=env,
                              capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=30)
        for line in reversed(done.stdout.splitlines()):
            try:
                path = (json.loads(line) or {}).get("socket_path")
            except (ValueError, AttributeError):
                continue
            if path:
                candidates.append(path)
    except (OSError, subprocess.TimeoutExpired):
        pass
    def guessed():
        # Two levels under TMPDIR and /tmp, and only once the named candidates did not answer: a recursive glob
        # there walked every tree under /tmp, symlinked Xcode trees included, for 28+ minutes on a loaded host
        # (aws-m4pro-7, 2026-12-02, load 622).
        for root in {env.get("TMPDIR") or "/tmp", "/tmp"}:
            for pattern in (f"cmux-app-{tag}*.sock", f"*/cmux-app-{tag}*.sock", f"*/*/cmux-app-{tag}*.sock"):
                yield from glob.glob(os.path.join(root, pattern))
    seen = []
    for path in itertools.chain(candidates, guessed()):
        if path in seen or path == app_sock or not os.path.exists(path):
            continue
        seen.append(path)
        if answers_identify(path):
            if tried is not None:
                tried.extend(seen)
            return path
    if tried is not None:
        tried.extend(seen)
    return None


def terminal_tab(snap, exclude_home=True):
    """The newest terminal tab of a non-home workspace: `(tab, workspace)`."""
    top = snap.get("topology") or snap
    found = None
    for ws in top.get("workspaces") or []:
        if exclude_home and ws.get("kind") == "home":
            continue
        for screen in ws.get("screens") or [{"panes": ws.get("panes") or []}]:
            for pane in screen.get("panes") or []:
                for tab in pane.get("tabs") or []:
                    if tab.get("kind") == "terminal" and not tab.get("isDead") and not tab.get("is_dead"):
                        found = (tab, ws)
    return found


def build_phone_grid(root, zig, log):
    """Builds ghostty-vt's `phone_grid` example (release) and returns its path, or None."""
    env = dict(os.environ)
    if zig:
        env["ZIG"] = zig
    tui = os.path.join(root, "cmux-tui")
    with open(log, "w") as f:
        done = subprocess.run(["cargo", "build", "--release", "-p", "ghostty-vt", "--example", "phone_grid"],
                              cwd=tui, env=env, stdout=f, stderr=subprocess.STDOUT, timeout=3600)
    if done.returncode != 0:
        return None
    target = os.environ.get("CARGO_TARGET_DIR") or os.path.join(tui, "target")
    path = os.path.join(target, "release", "examples", "phone_grid")
    return path if os.path.exists(path) else None


def phone_state(container, after=0.0):
    """The newest visible page's probe written after `after` (epoch s): `(state, snapshot path)`, or `(None, None)`."""
    best = (None, None)
    for path in glob.glob(os.path.join(container, "Documents", "grid-probe", "page-*", "state.json")):
        try:
            with open(path) as f:
                state = json.load(f)
        except (OSError, ValueError):
            continue
        if not state.get("visible") or not state.get("snapshot") or state.get("time", 0) < after:
            continue
        if best[0] is None or state.get("time", 0) > best[0].get("time", 0):
            best = (state, os.path.join(os.path.dirname(path), "snapshot.bin"))
    return best


def phone_grid(binary, state, snapshot):
    done = subprocess.run([binary, snapshot, *theme_args(state.get("theme"))], capture_output=True, text=True,
                          timeout=60)
    if done.returncode != 0:
        raise RuntimeError(f"phone_grid: {done.stderr.strip()[-300:]}")
    return json.loads(done.stdout)


def settle(mac, container, binary, seconds=30, quiet=1.5, after=0.0):
    """Until the Mac's grid and the phone's probe both hold still for `quiet` s, then one comparison:
    `(mac_state, phone_state_json, phone_grid, comparison)`; the last pair seen when `seconds` pass."""
    deadline = time.monotonic() + seconds
    last_key, since, last = None, time.monotonic(), None
    while time.monotonic() < deadline:
        state, snap = phone_state(container, after)
        mac_state, frames = mac.snapshot()
        key = (frames, state and state.get("seq"), state and state.get("debug", "").split(" draws=")[-1][:12])
        if state and mac_state and state.get("session") == "PendingTerminalSession":
            # The page is still connecting (run 46601864467 compared that empty page): not a phone grid yet.
            last = (mac_state, state, None, None)
        elif state and mac_state:
            if key != last_key:
                last_key, since = key, time.monotonic()
            grid = phone_grid(binary, state, snap)
            result = compare(mac_state, grid)
            last = (mac_state, state, grid, result)
            if result["ok"] or time.monotonic() - since >= quiet:
                return last
        time.sleep(0.4)
    return last


def daemon_send(path, surface, text):
    """`send {surface, text}` on its own connection (cmux-tui protocol 5)."""
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(15)
        sock.connect(path)
        f = sock.makefile("r")
        sock.sendall((json.dumps({"id": 1, "cmd": "identify"}) + "\n").encode())
        sock.sendall((json.dumps({"id": 2, "cmd": "send", "surface": surface,
                                  "bytes": base64.b64encode(text.encode()).decode()}) + "\n").encode())
        while True:
            line = f.readline()
            if not line:
                return False
            message = json.loads(line)
            if message.get("id") == 2:
                return bool(message.get("ok"))


def mac_top(mac):
    state, _ = mac.snapshot()
    return top_number([row_text(r) for r in grid_cells(state)[2]]) if state else None


TOP_LINE = re.compile(r"^line (\d{4})\b")


def top_number(texts):
    """The number of the first `line NNNN` row of a screen's rows, or None."""
    for text in texts:
        m = TOP_LINE.match(text.strip())
        if m:
            return int(m.group(1))
    return None


def leg(*, root, rpc, simctl, udid, bundle_id, phone_env, mac_cli, app_sock, session, tag, mac_env, out, screens,
        note, zig=None, phone_log=None):
    """The whole leg. Returns True when every check passed; writes grid-parity.json."""
    report = {"checks": []}

    def check(name, ok, detail):
        report["checks"].append({"name": name, "ok": bool(ok), "detail": detail})
        note(f"- grid parity, {name}: {'PASS' if ok else 'FAIL'} ({detail})")
        return ok

    def shot(name):
        phone = os.path.join(screens, f"grid-parity-{name}-phone.png")
        subprocess.run(simctl + ["io", udid, "screenshot", phone], capture_output=True)
        mac = os.path.join(screens, f"grid-parity-{name}-mac.png")
        try:
            rpc("debug.window_snapshot", {"path": mac, "webviews": False}, timeout=40)
        except Exception as error:  # noqa: BLE001  a missing Mac picture is noted; the checks stand
            return f"Mac picture failed ({type(error).__name__}), screens/{os.path.basename(phone)}"
        return f"screens/{os.path.basename(mac)}, screens/{os.path.basename(phone)}"

    t0 = time.monotonic()
    binary = build_phone_grid(root, zig, os.path.join(out, "phone-grid-build.log"))
    if not binary:
        return check("tooling", False, "ghostty-vt phone_grid did not build (phone-grid-build.log)")
    note(f"- grid parity: phone_grid built in {time.monotonic() - t0:.0f} s")
    found = terminal_tab(rpc("snapshot.get"))
    if not found:
        return check("tooling", False, "no terminal tab on the Mac")
    tab, ws = found
    surface = int(str(tab.get("surface")).split(":")[-1]) if str(tab.get("surface", "")).split(":")[-1].isdigit() else None
    link = tab.get("id")
    tried = []
    path = daemon_socket(mac_cli, app_sock, session, tag, mac_env, rpc=rpc, tried=tried)
    if surface is None or not path or not link:
        return check("tooling", False, f"surface {tab.get('surface')!r}, daemon socket {path!r} (tried "
                                       f"{[os.path.basename(t) for t in tried]}), tab {link!r}")
    note(f"- grid parity: Mac surface {surface}, daemon socket {os.path.basename(path)}")
    mac = MacGrid(path, surface)
    try:
        # The phone opens the Mac's terminal as the theme leg does (DEBUG demo `live-terminal`: it waits for the
        # link, opens the first terminal and waits for its attach), with the grid probe on. A `cmux://tab/` link
        # at launch left the page connecting past 90 s (run 46601864467).
        container = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"], capture_output=True,
                                   text=True).stdout.strip()
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
        since, launched = time.monotonic(), time.time()
        if phone_log is not None:
            subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-no-restore", "-cmux-mobile-demo",
                                     "live-terminal", "-cmux-mobile-grid-probe"], env=phone_env, check=True,
                           capture_output=True)
            shown = phone_log.wait_at(re.compile(r"demo step: live-terminal (shown|no \w+)"), 240, since=since)
            outcome = shown[1].group(1) if shown else "timed out"
            note(f"- grid parity: phone live-terminal {outcome} in {time.monotonic() - since:.0f} s")
            if outcome != "shown":
                shot("open")
                return check("phone terminal", False, f"the phone's live-terminal demo: {outcome}")
        else:
            env = dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL=f"cmux://tab/{link}")
            subprocess.run(simctl + ["launch", udid, bundle_id, "-cmux-mobile-grid-probe"], env=env, check=True,
                           capture_output=True)
        daemon_send(path, surface, COLOR_SCRIPT + "\r")
        time.sleep(1.5)
        settled = settle(mac, container, binary, seconds=90, after=launched)
        if not settled or settled[2] is None:
            why = (f"the phone's page stayed {settled[1].get('session')}" if settled else "no probe")
            shot("open")
            return check("phone terminal", False, f"{why} in 90 s (mac frames {mac.snapshot()[1]}, attach "
                                                   f"{mac.error or 'live'})")
        mac_state, state, grid, result = settled
        report["shell"] = {"mac": mac_state, "phone": grid, "phone_probe": state, "compare": result}
        sizes = f"Mac {result['size']['mac'][0]}x{result['size']['mac'][1]}, phone {result['size']['phone'][0]}x" \
                f"{result['size']['phone'][1]} (phone session {state.get('session')}, alternate {state.get('alternate')})"
        check("size", result["size"]["ok"], sizes)
        check("cells", result["cells"]["ok"],
              f"{result['cells']['compared']} cells, {result['cells']['differing']} differ"
              + (f"; first: {'; '.join(result['diffs'][:4])}" if result["diffs"] else ""))
        check("default colors", result["defaults"]["ok"],
              ", ".join(f"{k} mac {v['mac']} phone {v['phone']}" for k, v in result["defaults"].items() if k != "ok"))
        note(f"- grid parity, shell screens: {shot('shell')}")

        # Scroll: a full-screen app (less, alternate screen) at its end; one-row drags on the phone.
        daemon_send(path, surface, f"seq -f 'line %04g' 1 {LESS_LINES} | less +G\r")
        time.sleep(1.5)
        settled = settle(mac, container, binary, seconds=30, after=launched)
        settled = settled if settled and settled[3] else None
        start_top = top_number(settled[3]["mac_text"]) if settled else None
        steps, ok = [], settled is not None and start_top is not None
        for drag in (1, 1, 1, -1):
            if not ok:
                break
            before = mac_top(mac)
            with open(os.path.join(container, "Documents", "grid-probe", "command"), "w") as f:
                f.write(f"drag {drag}\n")
            time.sleep(1.0)
            settled = settle(mac, container, binary, seconds=20, after=launched)
            settled = settled if settled and settled[3] else None
            after = top_number(settled[3]["mac_text"]) if settled else None
            moved = None if before is None or after is None else before - after
            same = bool(settled and settled[3]["ok"])
            steps.append({"drag": drag, "mac_top_before": before, "mac_top_after": after, "moved": moved,
                          "phone_matches_mac": same,
                          "diffs": settled[3]["diffs"][:4] if settled else ["no probe"]})
            ok = ok and moved == drag and same
        report["scroll"] = {"start_top": start_top, "steps": steps}
        check("scroll one line per row dragged", ok and len(steps) == 4,
              "; ".join(f"drag {s['drag']:+d}: Mac top {s['mac_top_before']}->{s['mac_top_after']}"
                        f" ({'phone same' if s['phone_matches_mac'] else 'phone DIFFERS'})" for s in steps)
              or f"less never settled (top {start_top})")
        note(f"- grid parity, less screens: {shot('less')}")
        daemon_send(path, surface, "q")
    finally:
        mac.close()
        with open(os.path.join(out, "grid-parity.json"), "w") as f:
            json.dump(report, f, indent=1)
    return all(c["ok"] for c in report["checks"])


def app_rpc(sock):
    """A JSON-RPC call on the Mac app's socket (the rig's `rpc`): the result dict, or `{"error": ...}`."""
    def rpc(method, params=None, timeout=30):
        try:
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
                conn.settimeout(timeout)
                conn.connect(sock)
                conn.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
                buf = b""
                while not buf.endswith(b"\n"):
                    chunk = conn.recv(1 << 20)
                    if not chunk:
                        break
                    buf += chunk
            reply = json.loads(buf)
            if not reply.get("ok"):
                return {"error": reply.get("error")}
            return reply["result"] if isinstance(reply.get("result"), dict) else {"result": reply.get("result")}
        except (OSError, ValueError) as error:
            return {"error": str(error)}
    return rpc


def cli_env(sock):
    """The app CLI's environment (the rig's grid_cli_env): the app's socket and the user's TMPDIR."""
    import pwd
    env = {"HOME": pwd.getpwuid(os.getuid()).pw_dir, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
           "CMUX_NEXT_SOCKET_PATH": sock, "CMUX_QUIET": "1"}
    temp = subprocess.run(["/usr/bin/getconf", "DARWIN_USER_TEMP_DIR"], capture_output=True, text=True).stdout.strip()
    if temp:
        env["TMPDIR"] = temp
    return env


def dump(pair_json, root, zig=None, relaunch=True, seconds=60):
    """One look at an always-on pair (scripts/ios-live, `ios-live pair grid`): the Mac terminal's grid and the
    phone's, as text rows, and whether they match. `pair_json` is the pair's pair.json (cmux_next_pair_e2e.py
    --hold). A phone app with no fresh grid probe is relaunched on the Mac's terminal with the probe on, as the
    leg does (`relaunch`); the Mac is never touched. Returns the JSON-able answer."""
    with open(pair_json) as f:
        pair = json.load(f)
    sock, tag, mac_app = pair["socket"], pair["tag"], pair["mac_app"]
    udid, bundle_id = pair["udid"], pair.get("phone_bundle") or pair.get("bundle_id")
    simctl = ["xcrun", "simctl"] + (["--set", pair["sims"]] if pair.get("sims") else [])
    rpc = app_rpc(sock)
    out = {"pair": {"udid": udid, "tag": tag}}
    found = terminal_tab(rpc("snapshot.get"))
    if not found:
        return dict(out, ok=False, error="no terminal tab on the Mac")
    tab, _ws = found
    tail = str(tab.get("surface", "")).split(":")[-1]
    surface = int(tail) if tail.isdigit() else None
    tried = []
    path = daemon_socket(os.path.join(mac_app, "Contents/Resources/bin/cmux"), sock, None, tag, cli_env(sock),
                         rpc=rpc, tried=tried)
    if surface is None or not path:
        return dict(out, ok=False, error=f"surface {tab.get('surface')!r}, daemon socket {path!r}")
    binary = build_phone_grid(root, zig or grid_zig(), os.path.join(os.path.dirname(pair_json), "phone-grid-build.log"))
    if not binary:
        return dict(out, ok=False, error="ghostty-vt phone_grid did not build (phone-grid-build.log beside pair.json)")
    container = subprocess.run(simctl + ["get_app_container", udid, bundle_id, "data"], capture_output=True,
                               text=True).stdout.strip()
    mac = MacGrid(path, surface)
    try:
        after = time.time() - 30
        if relaunch and phone_state(container, after)[0] is None:
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True)
            after = time.time()
            # Setup marked done by the launch argument (it seeds the key: toggles.md), as the verify scripts launch: a
            # held pair's phone can be reinstalled by its supervisor, which drops the rig's plist, and then sat on
            # setup's "Choose a space" with no terminal, so no probe (cmux10s-mac-mini, 2026-12-01).
            # The pair's Mac named to focus, as the rig launches it (CMUX_MOBILE_FOCUS_MAC): the account also lists
            # stale rig Macs, and without it the link came up only past the demo's 120 s wait ("live-terminal no
            # link", cmux10s-mac-mini 2026-12-01).
            env = dict(os.environ)
            if pair.get("mac_id"):
                env["SIMCTL_CHILD_CMUX_MOBILE_FOCUS_MAC"] = str(pair["mac_id"])
            # The phone opens the very tab the Mac side reads, as a tapped cmux link opens it (the rig's open-live
            # leg): the live-terminal demo waited on the focused Mac's link and gave up at 120 s while the phone
            # was connected ("live-terminal no link", cmux10s-mac-mini 2026-12-02), and it picks the first terminal.
            link = tab.get("id") if isinstance(tab.get("id"), str) and re.fullmatch(r"tab_[0-9a-f]{32}", tab["id"]) else None
            if link:
                env["SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL"] = f"cmux://tab/{link}"
            opener = [] if link else ["-cmux-mobile-demo", "live-terminal"]
            subprocess.run(simctl + ["launch", udid, bundle_id, "-cmuxMobile.setupComplete", "YES",
                                     "-cmux-mobile-no-restore", *opener,
                                     "-cmux-mobile-grid-probe"], env=env, capture_output=True, check=True)
            out["opened"] = f"cmux://tab/{link}" if link else "live-terminal demo"
            out["relaunched"] = True
        settled = settle(mac, container, binary, seconds=seconds, after=after)
    finally:
        mac.close()
    if not settled or settled[3] is None:
        why = f"the phone's page stayed {settled[1].get('session')}" if settled else "no phone grid probe"
        return dict(out, ok=False, error=f"{why} in {seconds} s (a build without -cmux-mobile-grid-probe has none)")
    result = settled[3]
    return dict(out, ok=result["ok"], size=result["size"], cells=result["cells"], defaults=result["defaults"],
                diffs=result["diffs"], mac=result["mac_text"], phone=result["phone_text"])


def grid_zig():
    fleet = "/Users/Shared/cmux-build-fleet/tools/bin/zig"
    return os.environ.get("ZIG") or (fleet if os.access(fleet, os.X_OK) else None)


def main(argv=None):
    import argparse
    import sys
    ap = argparse.ArgumentParser(description="The iOS grid parity leg's tools.")
    ap.add_argument("--dump", metavar="PAIR_JSON", required=True,
                    help="an always-on pair's pair.json: print both grids and whether they match (one JSON object)")
    ap.add_argument("--no-relaunch", action="store_true", help="read the phone's probe as it is; never relaunch")
    ap.add_argument("--seconds", type=int, default=60)
    a = ap.parse_args(argv)
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    answer = dump(a.dump, root, relaunch=not a.no_relaunch, seconds=a.seconds)
    print(json.dumps(answer, indent=1))
    return 0 if answer.get("ok") else 1


if __name__ == "__main__":
    raise SystemExit(main())
