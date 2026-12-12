#!/usr/bin/env python3
"""The chat menu's Session Recap row (cmux#69706) and the recap it turns off, shot in a tagged cmux NEXT app.

Leo: "i feel like i shuold be able to disable session recaps" / "while im in the chat itself im not sure how the cli
does it". The app is built at a commit by session-recap-row-shots.sh and launched as local_chat_first_reply.py does
(a scratch HOME with the pinned Claude Code, its own acpmux home and socket, the route's environment):

  1. chat B (recap left at its default, on): New chat, then three short turns sent with the composer's Send
     (debug.agent_pane compose_send, a person's gesture, so each is a person's prompt; a recap needs MIN_TURNS 3);
  2. chat A, the same three turns, then the chat's right-click menu (debug.mouse, button right, on the pane) shot
     with its popup (1-row-checked.png); Escape; the menu's Session Recap row run (debug.agent_pane menu_item, the
     row's own action through the same editContextMenu the right-click builds); the menu opened again and shot
     (2-row-unchecked.png);
  3. a fresh New chat hides both, for AWAY (acpmux hub/away_recap.rs, 5 minutes, a constant with no setting) plus a
     margin, until chat B's recap record is written (or a bound);
  4. chat B shown again: its recap shows (3-recap-on.png); chat A shown again: none (4-recap-off.png).

Output: SRR PASS|FAIL lines, SESSION-RECAP-ROW-SHOTS {json}, OUT/result.json and OUT/shots/*.png.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "cmux-next"))
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bench_memory as bm  # noqa: E402
import local_chat_first_reply as lc  # noqa: E402

PROMPTS = ["Reply with exactly: ok", "Reply with exactly: two", "Reply with exactly: three"]
TURN_TIMEOUT_S = 240
AWAY_S = 5 * 60  # acpmux hub/away_recap.rs AWAY
AWAY_MARGIN_S = 60
RECAP_BOUND_S = 14 * 60  # past AWAY: ASK_AFTER (3 min) plus the ask's own 60 s timeout, then some
CUA = os.path.expanduser("~/.local/bin/cua-driver")

checks: list[dict] = []


def say(*words):
    print("SRR", *words, flush=True)


def check(name: str, ok: bool, detail=None):
    checks.append({"name": name, "ok": bool(ok), "detail": detail})
    say("PASS" if ok else "FAIL", name, json.dumps(detail)[:400] if detail is not None else "")


def last_turn_key(run: lc.Run, sid: str):
    turn = lc.last_turn(run, sid)
    return (turn.get("startedAt"), turn.get("endedAt")) if turn else None


def send_turn(run: lc.Run, sid: str | None, text: str, before: dict | None = None) -> str | None:
    """One turn sent with the composer's Send; waits for its end. sid None: the chat's first turn (finds its id)."""
    prior = last_turn_key(run, sid) if sid else None
    got, end = None, time.monotonic() + 30
    while time.monotonic() < end:
        got = run.pane("compose_send", text=text)
        inner = got.get("result") if isinstance(got.get("result"), dict) else got
        if not got.get("error") and not inner.get("error"):
            break
        if "no composer" not in json.dumps(got):
            say("compose_send:", json.dumps(got)[:300])
            return None
        time.sleep(0.2)
    if sid is None:
        end = time.monotonic() + 15
        while sid is None and time.monotonic() < end:
            found = lc.new_session(run, before or {})
            sid = found[0] if found else None
            time.sleep(0.2)
        if sid is None:
            say("no session appeared after the first Send")
            return None
    end = time.monotonic() + TURN_TIMEOUT_S
    while time.monotonic() < end:
        key = last_turn_key(run, sid)
        if key and key != prior and isinstance(key[1], int):
            return sid
        time.sleep(0.3)
    say("turn did not end:", sid, text)
    return None


def chat_with_turns(run: lc.Run, neutral: str, model: str) -> str | None:
    before = lc.listed_sessions(run) or {}
    code, out, err = run.cmux("agent", "new-chat", "--cwd", neutral, "--model", model, "--focus", "--json", timeout=60)
    if code != 0:
        say("new-chat failed:", (err or out)[-300:])
        return None
    sid = None
    for i, prompt in enumerate(PROMPTS):
        sid = send_turn(run, sid, prompt, before if i == 0 else None)
        if sid is None:
            return None
    return sid


def pane_id(run: lc.Run) -> str | None:
    got = run.pane("chat_state")
    return got.get("pane") if isinstance(got, dict) else None


def cua(tool: str, args: dict) -> dict:
    if not os.access(CUA, os.X_OK):
        return {"error": "no cua-driver"}
    r = subprocess.run([CUA, "call", tool, json.dumps(args)], capture_output=True, text=True, timeout=60)
    try:
        return json.loads(r.stdout)
    except ValueError:
        return {"raw": r.stdout[-300:], "err": r.stderr[-300:]}


def shoot_with_menu(run: lc.Run, pid: int, path: str) -> bool:
    """The window and its open popup menu: NX_CAPTURE's shot --with-popups, else CuaDriver's desktop shot."""
    cap = os.environ.get("NX_CAPTURE")
    if cap:
        r = subprocess.run(["bash", cap, "shot", "--pid", str(pid), "--with-popups", "--out", path],
                           capture_output=True, text=True, timeout=60)
        say("capture", os.path.basename(path), r.returncode, r.stderr.strip()[:200])
        if r.returncode == 0 and os.path.exists(path):
            return True
    cua("get_desktop_state", {"screenshot_out_file": path})
    return os.path.exists(path)


def window_shot(run: lc.Run, path: str) -> bool:
    got = run.app.call("debug.window_snapshot", {"kind": "main", "path": path}, timeout=60)
    say("window_snapshot", os.path.basename(path), json.dumps(got)[:200])
    return os.path.exists(path)


def open_menu(run: lc.Run, pane: str):
    got = run.app.call("debug.mouse", {"pane": pane, "action": "click", "button": "right"}, timeout=10)
    time.sleep(1.2)  # test harness: the menu's fade-in before the shot
    return got


def close_menu(run: lc.Run):
    run.app.call("debug.key", {"key": "escape"}, timeout=10)
    time.sleep(0.6)  # test harness: the menu's fade-out


def recap_records(acp_home: str, sid: str) -> int:
    """Recap records (`mux` `recap`, the only record with `awayMs`) in the files under acpmux's home naming `sid`."""
    count = 0
    for folder, _dirs, files in os.walk(acp_home):
        for name in files:
            path = os.path.join(folder, name)
            if sid not in path:
                continue
            try:
                with open(path, errors="replace") as f:
                    count += f.read().count('"awayMs"')
            except OSError:
                pass
    return count


def recap_shown(run: lc.Run, wait_s: float) -> list:
    end = time.monotonic() + wait_s
    elements: list = []
    while time.monotonic() < end:
        got = run.pane("query", selector=".cv-recap")
        elements = (got.get("result") or got).get("elements") if isinstance(got, dict) else None
        elements = elements if isinstance(elements, list) else []
        if elements:
            return elements
        time.sleep(0.5)
    return elements


def show(run: lc.Run, sid: str):
    got = run.pane("select_session", session=sid)
    say("select_session", sid, json.dumps(got)[:200])


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--app", required=True)
    ap.add_argument("--base-url", required=True)
    ap.add_argument("--claude", required=True)
    ap.add_argument("--model", default="claude-haiku-5-5")
    ap.add_argument("--ref", default="")
    ap.add_argument("--out", required=True)
    o = ap.parse_args()
    shots = os.path.join(o.out, "shots")
    os.makedirs(shots, exist_ok=True)
    acp_home = tempfile.mkdtemp(prefix="srr-acpmux-")
    acp_sock = os.path.join(tempfile.mkdtemp(prefix="srr-", dir="/tmp"), "acp.sock")
    route = {"ANTHROPIC_BASE_URL": o.base_url, "ANTHROPIC_API_KEY": lc.PLACEHOLDER_KEY, "DISABLE_AUTOUPDATER": "1"}
    extra = {**route, "ACPMUX_HOME": acp_home, "ACPMUX_SOCKET": acp_sock}
    pid, socket_path, scratch = bm.launch(o.app, {}, extra_env=extra, direct=True)
    home = os.path.join(scratch, "home")
    result: dict = {"ref": o.ref, "model": o.model, "away_s": AWAY_S}
    run = None
    try:
        os.makedirs(os.path.join(home, ".local", "bin"), exist_ok=True)
        os.symlink(os.path.abspath(o.claude), os.path.join(home, ".local", "bin", "claude"))
        env = {"HOME": home, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": os.path.join(scratch, "tmp") + "/",
               "USER": os.environ.get("USER", ""), "CLAUDE_CONFIG_DIR": os.path.join(home, ".claude"), **extra}
        run = lc.Run(o.app, socket_path, env)
        deadline = time.monotonic() + 60
        while not run.app.ping():
            if time.monotonic() > deadline:
                raise SystemExit("SRR FAIL rig: the app's control socket did not answer within 60 s")
            time.sleep(0.5)
        neutral = os.path.join(scratch, "neutral")
        os.makedirs(neutral, exist_ok=True)
        lc.restart_daemon(run)

        on_chat = chat_with_turns(run, neutral, o.model)
        check("chat B (recap default) has three finished turns", on_chat is not None, on_chat)
        off_chat = chat_with_turns(run, neutral, o.model) if on_chat else None
        check("chat A has three finished turns", off_chat is not None, off_chat)
        result.update(on_chat=on_chat, off_chat=off_chat)
        if not (on_chat and off_chat):
            return 1
        pane = pane_id(run)
        result["pane"] = pane
        say("right click:", json.dumps(open_menu(run, pane))[:200])
        check("menu shot with Session Recap checked", shoot_with_menu(run, pid, os.path.join(shots, "1-row-checked.png")))
        close_menu(run)
        ran = run.pane("menu_item", title="Session Recap")
        result["menu_item"] = ran
        rows = (ran.get("result") or ran).get("rows") if isinstance(ran, dict) else None
        check("the chat menu has a Session Recap row, and running it ran", isinstance(rows, list)
              and "Session Recap" in rows and (ran.get("result") or ran).get("ran") is True, rows)
        time.sleep(1.0)  # test harness: the option's round trip to acpmux before the menu reads it again
        say("right click:", json.dumps(open_menu(run, pane))[:200])
        check("menu shot with Session Recap unchecked", shoot_with_menu(run, pid, os.path.join(shots, "2-row-unchecked.png")))
        close_menu(run)
        result["chat_state_after_toggle"] = run.pane("chat_state")

        code, out, err = run.cmux("agent", "new-chat", "--cwd", neutral, "--model", o.model, "--focus", "--json", timeout=60)
        hidden_at = time.monotonic()
        say("hid both chats behind a new chat:", code, (out or err).strip()[:200])
        while True:
            waited = time.monotonic() - hidden_at
            on_n, off_n = recap_records(acp_home, on_chat), recap_records(acp_home, off_chat)
            if (waited >= AWAY_S + AWAY_MARGIN_S and on_n) or waited >= RECAP_BOUND_S:
                break
            time.sleep(15)
        result.update(hidden_s=round(time.monotonic() - hidden_at), on_records_before_return=on_n,
                      off_records_before_return=off_n)
        say(f"away {result['hidden_s']} s; recap records on={on_n} off={off_n}")

        show(run, on_chat)
        on_elements = recap_shown(run, 40)
        time.sleep(1.5)  # test harness: the recap's fade-in before the shot
        window_shot(run, os.path.join(shots, "3-recap-on.png"))
        check("chat B shows its recap on return", bool(on_elements), on_elements[:2])
        show(run, off_chat)
        time.sleep(3)  # test harness: give a recap that should not come the time one would take
        off_elements = recap_shown(run, 12)
        window_shot(run, os.path.join(shots, "4-recap-off.png"))
        check("chat A (Session Recap off) shows no recap on return", not off_elements
              and recap_records(acp_home, off_chat) == 0, off_elements[:2])
        result.update(on_recap=on_elements[:2], off_recap=off_elements[:2],
                      on_records=recap_records(acp_home, on_chat), off_records=recap_records(acp_home, off_chat))
    finally:
        if run is not None:
            run.acp("daemon", "stop", "--end-agents", timeout=120)
        bm.end_bundle(o.app)
        result["checks"] = checks
        result["shots"] = sorted(os.listdir(shots))
        with open(os.path.join(o.out, "result.json"), "w") as f:
            json.dump(result, f, indent=2, default=str)
        print("SESSION-RECAP-ROW-SHOTS " + json.dumps({k: result.get(k) for k in
              ("ref", "hidden_s", "on_records", "off_records", "shots")}), flush=True)
        shutil.rmtree(scratch, ignore_errors=True)
        shutil.rmtree(acp_home, ignore_errors=True)
        shutil.rmtree(os.path.dirname(acp_sock), ignore_errors=True)
    return 0 if checks and all(c["ok"] for c in checks) else 1


if __name__ == "__main__":
    sys.exit(main())
