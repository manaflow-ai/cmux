#!/usr/bin/env python3
"""Tagged-app check of where a chat opens in the docked Home (https://github.com/manaflow-ai/cmux/issues/27627).

Home makes a new transcript view each time the person picks a chat in its list (a Chief, a DM, a
channel), so the place has to come from the store. As in Messages:
- a chat opens at its newest message the first time;
- a chat left at its newest message opens at its newest message, with what came meanwhile;
- a chat left scrolled up opens on the rows the person was reading, where they were on screen,
  also when a message came meanwhile;
- a chat scrolled up and then back down opens at its newest message.

Two local channels with 60 messages each, through the real Home data path (`debug.home.api`), are
switched with `home.openConversation`, the action the sidebar's Chief item and Home's list run.
The place is read from the transcript's drawn rows (`debug.home.drive` `rows`, window points);
`scroll` moves it as a wheel does. Socket only, no system input. Run on a fleet GUI worker through
`nx-remote --needs gui --app-from-fleet cmux --tag <tag> --ref <sha> -- 'python3 scripts/cmux-next/home-open-placement.py'`
with an isolated HOME and Chief home under /tmp; it launches the app itself and ends with
quitEndSessions, endAgents and the tag's acpmux daemon shutdown. Reads NX_APP, NX_APP_TAG, NX_APP_STOP,
NX_ARTIFACTS. Without a GUI host, the same script runs against a downloaded fleet build in the background
(`NX_APP=<app> NX_APP_TAG=<tag> python3 scripts/cmux-next/home-open-placement.py`; the app is never activated).
"""
import json, os, shutil, socket, subprocess, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from bench_launch import socket_candidates  # noqa: E402

APP, TAG = os.environ["NX_APP"], os.environ["NX_APP_TAG"]
OUT, STOP = os.environ.get("NX_ARTIFACTS", "/tmp/home-open-placement"), os.environ.get("NX_APP_STOP", "")
SOCKETS = socket_candidates(TAG)
SOCK = SOCKETS[0]
ACPMUX = os.path.join(APP, "Contents/Resources/bin/acpmux")
os.makedirs(OUT, exist_ok=True)
SCRATCH = tempfile.mkdtemp(prefix="h27627-", dir="/tmp")
HOME, CHIEF = os.path.join(SCRATCH, "home"), os.path.join(SCRATCH, "chief")
COUNT = 60
failures = []


def rpc(method, params=None, timeout=35):
    try:
        c = socket.socket(socket.AF_UNIX); c.settimeout(timeout); c.connect(SOCK)
        c.sendall((json.dumps({"id": 1, "method": method, "params": params or {}}) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = c.recv(1 << 22)
            if not chunk:
                break
            buf += chunk
        c.close()
        reply = json.loads(buf)
        return reply.get("result", reply)
    except (OSError, ValueError) as error:
        return {"ok": False, "error": "socket: %s" % error}


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + ("" if ok else "  " + json.dumps(detail)[:1200]), flush=True)
    if not ok:
        failures.append(name)
    return ok


def poll(predicate, timeout=30):
    deadline = time.time() + timeout
    value = predicate()
    while not value and time.time() < deadline:
        time.sleep(0.25)  # test harness wait, not app code
        value = predicate()
    return value


def api(**params):
    return rpc("debug.home.api", params) or {}


def run(action, arguments=None):
    params = {"id": action, "focus": True}
    if arguments:
        params["arguments"] = arguments
    return rpc("action.run", params) or {}


def shot(name):
    rpc("debug.window_snapshot", {"kind": "main", "path": os.path.join(OUT, name + ".png")}, 60)


def dock():
    return (rpc("debug.home") or {}).get("dock") or {}


def require(name, ok, detail):
    if not ok:
        print("SETUP %s  %s" % (name, json.dumps(detail)[:1200]), flush=True)
        sys.exit(2)


def snapshot(conversation):
    return api(call="snapshot", conversation=conversation, tail=COUNT + 10)


def messages(conversation, count):
    def complete():
        records = snapshot(conversation).get("messages") or []
        if len(records) >= count and all(record.get("client_key") for record in records):
            return sorted(records, key=lambda record: record["seq"])

    records = poll(complete, 60)
    require("expected %d messages in %s" % (count, conversation), records, snapshot(conversation) if not records else {})
    return records


def rows(reply, message_keys):
    """Map each message's renderer key to its lowest visible bubble edge in window points."""
    out = {}
    # AppKit's Y axis starts at the bottom; the flipped host's origin is at the top.
    top = min(reply["hostY"], reply["windowHeight"])
    for row in reply.get("rows") or []:
        balloon = row["balloon"]
        y = balloon["y"]
        if y >= top or y + balloon["height"] <= 0:
            continue
        prefix, separator, _ = row.get("key", "").rpartition(":")
        if separator and prefix.startswith("part:"):
            message = prefix[len("part:"):]
            if message in message_keys:
                out[message] = min(out.get(message, float("inf")), y)
    return out


def settled_rows(conversation, records):
    """The rows once two reads half a second apart agree (the open's width measure has landed)."""
    message_keys = {record["client_key"] for record in records}
    last = None
    reply = {}

    def same():
        nonlocal last, reply
        reply = rpc("debug.home.drive", {"action": "rows"}) or {}
        now = rows(reply, message_keys) if reply.get("ok") is True else {}
        stable = bool(now) and now == last
        last = now
        if not stable:
            time.sleep(0.5)  # test harness: the next read, not app code
        return now if stable else None

    settled = poll(same, 20)
    selection = dock()
    require("expected visible rows for %s" % conversation,
            settled and selection.get("messages_shown") == conversation and selection.get("messages_visible"),
            {"selected": selection.get("messages_shown"), "rows": reply})
    return settled


def open_chat(conversation, records):
    reply = run("home.openConversation", {"conversation": conversation})
    require("open %s" % conversation, reply.get("ok") is not False and "error" not in reply, reply)
    newest_text = records[-1]["text"]

    def loaded():
        state = dock()
        return (state.get("messages_shown") == conversation and state.get("messages_visible")
                and newest_text in (state.get("transcript_tail") or []))

    ready = poll(loaded, 30)
    require("Home loaded fixture transcript %s" % conversation, ready, dock() if not ready else {})
    return settled_rows(conversation, records)


def send(conversation, text):
    reply = api(call="submit", op={"kind": "send", "conversation": conversation, "text": text})
    require("send to %s" % conversation, reply.get("ok") is True, reply)


def scroll(dy):
    reply = rpc("debug.home.drive", {"action": "scroll", "dy": dy}) or {}
    require("scroll Home transcript", reply.get("ok") is True, reply)


def same_place(before, after):
    """The rows both show sit where they were (within 2 pt); the largest move, and how many rows matched."""
    common = before.keys() & after.keys()
    worst = max((abs(before[k] - after[k]) for k in common), default=None)
    return bool(common) and not before.keys() - common and worst <= 2, {
        "matched": len(common), "expected": len(before), "worst_move": worst
    }


def body(i, letter):
    words = "the migration plan and the backfill both wait for the cutover next week".split()
    return "%s %02d: %s" % (letter, i, " ".join(words[: 3 + (i * 7) % len(words)] * (1 + i % 3)))


os.makedirs(os.path.join(CHIEF, "optchat"), exist_ok=True)
os.makedirs(HOME, exist_ok=True)
open(os.path.join(CHIEF, "optchat", "settings.json"), "w").write('{"backup": {"remote": false}}\n')
open(os.path.join(CHIEF, "migration.json"), "w").write('{"status": "test home: nothing to import"}\n')
# Channels are off by default. The product gate also hides all people messaging rows until the
# DEV-only tunable is on, so set both launch-time controls before Home builds its sidebar.
open(os.path.join(SCRATCH, "cmux.json"), "w").write('{"home": {"channelsEnabled": true}}\n')
tunables = os.path.join(SCRATCH, "debug-tunables.json")
json.dump({"version": 1, "values": {"home.peopleMessaging": True}}, open(tunables, "w"))
open(os.path.join(SCRATCH, "ghostty"), "w").write("")
env = {k: v for k, v in os.environ.items() if k in ("USER", "LOGNAME", "TMPDIR", "SHELL", "LANG")}
env.update({"HOME": HOME, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "CMUX_NEXT_NO_ACTIVATE": "1",
            "CMUX_NEXT_SOCKET_MODE": "automation", "CMUX_NEXT_TEST_WINDOW_SCREEN": "last", "CMUX_DEV_BACKEND_MODE": "local",
            "CMUX_NEXT_CONFIG_FILE": os.path.join(SCRATCH, "cmux.json"),
            "CMUX_NEXT_DEBUG_TUNABLES_FILE": tunables,
            "CMUX_NEXT_GHOSTTY_CONFIG": os.path.join(SCRATCH, "ghostty"),
            "CMUX_NEXT_TEST_WINDOW_FRAME": "40,40,1500,940", "CMUX_NEXT_ONBOARDING_COMPUTER_USE": "mock",
            "CMUX_NEXT_CHIEF_HOME": CHIEF, "ACPMUX_AGENT_LAUNCH": "deny"})
env.pop("CMUX_NEXT_CLASSIC_HOME", None)  # the default, docked Home
for path in SOCKETS:
    require("the app tag must have an unused socket", not os.path.exists(path), path)
app = subprocess.Popen([os.path.join(APP, "Contents/MacOS/cmux DEV")], env=env, cwd=OUT, stdin=subprocess.DEVNULL,
                       stdout=open(os.path.join(OUT, "app.log"), "a"), stderr=subprocess.STDOUT, start_new_session=True)
print("launched pid %d" % app.pid, flush=True)
try:
    def socket_ready():
        global SOCK
        for path in SOCKETS:
            if os.path.exists(path):
                SOCK = path
                return True
        return False

    if not poll(socket_ready, 240):
        print("no automation socket", flush=True)
        sys.exit(2)
    if not poll(lambda: (rpc("debug.windows") or {}).get("windows"), 30):
        print("automation socket has no windows", flush=True)
        sys.exit(2)
    run("home.show")
    ready = poll(lambda: (state := dock()).get("mode") == "messages" and
                 state.get("messages_visible") and state.get("channels_enabled"), 60)
    require("the docked Home Messages view is visible and Channels is enabled", ready, dock() if not ready else {})
    me = poll(lambda: api(call="inbox").get("me"), 180)
    require("the local owner answers inbox", me, api(call="inbox") if not me else {})
    stamp = str(int(time.time()))
    chats = {}
    seeded = {}
    for letter in ("A", "B"):
        # An empty list adds Chief and makes the channel subject to the multiple-Chiefs filter.
        created = api(call="submit", op={"kind": "create_group", "title": "scroll-%s-%s" % (letter, stamp), "participants": [me]})
        require("create channel %s" % letter, created.get("ok") is True and created.get("conversation"), created)
        chats[letter] = created["conversation"]
        for i in range(1, COUNT + 1):
            send(chats[letter], body(i, letter))
        seeded[letter] = messages(chats[letter], COUNT)
    listed = poll(lambda: set(chats.values()) <= {row["id"] for row in dock().get("messages_list", [])}, 60)
    require("the Messages list shows both created channels", listed, dock() if not listed else {})
    a, b = chats["A"], chats["B"]
    a_messages, b_messages = seeded["A"], seeded["B"]
    a_newest, b_newest = a_messages[-1]["client_key"], b_messages[-1]["client_key"]

    # 1. First open: the newest message.
    now = open_chat(a, a_messages)
    check("1. A, first open: its newest message shows", a_newest in now, now)
    shot("1-a-first-open")

    # 2. Scrolled up in A, then B, then A: the same rows where they were.
    scroll(-900)
    reading = settled_rows(a, a_messages)
    require("A scrolled away from its newest message", a_newest not in reading, reading)
    shot("2a-a-scrolled-up")
    now = open_chat(b, b_messages)
    check("2. B, first open: its newest message shows", b_newest in now, now)
    shot("2b-b-open")
    now = open_chat(a, a_messages)
    ok, detail = same_place(reading, now)
    check("2. A, reopened: the rows the person read, where they were", ok and a_newest not in now, dict(detail, rows=now))
    shot("2c-a-reopened")

    # 3. Still scrolled up; a message comes while B shows: A still opens at the reading place (Messages does).
    open_chat(b, b_messages)
    late = "A late: came while B showed"
    send(a, late)
    a_messages = messages(a, COUNT + 1)
    require("the late message is A's newest", a_messages[-1].get("text") == late, a_messages[-1])
    a_newest = a_messages[-1]["client_key"]
    now = open_chat(a, a_messages)
    ok, detail = same_place(reading, now)
    check("3. A, a new message meanwhile: still opens where the person was reading", ok and a_newest not in now, dict(detail, rows=now))
    shot("3-a-reopened-after-new")

    # 4. Back down to the newest, B, a new message in A, A: the newest message, the new one included.
    scroll(100000)
    now = settled_rows(a, a_messages)
    require("A scrolled back to its newest message", a_newest in now, now)
    open_chat(b, b_messages)
    newest = "A newest: came while B showed"
    send(a, newest)
    a_messages = messages(a, COUNT + 2)
    require("the new message is A's newest", a_messages[-1].get("text") == newest, a_messages[-1])
    now = open_chat(a, a_messages)
    check("4. A, left at the bottom: opens at its newest message, the one that came meanwhile",
          a_messages[-1]["client_key"] in now, now)
    shot("4-a-reopened-at-newest")

    # 5. B was left at its newest: it opens there.
    now = open_chat(b, b_messages)
    check("5. B, left at the bottom: opens at its newest message", b_newest in now, now)
    shot("5-b-reopened")
finally:
    rpc("action.run", {"id": "quitEndSessions"}, timeout=10)
    try:
        app.wait(timeout=60)
    except subprocess.TimeoutExpired:
        print("app pid %d did not quit within 60 s" % app.pid, flush=True)
    rpc("action.run", {"id": "endAgents"}, timeout=10)
    for acp in (os.path.join(CHIEF, "acpmux"), os.path.join(HOME, ".acpmux")):
        if os.path.isdir(acp):
            subprocess.run([ACPMUX, "daemon", "shutdown", "--end-agents"], env=dict(env, ACPMUX_HOME=acp), capture_output=True, timeout=30)
    if STOP:
        subprocess.run([STOP], capture_output=True, timeout=180)
    shutil.rmtree(SCRATCH, ignore_errors=True)

print("%d failed: %s" % (len(failures), failures) if failures else "all checks passed", flush=True)
sys.exit(1 if failures else 0)
