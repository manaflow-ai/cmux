"""Restart to Update migration fixture for run.py --fixture: three document windows (the selected one, B, is neither
the first nor the last created), a shell in each, the harness's FIFO-gated agent turns opened as chat tabs in A and C
with a draft typed into each composer, then after the relaunch: the same windows and frames, B key and frontmost and
staying so for 10 s after its shell answers (debug.focus and the window server sampled every 100 ms), the same session
ids and agent pids, every shell answering a fresh command with its old pid, and the drafts unchanged.

    run.py --app OLD.app --to-app NEW.app --tag T --out DIR --sessions --agent-count 2 --terminal-count 2 \
        --activate --fixture migration_fixture.py

Timings are from the click (the install_clicked mark): old exit, new first window, new socket, B's shell answers.
"""
import json, os, random, re, socket, subprocess, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
WINDOWS_JS = os.path.join(HERE, "../../measure/graceful-relaunch-windows.js")
FRONT_JS = os.path.join(HERE, "front_app_sampler.js")
# A run's own names: a tag's state keeps earlier runs' windows, and their tabs carry the same base names.
RUN = "%04x" % random.randrange(1 << 16)
NAMES = {"A": f"Mig A first {RUN}", "B": f"Mig B selected {RUN}", "C": f"Mig C last {RUN}"}
WORKSPACES = {letter: f"Mig {letter} {RUN}" for letter in "ABC"}


def window_id(key):
    """debug.focus names windows by their UUID key; topology by win_<hex>."""
    return key if key.startswith("win_") else "win_" + key.replace("-", "").lower()


def window_key(win):
    """The debug.* RPCs' window id (a UUID) for topology's win_<hex>."""
    h = win[len("win_"):] if win.startswith("win_") else win
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:]}".lower() if len(h) == 32 else win
SHELL_FN = "mig(){ printf 'MIG%s-%s\\n' \"$$\" \"$(($1+$2))\"; }"
DRAFTS = ["draft alpha one kept", "draft charlie two kept"]
KEYS = {"a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
        "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
        "m": 46, " ": 49}


def sock_path(ctx):
    """The control socket: the /tmp name run.py uses, else the state-folder socket it links to (the relaunched app
    gets no harness environment and may not keep the /tmp link)."""
    state = os.path.expanduser("~/.local/state/cmux/" + os.path.basename(ctx["sock"]))
    for path in (ctx["sock"], state):
        if os.path.exists(path):
            return path
    return ctx["sock"]


def call(ctx, method, params=None, timeout=10):
    reply = ctx["rpc"](sock_path(ctx), method, params or {}, timeout)
    if "error" in reply:
        raise RuntimeError(f"{method}: {reply['error']}")
    return reply.get("result", reply)


def action(ctx, name, retry_s=0, **params):
    """`retry_s`: retry an `unavailable` answer (a new window shows its tab a moment after it exists) that long."""
    deadline = time.monotonic() + retry_s
    while True:
        try:
            return call(ctx, "action.run", {"id": name, **params})
        except RuntimeError as error:
            if "unavailable" not in str(error) or time.monotonic() > deadline:
                raise
            time.sleep(0.2)


def topology(ctx):
    return (call(ctx, "snapshot.get") or {}).get("topology") or {}


def acp(ctx, method, params, timeout=10):
    c = socket.socket(socket.AF_UNIX)
    c.settimeout(timeout)
    c.connect(os.path.join(ctx["acp_home"], "acpmux.sock"))
    try:
        c.sendall((json.dumps({"jsonrpc": "2.0", "id": 7, "method": method, "params": params}) + "\n").encode())
        for line in c.makefile("r"):
            message = json.loads(line)
            if message.get("id") == 7:
                return message.get("result", message)
    finally:
        c.close()
    return None


def draft(ctx, sid):
    reply = acp(ctx, "_acpmux/draft_get", {"sessionId": sid}) or {}
    value = reply.get("text") if isinstance(reply, dict) else None
    if value is None and isinstance(reply, dict) and isinstance(reply.get("draft"), dict):
        value = reply["draft"].get("text")
    if value is None and isinstance(reply, dict) and isinstance(reply.get("draft"), str):
        value = reply["draft"]
    return value if value is not None else reply


def tabs(t):
    for ws in t.get("workspaces", []):
        # The window that shows the workspace (every window's sidebar lists them all).
        win = next((w for w in t.get("windows", []) if w.get("workspace") == ws["id"]), None)
        for sc in ws.get("screens", []):
            for pane in sc.get("panes", []):
                for tab in pane.get("tabs", []):
                    yield dict(window=win and win["id"], workspace=ws["id"], workspace_name=ws.get("name"),
                               pane=pane["id"], selected=pane.get("selected_tab") == tab["id"], **tab)


def main_frames(ctx):
    """The app's own document-window frames (debug.window_list kind main): sorted [title, x, y, width, height]."""
    rows = call(ctx, "debug.window_list") or {}
    rows = rows.get("windows", rows) if isinstance(rows, dict) else rows
    return sorted([w.get("title"), *(round(w["frame"][k]) for k in ("x", "y", "width", "height"))]
                  for w in rows if w.get("kind") == "main" and w.get("visible", True))


def tab_named(t, name):
    return next((x for x in tabs(t) if x.get("name") == name), None)


def cli(ctx, *args, timeout=8):
    binary = os.path.join(ctx["v1"], "Contents/Resources/bin/cmux")
    return subprocess.run([binary, *args], capture_output=True, text=True, timeout=timeout)


def daemon_socket(ctx):
    return ctx["terminals"][0].socket


def shell_answer(ctx, tab, term, wait_ms):
    """Sends mig A B to the tab through the app; returns (shell pid, sent time) when its screen shows the sum."""
    a, b = random.sample(range(100000, 999999), 2)
    sent = time.time()
    action(ctx, "terminal.sendText", target=tab, args={"text": f"mig {a} {b}\r"})
    done = cli(ctx, "--socket", daemon_socket(ctx), "terminal", term, "screen", "wait", "--pattern",
               f"^MIG[0-9]+-{a + b}$", "--timeout-ms", str(wait_ms), timeout=wait_ms / 1000 + 5)
    if done.returncode:
        return None, sent
    text = cli(ctx, "--socket", daemon_socket(ctx), "terminal", term, "screen", "read", "--unwrap", "--lines", "12").stdout
    found = re.findall(rf"(?m)^MIG(\d+)-{a + b}$", text)
    return (int(found[-1]) if found else -1), sent


def focus_sample(ctx):
    report = call(ctx, "debug.focus", timeout=2)
    t = topology(ctx)
    wins = {w["id"]: w for w in t.get("windows", [])}
    names = {ws["id"]: ws.get("name") for ws in t.get("workspaces", [])}
    return {"t": time.time(), "app_active": report.get("app_active"),
            "key": [window_id(w["id"]) for w in report.get("windows", []) if w.get("is_key")],
            "focus_window": (t.get("focus") or {}).get("window"),
            "workspaces": {w: names.get(v.get("workspace")) for w, v in wins.items()}}


def prepare(ctx):
    log, out = ctx["log"], ctx["out"]
    before = {}
    t = topology(ctx)
    first = [w["id"] for w in t.get("windows", [])]
    before["launch_windows"] = first
    # The launch window stays as it opened (Home); A, B and C: new terminal windows, in that order.
    windows = {}
    for letter in "ABC":
        known = {w["id"] for w in topology(ctx).get("windows", [])}
        try:
            made = action(ctx, "new.terminal.window")
        except RuntimeError as error:
            # A busy app answers past the RPC's 2 s deadline while the action still runs: find its window below.
            if "timeout" not in str(error):
                raise
            made = {}
        tab = next((x for x in made.get("created", []) if x.startswith("tab_")), None)
        deadline = time.monotonic() + 20
        row = None
        while tab and time.monotonic() < deadline and not (row and row["window"]):
            row = next((x for x in tabs(topology(ctx)) if x["id"] == tab), None)
            time.sleep(0.1)
        # The window is the one this action added (a new tab can list under another window for a moment).
        added = []
        while time.monotonic() < deadline:
            t = topology(ctx)
            added = [w for w in t.get("windows", []) if w["id"] not in known]
            if added and (tab or any(x["workspace"] == added[0]["workspace"] for x in tabs(t))):
                break
            time.sleep(0.1)
        if not tab and added:
            tab = next(x["id"] for x in tabs(t) if x["workspace"] == added[0]["workspace"])
        if not tab:
            raise RuntimeError(f"new.terminal.window made no tab: {json.dumps(made)[:500]}")
        windows[letter] = added[0]["id"] if added else row["window"]
        action(ctx, "renameTab", retry_s=10, target=tab, args={"name": NAMES[letter]})
    for letter in "ABC":
        action(ctx, "renameWorkspace", retry_s=10, target=next(x for x in tabs(topology(ctx)) if x.get("name") == NAMES[letter])["workspace"],
               args={"name": WORKSPACES[letter]})
    # Each shell gets the probe function and answers once; its pid is the one that must answer after the relaunch.
    shells = {}
    t = topology(ctx)
    for letter in "ABC":
        tab = tab_named(t, NAMES[letter])
        action(ctx, "terminal.sendText", retry_s=10, target=tab["id"], args={"text": SHELL_FN + "\r"})
        pid, _ = shell_answer(ctx, tab["id"], tab["terminal"], 5000)
        if not pid:
            raise RuntimeError(f"shell in {letter} did not answer before the click")
        shells[letter] = {"tab": tab["id"], "term": tab["terminal"], "terminal_key": tab.get("terminal_key"), "pid": pid}
    # The app active the way a person's click makes it (LaunchServices; an ssh-launched app cannot activate itself
    # while another app is in front), so typing reaches the composers.
    subprocess.run(["/usr/bin/open", ctx["v1"]], timeout=20)
    time.sleep(1.0)
    # The agents' chats: agent 1 in A, agent 2 in C; a draft typed into each composer.
    chats = []
    for agent, letter, text in zip(ctx["agents"], "AC", DRAFTS):
        pane = tab_named(topology(ctx), NAMES[letter])["pane"]
        opened = cli(ctx, "--socket", sock_path(ctx), "agent", "open-tab", agent.session, "--target", pane, timeout=20)
        deadline = time.monotonic() + 15
        chat = None
        while time.monotonic() < deadline and not chat:
            chat = next((x for x in tabs(topology(ctx)) if x.get("agent_session") == agent.session
                         and not x["id"].startswith("pending_")), None)
            time.sleep(0.2)
        if not chat:
            raise RuntimeError(f"agent {agent.session} chat tab did not open: {opened.stdout}{opened.stderr}")
        time.sleep(2.0)  # the chat page loads its composer
        steps = []
        for ch in text:
            steps += [{"key_code": KEYS[ch], "down": True, "after_ms": 25}, {"key_code": KEYS[ch], "down": False, "after_ms": 15}]
        for _ in range(5):
            try:
                call(ctx, "tab.focus", {"tab": chat["id"]})
                typed = call(ctx, "debug.key", {"sequence": steps, "key_window": "page", "window": window_key(chat["window"]), "pane": chat["pane"]})
            except (OSError, ValueError, RuntimeError) as error:
                typed = {"error": str(error)[:300]}
            if not (isinstance(typed, dict) and "no Chromium page window" in str(typed.get("error"))):
                break
            time.sleep(2.0)  # the chat page is still loading
        deadline = time.monotonic() + 8
        seen = None
        while time.monotonic() < deadline:
            seen = draft(ctx, agent.session)
            if seen == text:
                break
            time.sleep(0.2)
        chats.append({"session": agent.session, "window": chat["window"], "pane": chat["pane"], "tab": chat["id"],
                      "typed_reply": typed, "draft_before": seen, "draft_typed": seen == text, "text": text,
                      "harness_pid": agent.harness_pid})
        if seen != text:
            log("draft did not reach acpmux by typing; setting it", agent.session, repr(seen))
            acp(ctx, "_acpmux/draft_set", {"sessionId": agent.session, "text": text})
            chats[-1]["draft_before"] = draft(ctx, agent.session)
    # B is the selected window: key, front, its shell tab selected; the app active as when a person clicks.
    subprocess.run(["/usr/bin/open", ctx["v1"]], timeout=20)
    focused = call(ctx, "debug.window.focus", {"window": window_key(windows["B"]), "activate": True})
    call(ctx, "tab.focus", {"tab": shells["B"]["tab"]})
    time.sleep(0.5)
    before.update(windows=windows, shells=shells, chats=chats, focus_reply=focused, focus=focus_sample(ctx),
                  topology=topology(ctx), sessions=acp(ctx, "_acpmux/sessions", {}), main_frames=main_frames(ctx))
    log("fixture before", json.dumps({k: before[k] for k in ("windows", "shells", "focus")}))
    if before["focus"]["key"] != [windows["B"]] or not before["focus"]["app_active"]:
        log("WARNING: B is not the only key window or the app is not active before the click", json.dumps(before["focus"]))
    # Window server samplers, from now through the relaunch (75 s).
    ctx["samplers"] = [
        subprocess.Popen(["/usr/bin/osascript", "-l", "JavaScript", WINDOWS_JS, "75", os.path.join(out, "frames.jsonl"), "cmux"],
                         stdout=open(os.path.join(out, "frames-sampler.log"), "w"), stderr=subprocess.STDOUT),
        subprocess.Popen(["/usr/bin/osascript", "-l", "JavaScript", FRONT_JS, "75", os.path.join(out, "front.jsonl")],
                         stdout=open(os.path.join(out, "front-sampler.log"), "w"), stderr=subprocess.STDOUT)]
    time.sleep(0.5)
    ctx["before"] = before
    with open(os.path.join(out, "fixture-before.json"), "w") as f:
        json.dump(before, f, indent=1)
    return {k: before[k] for k in ("windows", "shells", "chats", "focus")}


def _after_click(ctx, t_click):
    """From the click: the new app's socket, B's shell answering, then focus every 100 ms until 10 s after the answer."""
    probe = ctx["probe"]
    v1 = ctx["v1_pid"]
    b = ctx["before"]["shells"]["B"]
    deadline = t_click + 120
    while time.time() < deadline:
        try:
            ident = call(ctx, "system.identify", timeout=1)
            if int(ident.get("pid", v1)) != v1:
                probe["socket_s"] = time.time() - t_click
                probe["new_pid"] = int(ident["pid"])
                probe["build"] = ident.get("build")
                break
        except (OSError, ValueError, RuntimeError):
            pass
        time.sleep(0.02)
    else:
        probe["error"] = "no new app on the socket in 120 s"
        return
    samples = probe["focus_samples"] = []
    attempts = 0
    while time.time() < deadline and "shell_s" not in probe:
        try:
            samples.append(focus_sample(ctx))
        except (OSError, ValueError, RuntimeError) as error:
            samples.append({"t": time.time(), "error": str(error)[:200]})
        try:
            attempts += 1
            t = topology(ctx)
            tab = tab_named(t, NAMES["B"]) or next((x for x in tabs(t) if x["id"] == b["tab"]), None)
            if tab:
                pid, sent = shell_answer(ctx, tab["id"], tab["terminal"], 400)
                if pid:
                    probe.update(shell_s=time.time() - t_click, shell_pid=pid, shell_attempts=attempts,
                                 shell_sent_s=sent - t_click, shell_tab=tab["id"], shell_term=tab["terminal"])
                    break
        except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired) as error:
            probe.setdefault("shell_errors", []).append(str(error)[:200])
        time.sleep(0.05)
    end = time.time() + 10
    while time.time() < end:
        start = time.time()
        try:
            samples.append(focus_sample(ctx))
        except (OSError, ValueError, RuntimeError) as error:
            samples.append({"t": time.time(), "error": str(error)[:200]})
        time.sleep(max(0.0, 0.1 - (time.time() - start)))


def clicked(ctx, t_send):
    ctx["probe"] = {}
    ctx["t_send"] = t_send
    ctx["probe_thread"] = threading.Thread(target=_after_click, args=(ctx, t_send), daemon=True)
    ctx["probe_thread"].start()


def frames_by_pid(path):
    """The last sample's layer-0 windows of each pid ({pid: [[number, x, y, w, h], ...]} front to back) and, per sample,
    the front layer-0 window's pid and number."""
    epoch, fronts, last = None, [], {}
    with open(path) as f:
        for line in f:
            row = json.loads(line)
            if "epoch" in row:
                epoch = row["epoch"]
                continue
            docs = [w for w in row["w"] if w[3] == 0 and w[4] > 0 and w[7] >= 50 and w[8] >= 50]  # no 0x0 helper windows
            fronts.append((epoch + row["t"], docs[0][0] if docs else None, docs[0][2] if docs else None,
                           docs[0][5:9] if docs else None))
            by = {}
            for w in docs:
                by.setdefault(w[0], []).append([w[2], *w[5:9]])
            for pid, rows in by.items():
                last[pid] = rows
    return fronts, last


def after(ctx):
    before, log, out = ctx["before"], ctx["log"], ctx["out"]
    click = ctx["click_unix_ms"] / 1000
    ctx["probe_thread"].join(60)
    probe = ctx["probe"]
    rows = ctx["rows"]
    # The relaunched app: the pid on the new socket, else the pid whose first window came after the click (run.py's
    # v2_pid can be an earlier v2 process, such as the staging check's).
    new = probe.get("new_pid") or next((r["pid"] for r in rows if r["pid"] != ctx["v1_pid"]
                                        and r["name"] == "launch.first_window_frame_committed"
                                        and r["unix_ms"] / 1000 >= click), ctx["v2_pid"])
    with open(os.path.join(out, "probe.json"), "w") as f:
        json.dump({"new_pid": new, "sock": sock_path(ctx), **probe}, f, indent=1)
    ctx["rpc_wait"] = time.monotonic() + 30
    while not os.path.exists(sock_path(ctx)) and time.monotonic() < ctx["rpc_wait"]:
        time.sleep(0.1)

    def mark(name):
        r = next((r for r in rows if r["pid"] == new and r["name"] == name), None)
        return r and round(r["unix_ms"] / 1000 - click, 3)

    timing = {"click_to_old_exit_s": ctx["t_exit"] and round(ctx["t_exit"] - click, 3),
              "click_to_new_first_window_s": mark("launch.first_window_frame_committed"),
              # The probe's times are from the request's send; the click mark is a few ms later.
              "click_to_new_socket_s": probe.get("socket_s") and round(ctx["t_send"] + probe["socket_s"] - click, 3),
              "click_to_selected_shell_answers_s": probe.get("shell_s") and round(ctx["t_send"] + probe["shell_s"] - click, 3),
              "send_to_click_mark_ms": round((click - ctx["t_send"]) * 1000, 1),
              "shell_attempts": probe.get("shell_attempts")}
    t = topology(ctx)
    win_ids = [w["id"] for w in t.get("windows", [])]
    windows_kept = sorted(win_ids) == sorted(w["id"] for w in before["topology"]["windows"])
    # Focus: every sample from the shell's answer for 10 s names B as the only key window, B's workspace still Mig B.
    B = before["windows"]["B"]
    answered = timing["click_to_selected_shell_answers_s"]
    samples = probe.get("focus_samples", [])
    window = [s for s in samples if answered is not None and s["t"] - click >= answered]
    bad = [s for s in window if s.get("error") or s.get("key") != [B] or not s.get("app_active")
           or s.get("focus_window") != B or (s.get("workspaces") or {}).get(B) != WORKSPACES["B"]]
    early_bad = [s for s in samples if answered is not None and s["t"] - click < answered and s.get("key") and s.get("key") != [B]]
    # Window server: the front layer-0 window from the new window's appearance on, and the frames before and after.
    for p in ctx.get("samplers", []):
        p.wait(90)
    fronts, last = frames_by_pid(os.path.join(out, "frames.jsonl"))
    old_frames, new_frames = last.get(ctx["v1_pid"]), last.get(new)
    old_front = next(((f[3]) for f in reversed(fronts) if f[1] == ctx["v1_pid"]), None)
    after_answer = [f for f in fronts if answered is not None and f[0] / 1000 - click >= answered and f[0] / 1000 - click <= answered + 10]
    ws_bad = [f for f in after_answer if f[1] != new or f[3] != old_front]
    front_app = []
    with open(os.path.join(out, "front.jsonl")) as f:
        front_app = [json.loads(line) for line in f if line.strip()]
    front_after = [r for r in front_app if "pid" in r and answered is not None and answered <= r["unix_ms"] / 1000 - click <= answered + 10]
    front_bad = [r for r in front_after if r["pid"] != new]
    # Shells: each old shell answers a fresh command with its old pid.
    shells = {}
    for letter, s in before["shells"].items():
        tab = tab_named(t, NAMES[letter]) or next((x for x in tabs(t) if x["id"] == s["tab"]), None)
        pid = None
        if tab:
            pid, _ = shell_answer(ctx, tab["id"], tab["terminal"], 3000)
        shells[letter] = {"before": s["pid"], "after": pid, "same_tab": bool(tab and tab["id"] == s["tab"]),
                          "same_term": bool(tab and tab["terminal"] == s["term"]), "ok": pid == s["pid"]}
    chats = []
    for c in before["chats"]:
        now = draft(ctx, c["session"])
        tab = next((x for x in tabs(t) if x.get("agent_session") == c["session"]), None)
        alive = bool(c["harness_pid"]) and subprocess.run(["/bin/kill", "-0", str(c["harness_pid"])]).returncode == 0
        chats.append({"session": c["session"], "draft_before": c["draft_before"], "draft_after": now,
                      "draft_same": now == c["draft_before"] == c["text"], "draft_typed": c["draft_typed"],
                      "chat_tab_window_before": c["window"], "chat_tab_window_after": tab and tab["window"],
                      "harness_pid": c["harness_pid"], "harness_alive": alive})
    sessions_after = acp(ctx, "_acpmux/sessions", {})
    main_after = main_frames(ctx)
    ids = lambda r: sorted(s.get("sessionId") for s in (r or {}).get("sessions", []))
    result = {
        "timing": timing, "probe": {k: v for k, v in probe.items() if k != "focus_samples"},
        "windows_before": [w["id"] for w in before["topology"]["windows"]], "windows_after": win_ids,
        "windows_kept": windows_kept,
        "main_frames_before": before["main_frames"], "main_frames_after": main_after,
        "frames_kept": before["main_frames"] == main_after,
        # The window server's layer-0 rects (document windows and their child windows, such as chat pages); informational.
        "cg_frames_before": old_frames, "cg_frames_after": new_frames,
        "cg_frames_same": bool(old_frames and new_frames) and sorted(f[1:] for f in old_frames) == sorted(f[1:] for f in new_frames),
        "selected_frame_before": old_front,
        "focus": {"samples_after_answer": len(window), "bad_after_answer": bad[:10], "bad_count": len(bad),
                  "key_other_than_B_before_answer": early_bad[:5],
                  "windowserver_samples": len(after_answer), "windowserver_bad": len(ws_bad), "windowserver_bad_first": ws_bad[:3],
                  "front_app_samples": len(front_after), "front_app_bad": len(front_bad), "front_app_bad_first": front_bad[:3]},
        "shells": shells, "chats": chats,
        "sessions_before": ids(before["sessions"]), "sessions_after": ids(sessions_after),
        "sessions_kept": ids(before["sessions"]) == ids(sessions_after),
    }
    result["passed"] = bool(windows_kept and result["frames_kept"] and answered is not None and window and not bad
                            and not ws_bad and not front_bad and all(s["ok"] for s in shells.values())
                            and all(c["draft_same"] and c["harness_alive"] for c in chats) and result["sessions_kept"])
    with open(os.path.join(out, "focus-samples.json"), "w") as f:
        json.dump(samples, f)
    with open(os.path.join(out, "fixture-after.json"), "w") as f:
        json.dump(result, f, indent=1)
    log("fixture after", json.dumps({k: result[k] for k in ("timing", "windows_kept", "frames_kept", "focus", "shells",
                                                            "chats", "sessions_kept", "passed")})[:4000])
    return result
