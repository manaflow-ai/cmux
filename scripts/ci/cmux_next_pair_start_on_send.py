"""pair-e2e's start-on-send leg: the phone's first message in an agent tab nobody sent in yet starts its chat on
the Mac, with nothing done on the Mac, and the agent replies (Aziz, 2026-12-04: "why does agent gui still not work
on my phone?"; his phone said "Update cmux on <Mac> to start this chat. Not sent." to a Mac with #73978). On with
the trailer `Pair-E2E-Start-On-Send: 1` on the commit under test (`cmux-ci run --class simulator --script
scripts/ci/cmux-next-ios-sim.sh --sign-in agent --arg pair-e2e --ref SHA`); the step script and the controller's
pair-e2e words are reviewed-only, as for `Pair-E2E-Screens`.

1. The Mac opens a new workspace and New Agent Chat in it, and sends nothing: the tab is unbound.
2. The phone launches into that tab (`CMUX_MOBILE_OPEN_URL=cmux://tab/<id>`, as a tapped link opens it), and once
   its live data is in, the app opens `cmux-dev://chat-send?text=...` itself (DEBUG, `CMUX_MOBILE_THEN_OPEN_URL`),
   which types the message into the chat's composer and sends it, as a person does.
3. Judged from the phone's own `agent-start` log: the start began, and the daemon bound a session ("chat started"),
   never "not started" (the old "Update cmux" give-back). Then the Mac's pane for that tab shows the agent's reply.
4. The phone's screen is recorded throughout (start-on-send.mp4) and captured with the reply, in light and dark
   (screens/start-on-send-*.png), with the Mac's window beside it.
"""
import json
import os
import re
import subprocess
import time
import urllib.parse

PROMPT = "Reply with the single word ready."
SENT = re.compile(r"first message: starting the chat on the Mac")
BOUND = re.compile(r"chat started, (\d+) message")
BACK = re.compile(r"not started(?::|,) ")
LIVE = re.compile(r"live data on")
TAB_ID = re.compile(r"^tab_[0-9a-f]{32}$")
SETUP_DONE = ["-cmuxMobile.setupComplete", "YES"]
SEND_AFTER_S = 40  # the app opens the send link this long after launch (CMUX_MOBILE_THEN_OPEN_URL)


def _wait_for(fn, seconds, every=1.0):
    deadline = time.monotonic() + seconds
    while True:
        value = fn()
        if value or time.monotonic() > deadline:
            return value
        time.sleep(every)


def _conversation_tabs(snap):
    top = snap.get("topology") or snap
    for ws in top.get("workspaces") or []:
        for screen in ws.get("screens") or [{"panes": ws.get("panes") or []}]:
            for p in screen.get("panes") or []:
                for t in p.get("tabs") or []:
                    if t.get("kind") == "conversation":
                        yield p, t


def _new_agent_tab(snapshot, before, seconds=30, every=1.0):
    """The new conversation tab once it has the daemon's `tab_` id, and the last new tab id seen: ((pane, tab), id).

    New Agent Chat first shows the app's stand-in under a provisional `pending_tab_<uuid>` id (ProvisionalTab)
    until the daemon's tab takes its place. Taking the first new tab raced that: run 21 of #74771 read the stand-in
    and stopped with no link id. The id seen names what was there when none came."""
    seen = []

    def ready():
        fresh = [(p, t) for p, t in _conversation_tabs(snapshot()) if t.get("id") not in before]
        if fresh:
            seen[:] = [fresh[-1][1].get("id")]
        return next(((p, t) for p, t in fresh if isinstance(t.get("id"), str) and TAB_ID.fullmatch(t["id"])), None)

    found = _wait_for(ready, seconds, every)
    return found, (seen[0] if seen else None)


def start_on_send_leg(*, simctl, udid, bundle_id, phone_env, phone_log, rpc, out, screens, phone_shot, mac_shot,
                      redact, note):
    """Passes when the phone's first message started the unbound tab's chat (no give-back) and the agent replied."""
    def pane(action, **params):
        r = rpc("debug.agent_pane", dict({k: v for k, v in params.items() if v is not None}, action=action), timeout=40)
        if isinstance(r, dict) and isinstance(r.get("result"), str):
            try:
                r = dict(r, result=json.loads(r["result"]))
            except ValueError:
                pass
        return r

    def chat(pane_id):
        r = pane("chat_state", pane=pane_id)
        st = r.get("result") if isinstance(r, dict) and isinstance(r.get("result"), dict) else r
        return st if isinstance(st, dict) else {}

    before = {t.get("id") for _, t in _conversation_tabs(rpc("snapshot.get"))}
    rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})
    opened = rpc("action.run", {"action": "palette.newAgentChat", "args": {}, "focus": True, "origin": "script"})
    found, seen = _new_agent_tab(lambda: rpc("snapshot.get"), before)
    if not found:
        note(f"- start-on-send: no new agent tab with a link id on the Mac in 30 s (last new tab id {seen!r}; "
             f"{redact(json.dumps(opened))[:200]}) -> FAIL")
        return False
    chat_pane, tab = found
    link_id = tab["id"]
    at_open = chat(chat_pane.get("id"))
    note(f"- start-on-send: New Agent Chat on the Mac, nothing sent there (tab with a link id, "
         f"session {at_open.get('sessionId')!r})")

    video = os.path.join(out, "start-on-send.mp4")
    rec = subprocess.Popen(simctl + ["io", udid, "recordVideo", "--codec", "h264", "--force", video],
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)  # the recorder's first frame; it has no ready signal
    ok = False
    try:
        subprocess.run(simctl + ["ui", udid, "appearance", "light"], capture_output=True)
        subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
        time.sleep(2)
        since = time.monotonic()
        # The app opens the send link itself, SEND_AFTER_S after launch: `simctl openurl` of a custom scheme on a
        # running app stops at the system's "Open in cmux?" alert (2026-12-04 run), which nothing here answers.
        url = "cmux-dev://chat-send?text=" + urllib.parse.quote(PROMPT, safe="")
        env = dict(phone_env, SIMCTL_CHILD_CMUX_MOBILE_OPEN_URL=f"cmux://tab/{link_id}",
                   SIMCTL_CHILD_CMUX_MOBILE_THEN_OPEN_URL=url, SIMCTL_CHILD_CMUX_MOBILE_THEN_AFTER_S=str(SEND_AFTER_S))
        subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=env, capture_output=True, timeout=60)
        # RIG-ONLY: the phone reads the tab link once, against the list it kept; a list from before the tab
        # existed answers "names nothing" (run 17). Relaunch once: that launch's list has the tab.
        if phone_log.wait_at(re.compile(r"cmux link \(tab\) names nothing"), 10, since=since):
            note("- start-on-send: the phone's kept list had no such tab yet; relaunched once (rig-only retry)")
            subprocess.run(simctl + ["terminate", udid, bundle_id], capture_output=True, timeout=60)
            time.sleep(2)
            since = time.monotonic()
            subprocess.run(simctl + ["launch", udid, bundle_id] + SETUP_DONE, env=env, capture_output=True, timeout=60)
        live = phone_log.wait_at(LIVE, SEND_AFTER_S - 6, since=since)
        time.sleep(4)  # the chat opens on the Mac's tree: an unbound tab's first-message source
        note(f"- start-on-send: phone {'live' if live else f'NOT live in {SEND_AFTER_S - 6} s'}, the tab's chat open "
             f"before Send: {phone_shot('start-on-send-1-open')}")
        sent_at = since
        sent = phone_log.wait_at(SENT, SEND_AFTER_S + 40, since=since)
        time.sleep(1.5)
        note(f"- start-on-send: Send {'took the message' if sent else f'NOT seen in {SEND_AFTER_S + 40} s'}: "
             f"{phone_shot('start-on-send-2-sent')}")
        bound = phone_log.wait_at(BOUND, 120, since=sent_at) if sent else None
        back = phone_log.wait_at(BACK, 0, since=sent_at)
        took = f"{bound[0] - sent[0]:.1f} s after Send" if bound and sent else ("none in 120 s" if not bound else "no Send seen")
        note(f"- start-on-send: the Mac started the chat ({took}); "
             f"{'a give-back (the message came back: FAIL)' if back else 'no give-back'}")
        bound_session = None
        if bound:
            bound_session = _wait_for(lambda: chat(chat_pane.get("id")).get("sessionId"), 60)
        rest = _wait_for(lambda: (lambda st: st if (st.get("lastAssistant") or {}).get("text")
                                  and not st.get("isWorking") and not (st.get("lastAssistant") or {}).get("streaming")
                                  else None)(chat(chat_pane.get("id"))), 180, every=1) if bound else None
        reply = ((rest or {}).get("lastAssistant") or {}).get("text", "")
        note(f"- start-on-send: the Mac's tab bound to {'a session' if bound_session else 'NO session'}; agent reply "
             f"{repr(reply[:60]) if rest else 'NOT at rest in 180 s'}")
        time.sleep(4)  # the phone's chat shows the reply
        note(f"- start-on-send: the phone with the reply, light {phone_shot('start-on-send-3-reply-light')}")
        subprocess.run(simctl + ["ui", udid, "appearance", "dark"], capture_output=True)
        time.sleep(3)
        note(f"- start-on-send: the phone with the reply, dark {phone_shot('start-on-send-4-reply-dark')}")
        subprocess.run(simctl + ["ui", udid, "appearance", "light"], capture_output=True)
        try:
            note(f"- start-on-send: the Mac {mac_shot(os.path.join(screens, 'start-on-send-mac.png'))}")
        except Exception as error:  # noqa: BLE001  evidence only
            note(f"- start-on-send: no Mac window capture ({type(error).__name__}: {redact(str(error))[:160]})")
        ok = bool(sent and bound and not back and rest)
    finally:
        rec.send_signal(2)  # SIGINT ends the file cleanly
        try:
            rec.wait(30)
        except subprocess.TimeoutExpired:
            rec.kill()
    note(f"- start-on-send: {'PASS' if ok else 'FAIL'}; video start-on-send.mp4")
    return ok
