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
import pwd
import re
import stat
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


# Verification-only (#74771): the Mac side of a workspace with no folder. Its chat starts in
# `<home>/Library/Application Support/cmux-next/agent-home/<workspace key>`, and acpmux trusts that
# folder only when it holds the regular file `.cmux-agent-home`.
AGENT_HOME_MARKER = ".cmux-agent-home"


def _agent_home_bases():
    homes = {os.path.expanduser("~"), pwd.getpwuid(os.getuid()).pw_dir}
    return sorted({os.path.join(h, "Library", "Application Support", "cmux-next", "agent-home") for h in homes if h})


def _agent_homes():
    found = set()
    for base in _agent_home_bases():
        try:
            found.update(os.path.join(base, name) for name in os.listdir(base))
        except OSError:
            pass
    return found


def _describe_agent_home(path):
    short = path.replace(pwd.getpwuid(os.getuid()).pw_dir, "~", 1)
    try:
        dmode = oct(os.lstat(path).st_mode & 0o777)
    except OSError as error:
        return f"{short}: gone ({error.strerror})"
    try:
        st = os.lstat(os.path.join(path, AGENT_HOME_MARKER))
        kind = "regular file" if stat.S_ISREG(st.st_mode) else ("symlink" if stat.S_ISLNK(st.st_mode) else "not a file")
        marker = f"{AGENT_HOME_MARKER} {kind}, mode {oct(st.st_mode & 0o777)}, {st.st_size} B"
    except FileNotFoundError:
        marker = f"{AGENT_HOME_MARKER} MISSING"
    except OSError as error:
        marker = f"{AGENT_HOME_MARKER} unreadable ({error.strerror})"
    return f"{short} (folder mode {dmode}): {marker}"


def _note_agent_homes(note, when, before):
    try:
        new = sorted(_agent_homes() - before)
        bases = ", ".join(b.replace(pwd.getpwuid(os.getuid()).pw_dir, "~", 1) for b in _agent_home_bases())
        if not new:
            note(f"- start-on-send (agent-home, {when}): no new agent-home folder under {bases}")
        for path in new:
            note(f"- start-on-send (agent-home, {when}): {_describe_agent_home(path)}")
    except Exception as error:  # noqa: BLE001  evidence only
        note(f"- start-on-send (agent-home, {when}): could not list ({type(error).__name__}: {error})")


def _note_start_lines(note, phone_log, since, redact):
    try:
        pick = re.compile(r"agent-start|not started|chat started|first message|trusted|untrusted")
        lines = [line for at, line in zip(list(phone_log.times), list(phone_log.lines)) if at >= since and pick.search(line)]
        for line in lines[:10]:
            note(f"- start-on-send (phone log): {redact(line.strip())[:240]}")
        if not lines:
            note("- start-on-send (phone log): no agent-start line since launch")
    except Exception as error:  # noqa: BLE001  evidence only
        note(f"- start-on-send (phone log): could not read ({type(error).__name__}: {error})")


def _daemon_tabs(rpc, bundle_id):
    """{tab id: content kind} of the Mac app's own daemon (`session.snapshot`), else None. The Mac's topology names a
    tab whose public id came after its first snapshot by `surface:N` for good (TabModel.id is fixed at creation), so
    the link id of a new agent tab is read from the daemon instead."""
    try:
        from cmux_next_pair_mac_order import Daemon, daemon_socket
        daemon = Daemon(daemon_socket(rpc, bundle_id.rsplit(".", 1)[-1]))
        result = daemon.op("session.snapshot") or {}
        snap = result.get("snapshot") if isinstance(result.get("snapshot"), dict) else result
        return {t["id"]: t.get("content_kind") for t in snap.get("tabs") or [] if isinstance(t, dict) and t.get("id")}
    except Exception:  # noqa: BLE001  evidence only: the caller notes "no daemon read"
        return None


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
    homes_before = _agent_homes()
    daemon_before = _daemon_tabs(rpc, bundle_id)
    rpc("action.run", {"action": "workspace.newAtBottom", "args": {}, "focus": True, "origin": "script"})
    opened = rpc("action.run", {"action": "palette.newAgentChat", "args": {}, "focus": True, "origin": "script"})
    found = _wait_for(lambda: next(((p, t) for p, t in _conversation_tabs(rpc("snapshot.get"))
                                    if t.get("id") not in before), None), 30)
    if not found:
        note(f"- start-on-send: no new agent tab on the Mac in 30 s ({redact(json.dumps(opened))[:200]}) -> FAIL")
        return False
    chat_pane, tab = found
    link_id = tab.get("id") if isinstance(tab.get("id"), str) and TAB_ID.fullmatch(tab["id"]) else None
    mac_id = tab.get("id")
    if not link_id and daemon_before is not None:
        def new_conversation_tab():
            now = _daemon_tabs(rpc, bundle_id) or {}
            fresh = [i for i, kind in now.items() if i not in daemon_before and TAB_ID.fullmatch(i)]
            # A reader without the conversation-tab capability sees an agent tab as `browser`; the new workspace's
            # own terminal tab is new too.
            conv = [i for i in fresh if now[i] == "conversation"]
            other = [i for i in fresh if now[i] != "terminal"]
            return conv[0] if len(conv) == 1 else other[0] if len(other) == 1 else None
        link_id = _wait_for(new_conversation_tab, 30)
    note(f"- start-on-send: the new tab is {mac_id!r} in the Mac's topology; link id "
         f"{link_id!r} ({'from the topology' if link_id == mac_id else 'from the daemon' if link_id else 'none'})"
         f"{'' if daemon_before is not None else '; no daemon read'}")
    at_open = chat(chat_pane.get("id"))
    note(f"- start-on-send: New Agent Chat on the Mac, nothing sent there (tab {'with a link id' if link_id else 'WITHOUT a link id'}, "
         f"session {at_open.get('sessionId')!r})")
    if not link_id:
        return False
    _note_agent_homes(note, "after New Agent Chat on the Mac, before the phone sends", homes_before)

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
        _note_agent_homes(note, "after the phone's first message", homes_before)
        _note_start_lines(note, phone_log, since, redact)
        try:
            st = chat(chat_pane.get("id"))
            note(f"- start-on-send: the Mac tab's chat state keys {sorted(st)[:20]}; cwd "
                 f"{redact(str(st.get('cwd') or st.get('folder') or '-')).replace(pwd.getpwuid(os.getuid()).pw_dir, '~', 1)}")
        except Exception as error:  # noqa: BLE001  evidence only
            note(f"- start-on-send: no chat state ({type(error).__name__})")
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
