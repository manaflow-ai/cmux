#!/usr/bin/env python3
"""Drive a NIGHTLY side copy's own `cmux` CLI through every chat-move direction and time each one.

Leo, 2026-11-25 (ask-af0e3bf355): "cli stuff/agents being able to toggle to and from and whatever
autocloud and such".

chat-move-nightly-readback.sh makes the copy, signs it in and launches it; this starts one chat on the copy
(`cmux chat --on here --cwd FOLDER`), then moves it L->C and C->L with Cloud v2's own command line beside `cmux`,
`cmux-cloud-v2-bridge move --session SESSION --on cloud|local --json` (#75040). Cloud v1's `cmux chat move` and the app
verbs `cmux move --to cloud|here` routes through went with #76577. A move is timed from the command to the point where
a move to the place asked answers `already`. Then the chat's own agent is asked to run the same move from its shell
(the agent half), read back the same way.

Prints CMV PASS/FAIL lines and `CHAT_MOVE_READBACK {json}`; exit 0 all passed, 1 a product failure, 3 rig.

Cloud model routing is part of the rig. A `team-unreachable` response means the Codex chat cannot reach any
team route on this runner, so the move has no product result and must be reported as exit 3.
"""
from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import shlex
import socket
import subprocess
import sys
import time
from pathlib import Path

# `cmux chat move` and its AutoCloud place ("auto") went with Cloud v1 (#76577); a chat moves with Cloud v2's
# `cmux-cloud-v2-bridge move --session SID --on cloud|local` (cloud-ts/apps/cmux-bridge/src/moves.ts place).
DIRECTIONS = [("local", "cloud"), ("cloud", "local")]
ARROW = {"local": "L", "cloud": "C", "auto": "A"}
LAND_DEADLINE_S = 600


class Rig(Exception):
    pass


class NoChat(Exception):
    """`cmux chat` started nothing on the copy; app_health says whose failure it is."""


# The step's own acpmux names (a runner's ACPMUX_HOME under _work/_temp) are never the copy's: with them the CLI
# asked a daemon the copy never started. Run 46212427562 (a display Mac): "cannot start the chat: no acpmux
# daemon at /tmp/acpmux-501/<hash>.sock".
FOREIGN_KEYS = ("CMUX_CI_SIGNIN_FILE", "ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_SESSION_ID")


# A side copy's bundle id: side-instance.sh's <original>.side-NAME-<hash> (`cmux app try` makes one too).
SIDE_BUNDLE = re.compile(r"\.side[-.]")


def refuse_own_app(app: Path, info: dict) -> None:
    """Refuse to drive an app that is not a side copy: the person's own cmux.

    2026-12-05: a copy of cloud-move-latency.py run with --app "/Applications/cmux NIGHTLY.app" made its chats and
    Cloud machines (move-latency-*) in Leo's own app and account, and each Bring Back that failed raised a toast in
    his window ("Couldn't copy the folder back from move-latency-15055: ..."). Leo: "what on earth is happening here".
    A measurement's chats, machines and failures stay in its own copy (side-instance.sh make, or `cmux app try`).
    """
    bundle = str(info.get("CFBundleIdentifier") or "")
    if not SIDE_BUNDLE.search(bundle):
        raise Rig(f"{app} (bundle id {bundle or 'none'}) is not a side copy: a measurement never drives the person's "
                  "own cmux. Make one with scripts/cmux-next/side-instance.sh make NAME --from APP, or `cmux app try`")


def cli_of(app: Path, control_socket: str = "") -> tuple[str, dict]:
    """The copy's bundled `cmux` and the environment a terminal inside the copy would give it.

    CMUX_SOCKET_PATH is the copy's control socket (side-instance.sh's CMUX_NEXT_SOCKET_PATH, which the CLI does not
    read): through it `cmux chat` asks the copy's app which acpmux its chats use (`agent.acpmux`) instead of
    deriving one where the copy's daemon may not listen.
    """
    cli = app / "Contents" / "Resources" / "bin" / "cmux"
    if not cli.is_file():
        raise Rig(f"no bundled CLI at {cli}")
    with open(app / "Contents" / "Info.plist", "rb") as handle:
        info = plistlib.load(handle)
    refuse_own_app(app, info)
    env = {k: v for k, v in os.environ.items() if k not in FOREIGN_KEYS}
    lsenv = {k: str(v) for k, v in (info.get("LSEnvironment") or {}).items()}
    env.update({k: v for k, v in lsenv.items() if k not in FOREIGN_KEYS})
    env["CMUX_BUNDLE_ID"] = info["CFBundleIdentifier"]
    socket = control_socket or lsenv.get("CMUX_NEXT_SOCKET_PATH", "")
    if socket:
        env["CMUX_SOCKET_PATH"] = socket
    return str(cli), env


def app_health(cli: str, env: dict, out: Path) -> tuple[bool, str]:
    """`cmux app health --json` of the copy: whether its app answered, and what it says about its acpmux."""
    code, answer, text = call(cli, env, ["app", "health", "--json"], timeout=90)
    (out / "app-health.json").write_text(text + "\n")
    body = payload(answer)
    checks = body.get("checks") if isinstance(body.get("checks"), list) else []
    failed = [f"{c.get('name')}: {c.get('reason')} {str(c.get('detail') or '')[:200]}".strip()
              for c in checks if isinstance(c, dict) and not c.get("ok")]
    answered = code != 3 and bool(checks)
    return answered, ("; ".join(failed) or f"exit {code}") if answered else f"no app answered (exit {code}): {text[-300:]}"


def call(cli: str, env: dict, words: list, timeout: float = 660) -> tuple[int, dict, str]:
    try:
        done = subprocess.run([cli, *words], env=env, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, {}, f"timed out after {timeout:.0f}s"
    text = done.stdout.strip()
    try:
        value = json.loads(text) if text else {}
    except ValueError:
        value = {}
    return done.returncode, value if isinstance(value, dict) else {"value": value}, (text or done.stderr.strip())[-2000:]


def error_of(answer: dict, text: str = "") -> dict:
    """The error a failed `--json` CLI step answered, with its code, message and details, or {}.

    The CLI's one `--json` error shape (wire.rs json_error_envelope, docs/cli-conventions) is the flat
    `{"code", "message", "details", "retryable"}`, written to stderr, so `call` finds stdout empty and its `answer` is
    {}; `text` then holds stderr, whose last JSON line is that envelope. An app verb's `{"error": {...}}` is read too.
    A reader that looks only at `answer["error"]` records every start failure as code None and message ''.
    """
    def shaped(value) -> dict:
        if not isinstance(value, dict):
            return {}
        if isinstance(value.get("error"), dict):
            return shaped(value["error"])
        return value if value.get("code") or value.get("message") else {}

    found = shaped(answer)
    if not found:
        for line in reversed((text or "").splitlines()):
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                found = shaped(json.loads(line))
            except ValueError:
                continue
            if found:
                break
    if not found:
        return {}
    details = found.get("details") if isinstance(found.get("details"), dict) else {}
    return {"code": found.get("code"), "message": str(found.get("message") or ""), "details": details,
            "retryable": found.get("retryable")}


def payload(answer: dict) -> dict:
    """The answer itself, under a `result`/`data` envelope or not."""
    for key in ("result", "data"):
        if isinstance(answer.get(key), dict) and ("status" in answer[key] or "chat" in answer[key]
                                                  or "session_id" in answer[key]):
            return answer[key]
    return answer


CHAT_NAME = "chat-move-readback"
FIRST_START_TIMEOUT_S = 240  # a slow create gets its own number instead of a retry that finds the name taken
START_DEADLINE_S = 300


def session_named(cli: str, env: dict, name: str, out: Path) -> str:
    """The id of the copy's session called NAME, from its own `cmux agent list --json` (rows carry name)."""
    code, answer, text = call(cli, env, ["agent", "list", "--limit", "500", "--json"], timeout=60)
    (out / "start-lookup.json").write_text(text + "\n")
    rows = []
    for key in ("agents", "sessions", "items", "value", "result", "data"):
        if isinstance(answer.get(key), list):
            rows = answer[key]
            break
    for row in rows:
        if isinstance(row, dict) and name in (row.get("name"), row.get("title")):
            sid = row.get("session_id") or row.get("sessionId") or row.get("id")
            if sid:
                return str(sid)
    return ""


def attempt_line(receipt: dict) -> str:
    """Each start attempt's time and exit, the first on its own so a slow create shows as its number."""
    tries = receipt.get("start_attempts") or []
    return ", ".join(f"attempt {a['attempt']} {a['ms']} ms exit {a['exit']}" for a in tries) or "no attempt"


# The refusal acpmux gives a CLI start only the person may make (hub/start_gate.rs mode_person_required).
PERSON_ONLY = "so only the person starts a session in it"
# Harnesses whose chat is not one on this Mac: Cloud v2's own bridge harness (acpmux config/discover.rs CLOUD_V2_PROFILE).
# Run 48209129703 (NIGHTLY 4820401909701, a runner user with no Claude Code or Codex) started its `--on here` chat on
# cloud-v2, the daemon's only usable default (default_harness.rs), so every move to Cloud answered "this chat is already
# a Cloud chat" (cmux-bridge acpmux.ts) and read as a product red. A Cloud v2 move needs a chat of an agent the bridge
# runs (claude, codex, gemini, opencode, pi, cursor: acpmux.ts FAMILY_AGENT); a start on Cloud's own harness is the
# rig's (exit 3), named so.
CLOUD_HARNESSES = frozenset({"cloud-v2"})


def start_chat(cli: str, env: dict, folder: str, out: Path, receipt: dict, harness: str = "") -> str:
    """Start the journey's chat here. Every attempt is saved (start-N.json) and timed (receipt start_attempts)."""
    # No --mode: a CLI start that names a mode which does not ask is the person's alone (acpmux hub/start_gate.rs),
    # so NIGHTLY 4702213182301 refused `--mode bypassPermissions` on all 97 tries (run 47037385976). With no mode
    # asked the chat starts in the person's default, full access (hub/start_mode.rs), the level the shell step needs.
    words = ["chat", "--on", "here", "--cwd", folder, "--name", CHAT_NAME, "--json",
             "--prompt", "Reply with exactly: ready."]
    if harness:
        # The agent the .sh installed for the copy (codex on the model stub): Cloud v2 moves only a chat of an agent
        # family it runs, never Chief (run 48209129703 and later: "CMV FAIL L->C: Cloud v2 does not run chief").
        words += ["--harness", harness]
    deadline = time.monotonic() + START_DEADLINE_S
    attempts = receipt.setdefault("start_attempts", [])
    last = first_text = ""
    n = 0
    while time.monotonic() < deadline:
        n += 1
        limit = FIRST_START_TIMEOUT_S if n == 1 else max(30.0, min(120.0, deadline - time.monotonic()))
        t0 = time.monotonic()
        code, answer, text = call(cli, env, words, timeout=limit)
        took = round((time.monotonic() - t0) * 1000)
        (out / f"start-{n}.json").write_text(f"exit {code}\n{text}\n")
        (out / "start.json").write_text(text + "\n")
        attempts.append({"attempt": n, "exit": code, "ms": took, "timeout_s": round(limit)})
        body = payload(answer)
        # `chat new --json` names its chat `result.chat` (cli/agents/chat_control.rs, action chat.new); run
        # 46231548372 started a chat on all 53 tries and read none of them, looking only for session_id/id.
        sid = body.get("chat") or body.get("session_id") or body.get("sessionId") or body.get("id")
        if code == 0 and sid:
            if body.get("harness"):
                receipt["start_harness"] = str(body["harness"])
            return str(sid)
        if code == 0 and answer.get("action") == "chat.new":
            # A chat started and its answer names no id: another try only starts another chat.
            raise NoChat(f"chat.new answered with no chat id: {text[-500:]}")
        if PERSON_ONLY in text:
            # Only the person may start it: another try is refused the same way (run 47037385976, 97 tries, 10 min).
            raise NoChat(f"the copy refused the start as the person's alone: {text[-500:]}")
        if "is taken" in text:
            # An earlier attempt timed out on our side while the copy went on to make the chat.
            sid = session_named(cli, env, CHAT_NAME, out)
            if sid:
                first = attempts[0]
                print(f"CMV start: attempt 1 timed out after {first['ms'] / 1000:.0f}s but created {sid}")
                return sid
        if "no harnesses configured" in text and "--harness" not in words:
            # A runner Mac with no Claude Code or Codex has no default harness (default_harness.rs: Chief is never
            # one), and the .sh could not install codex for the copy. A Chief chat cannot move to Cloud v2
            # (cmux-bridge acpmux.ts: "Cloud v2 does not run chief"), so this is the rig's, named so.
            raise Rig("the copy has no agent harness (codex install or profile refused, see harness-install-codex.log"
                      " and codex-profile.log); a Chief chat cannot move to Cloud v2")
        if "or start without --mode" in text and "--mode" in words:
            # The app lets only the person start a session in a mode that acts without asking (run 47229558704,
            # 96 tries refused): start in the person's own start mode instead.
            i = words.index("--mode")
            del words[i:i + 2]
            print("CMV start: the copy refuses an agent-started bypassPermissions session; starting without --mode")
        first_text = first_text or text
        last = text if n == 1 else f"try 1: {first_text[-280:]} | try {n}: {text[-280:]}"
        time.sleep(3)  # the copy's daemon may still be starting
    diagnose(cli, env, out)
    raise NoChat(last[-600:])


# The names whose values decide which acpmux socket the CLI and the copy reach (never a token's value).
SOCKET_ENV = ("HOME", "TMPDIR", "ACPMUX_HOME", "ACPMUX_SOCKET", "ACPMUX_BIN", "CMUX_BUNDLE_ID", "CMUX_TAG",
              "CMUX_NEXT_SOCKET_PATH", "CMUX_SOCKET_PATH", "CMUX_AGENTS_DISABLED", "ACPMUX_AGENT_LAUNCH")


def diagnose(cli: str, env: dict, out: Path) -> None:
    """Why no chat started: the socket each side names, what listens, and the copy's own words (diagnose.txt)."""
    lines = ["# CLI env (socket-deciding names)"]
    lines += [f"{k}={env[k]!r}" for k in SOCKET_ENV if k in env]
    lines += [f"inherited {k} (not in LSEnvironment)" for k in sorted(os.environ) if k.startswith("ACPMUX_")]
    for words in (["app", "health", "--json"], ["acp", "--json", "daemon", "status"]):
        code, _, text = call(cli, env, words, timeout=60)
        lines += [f"# cmux {' '.join(words)} -> exit {code}", text[-3000:]]
    uid = os.getuid()
    for folder in (Path(f"/tmp/acpmux-{uid}"), Path.home() / ".acpmux" / "builds"):
        try:
            lines += [f"# ls {folder}"] + sorted(p.name for p in folder.iterdir())
        except OSError as error:
            lines += [f"# ls {folder}: {error}"]
    ps = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True, text=True).stdout
    lines += ["# acpmux processes"] + [l for l in ps.splitlines() if "acpmux" in l or "acp daemon" in l]
    for log in sorted((Path.home() / ".acpmux" / "builds").glob("*side-chatmove*/daemon.log")):
        lines += [f"# tail {log}"] + log.read_text(errors="replace").splitlines()[-60:]
    (out / "diagnose.txt").write_text("\n".join(lines) + "\n")
    print("CMV diagnose: " + " | ".join(l for l in lines if l.startswith("# cmux") or "=" in l)[:1500])


# `cmux move --to cloud|here` still asks the app's Cloud v1 verbs (cloud move, cloud bring-back, cloudListMachines),
# which #76577 removed: the NIGHTLY answers "cloudListMachines unavailable", and `cmux move` reads that as
# cloud.list_unread (run 48075780198, 23 reads in 45 s). Cloud v2's command line moves a chat of the app's acpmux
# (as cloud-chat-proof.py drives it since #76759), signed in as the app is, never with this runner's logins.
BRIDGE: dict = {}
BRIDGE_DROP = ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "OPENAI_API_KEY",
               "CMUX_CLOUD_V2_CREDENTIALS_COMMAND", "CMUX_CLOUD_V2_TOKEN", "CMUX_CLOUD_V2_URL")
# The names an agent's shell needs to run the same move (no secret: the token comes from the token command).
BRIDGE_AGENT_KEYS = ("CMUX_CLOUD_V2_URL", "CMUX_CLOUD_V2_TOKEN_COMMAND", "CMUX_CLOUD_V2_GITHUB_LOGIN",
                     "CMUX_CLOUD_V2_GIT_IDENTITY", "ACPMUX_HOME", "ACPMUX_SOCKET")
# The bridge's refusal of --on local for a chat it never moved: the chat is here.
NEVER_MOVED = "has not been in Cloud"


def app_acpmux(env: dict) -> dict:
    """Ask the copy which daemon its chats use; a job's HOME is not the app's home."""
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(30)
            conn.connect(env["CMUX_SOCKET_PATH"])
            conn.sendall(b'{"id":1,"method":"agent.acpmux","params":{}}\n')
            with conn.makefile("rb") as stream:
                answer = json.loads(stream.readline(65536))
        found = answer.get("result") if isinstance(answer, dict) and answer.get("ok") else None
        if not isinstance(found, dict) or not all(isinstance(found.get(k), str) and found[k]
                                                 for k in ("home", "socket_path")):
            raise ValueError("the copy did not name its daemon home and socket")
        return found
    except (OSError, ValueError, KeyError) as error:
        raise Rig(f"cannot locate the copy's agent daemon: {error}") from None


def bridge_of(cli: str, env: dict) -> tuple[str, dict]:
    """The copy's `cmux-cloud-v2-bridge` and its env: Cloud v2 at `<api origin>/v1/cloud/v2` (the address the app gives
    its own bridge), the token from the copy's `cmux --json auth token`, and the copy's acpmux socket
    (the home and socket reported by the copy's `agent.acpmux`)."""
    path = Path(cli).parent / "cmux-cloud-v2-bridge"
    if not path.is_file():
        raise Rig(f"no Cloud v2 command line at {path}")
    code, answer, text = call(cli, env, ["--json", "auth", "token"], timeout=60)
    origin = str(payload(answer).get("api_origin") or "")
    if code != 0 or not origin:  # never print `text`: it holds the access token
        raise Rig(f"no api_origin from the copy's `cmux --json auth token` (exit {code}, "
                  f"{error_of(answer, text).get('code') or 'no error code'})")
    daemon = app_acpmux(env)
    benv = {k: v for k, v in env.items() if k not in BRIDGE_DROP}
    benv.update({"CMUX_CLOUD_V2_URL": origin.rstrip("/") + "/v1/cloud/v2",
                 "CMUX_CLOUD_V2_TOKEN_COMMAND": json.dumps([cli, "--json", "auth", "token"]),
                 "CMUX_CLOUD_V2_GITHUB_LOGIN": "off", "CMUX_CLOUD_V2_GIT_IDENTITY": "off",
                 "ACPMUX_HOME": daemon["home"], "ACPMUX_SOCKET": daemon["socket_path"]})
    return str(path), benv


def bridge_move(sid: str, to: str, timeout: float = 660) -> tuple[int, dict, str]:
    """`move --session SID --on cloud|local --json`: {"status": "moved"|"already", "place", ...}, or {"error": {...}}."""
    return call(BRIDGE["path"], BRIDGE["env"], ["move", "--session", sid, "--on", to, "--json"], timeout=timeout)


def bridge_command(sid: str, to: str) -> str:
    """The same move as one shell line, for the chat's own agent."""
    names = " ".join(f"{k}={shlex.quote(BRIDGE['env'][k])}" for k in BRIDGE_AGENT_KEYS if k in BRIDGE["env"])
    return f"env {names} {shlex.quote(BRIDGE['path'])} move --session {sid} --on {to} --json"


def read_place(cli: str, env: dict, sid: str, place: str) -> tuple[str, dict]:
    """`already` with from == place is the chat reading that place (the old `chat move` read's shape): the bridge's
    move to where the chat already is answers `already`; a chat it never moved reads local. A move it makes instead
    answers `moved`, as the old read did."""
    code, answer, text = bridge_move(sid, place)
    status = answer.get("status") if code == 0 else None
    if status == "already":
        return "already", {"from": answer.get("place") or place}
    if status == "moved":
        return "moved", {"from": "cloud" if place == "local" else "local", "to": answer.get("place") or place}
    if place == "local" and NEVER_MOVED in text:
        return "already", {"from": "local"}
    return f"exit {code}: {text[-300:]}", {}


SIGNIN_WAIT_S = 60
RETRYABLE_READ_S = 45


def wait_signed_in(out: Path) -> tuple[bool, str]:
    """Wait until the copy has traded the step's refresh token for an access token.

    cloud-mvp-nightly-readback.py prepare writes only the refresh token; the launched app trades it. Until it
    does, acpmux's `cmux --json auth token` fails and the daemon holds "cmux is not signed in" for 20 s
    (auto_session/laptop/sign_in.rs REFUSED_FOR), so a move asked at once answers auto.unreachable: run
    46320921323 asked 355 ms after the start. cloud-mvp-nightly-readback.py waits the same 60 s.
    """
    path_file = out / "token-store-path"
    if not path_file.is_file():
        return False, "no token-store-path from prepare"
    store = Path(path_file.read_text().strip())
    deadline = time.monotonic() + SIGNIN_WAIT_S
    while True:
        try:
            if "accessToken" in json.loads(store.read_text() or "{}"):
                return True, "the copy holds an access token"
        except (OSError, ValueError):
            pass
        if time.monotonic() >= deadline:
            return False, f"no access token in the copy's token store after {SIGNIN_WAIT_S} s"
        time.sleep(1.0)


def read_place_settled(cli: str, env: dict, sid: str, place: str) -> tuple[str, dict, int]:
    """read_place, asked again while the answer is a retryable refusal (the sign-in hold) or `cloud.list_unread`
    (an app just launched has not loaded its Cloud machines; the CLI says to run it again: run 48056119731), up to
    45 s."""
    deadline, tries = time.monotonic() + RETRYABLE_READ_S, 0
    while True:
        tries += 1
        status, read = read_place(cli, env, sid, place)
        flat = status.replace(" ", "").replace('\\"', '"')
        if status == "already" or ('"retryable":true' not in flat and "cloud.list_unread" not in flat):
            return status, read, tries
        if time.monotonic() >= deadline:
            return status, read, tries
        time.sleep(2.0)


def move(cli: str, env: dict, sid: str, frm: str, to: str, out: Path, n: int, agent: bool = False) -> dict:
    t0 = time.monotonic()
    if agent:
        code, answer, text = agent_move(cli, env, sid, to, out)
    else:
        code, answer, text = bridge_move(sid, to)
    answered_ms = round((time.monotonic() - t0) * 1000)
    body = moved_body(payload(answer), code, frm, to)
    (out / f"move-{n}-{frm}-{to}.json").write_text(text + "\n")
    step = {"from": frm, "to": to, "by": "agent" if agent else "person", "answered_ms": answered_ms,
            "status": body.get("status"), "answer_from": body.get("from"), "answer_to": body.get("to"),
            "row": body.get("autoSession"), "exit": code}
    if code != 0 or body.get("status") not in ("moved", "moving", "already"):
        step.update(ok=False, why=(body.get("why") or text)[-600:])
        if reason := rig_move_reason(body, text):
            step["rig"] = reason
        return step
    polls, status, read = 0, "", {}
    while time.monotonic() - t0 < LAND_DEADLINE_S:
        status, read = read_place(cli, env, sid, to)
        polls += 1
        if reason := rig_move_reason(read, status):
            step.update(ok=False, rig=reason, why=reason)
            return step
        if status == "already" and read.get("from") == to:
            break
        time.sleep(1.0)
    step.update(landed_ms=round((time.monotonic() - t0) * 1000), polls=polls, read_back=read.get("from"),
                read_status=status)
    step["ok"] = status == "already" and read.get("from") == to
    if not step["ok"]:
        step["why"] = f"read back {status} from={read.get('from')} after {LAND_DEADLINE_S}s"
    return step


def turn(cli: str, env: dict, sid: str, place: str, out: Path, word: str) -> dict:
    """One prompt and its reply while the chat is on PLACE: the reply must carry WORD."""
    t0 = time.monotonic()
    code, answer, text = call(cli, env, ["chat", "send", sid, "--wait", "--timeout", "300s", "--json",
                                         f"Reply with only the word {word}."], timeout=330)
    (out / f"turn-{place}-{word}.json").write_text(text + "\n")
    step = {"turn": place, "word": word, "exit": code, "reply_ms": round((time.monotonic() - t0) * 1000)}
    step["ok"] = code == 0 and word in (json.dumps(answer) if answer else text).lower()
    if not step["ok"]:
        step["why"] = f"exit {code}: {text[-600:]}"
    return step


def lifecycle(cli: str, env: dict, sid: str, verb: str, out: Path) -> dict:
    """`cmux chat pause|resume SESSION --json` (cmux#67127): the chat's AutoCloud machine stops or wakes.

    Answers {status: "paused"|"resumed", session_id, machine, vm} exit 0; {status: "not_on_machine", ...} exit 1
    when the chat's row names no machine; an error envelope exit 1 when the machine refuses; exit 2 on usage.
    """
    want = {"pause": "paused", "resume": "resumed"}[verb]
    t0 = time.monotonic()
    code, answer, text = call(cli, env, ["chat", verb, sid, "--json"], timeout=330)
    (out / f"{verb}.json").write_text(text + "\n")
    body = payload(answer)
    step = {"step": verb, "exit": code, "status": body.get("status"), "machine": body.get("machine"),
            "ms": round((time.monotonic() - t0) * 1000)}
    step["ok"] = code == 0 and body.get("status") == want
    if not step["ok"]:
        step["why"] = f"exit {code}: {(body.get('why') or text)[-600:]}"
    return step


def pause_resume(cli: str, env: dict, sid: str, out: Path) -> tuple[bool, list]:
    """Pause the AutoCloud chat, resume it, and ask a prompt that must get its reply after the wake."""
    steps = []
    for verb in ("pause", "resume"):
        step = lifecycle(cli, env, sid, verb, out)
        steps.append(step)
        if not step["ok"]:
            print(f"CMV FAIL {verb} on A: {step['why']}")
            return False, steps
        print(f"CMV PASS {verb} on A: {step['status']} machine {step['machine']} in {step['ms']} ms")
    said = turn(cli, env, sid, "auto", out, "resumed")
    said["step"] = "turn after resume"
    steps.append(said)
    if not said["ok"]:
        print(f"CMV FAIL turn on A after resume: {said['why']}")
        return False, steps
    print(f"CMV PASS turn on A after resume: replied in {said['reply_ms']} ms")
    return True, steps


def moved_body(body: dict, code: int, frm: str, to: str) -> dict:
    """The bridge's {"status": "moved"|"already", "place"} in the old read's shape: from, to."""
    if code == 0 and body.get("status") in ("moved", "already"):
        return {**body, "from": frm if body["status"] == "moved" else body.get("place") or to,
                "to": body.get("place") or to}
    error = body.get("error")
    return {**body, "why": error.get("message")} if isinstance(error, dict) and error.get("message") else body


def rig_move_reason(body: dict, text: str = "") -> str:
    """Return a rig verdict for a move blocked by the runner's Cloud model route."""
    error = body.get("error") if isinstance(body, dict) and isinstance(body.get("error"), dict) else {}
    code = str(error.get("code") or body.get("code") or "")
    message = str(error.get("message") or body.get("message") or "")
    combined = " ".join((code, message, text)).lower()
    if code == "team-unreachable" or "team-unreachable" in combined:
        return message or "Codex Cloud has no team model route reachable from this runner"
    if "codex is not set up for cloud" in combined and "no team model route reaches this machine" in combined:
        return message or "Codex Cloud has no team model route reachable from this runner"
    return ""


def agent_move(cli: str, env: dict, sid: str, to: str, out: Path) -> tuple[int, dict, str]:
    """The chat's own agent runs the move from its shell; its reply carries the JSON it printed."""
    prompt = (f"Run this exact shell command once and reply with only its output, nothing else: "
              f"{bridge_command(sid, to)}")
    code, answer, text = call(cli, env, ["chat", "send", sid, "--wait", "--timeout", "300s", "--json", prompt],
                              timeout=330)
    (out / "agent-send.json").write_text(text + "\n")
    if code == 2:
        return code, {}, f"the agent waits on a permission (or bad arguments): {text}"
    reply = json.dumps(answer) if answer else text
    for blob in _json_objects(reply):
        if blob.get("status") in ("moved", "already"):
            return 0, blob, json.dumps(blob)
    return 2, {}, f"the agent's reply carried no move answer: {reply[-800:]}"


def _json_objects(text: str):
    """Every JSON object in TEXT, also inside a JSON string (the reply's text)."""
    seen = [text]
    try:
        whole = json.loads(text)
        stack = [whole]
        while stack:
            node = stack.pop()
            if isinstance(node, dict):
                yield node
                stack.extend(node.values())
            elif isinstance(node, list):
                stack.extend(node)
            elif isinstance(node, str) and "{" in node:
                seen.append(node)
    except ValueError:
        pass
    decoder = json.JSONDecoder()
    for s in seen:
        i = s.find("{")
        while i != -1:
            try:
                obj, end = decoder.raw_decode(s, i)
                if isinstance(obj, dict):
                    yield obj
                i = s.find("{", end)
            except ValueError:
                i = s.find("{", i + 1)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", required=True)
    parser.add_argument("--folder", required=True)
    parser.add_argument("--dmg", default="")
    parser.add_argument("--out", required=True)
    parser.add_argument("--control-socket", default="", help="side-instance.sh socket NAME")
    parser.add_argument("--local-only", action="store_true",
                        help="stop once the chat started and reads local (the rig's own check, signed out)")
    parser.add_argument("--harness", default="", help="the agent to start the chat on (the .sh installs codex)")
    args = parser.parse_args()
    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    app = Path(args.app)
    receipt = {"dmg": args.dmg, "steps": []}
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            info = plistlib.load(handle)
        receipt.update(build=info.get("CFBundleVersion"), commit=info.get("CMUXCommit"))
        print(f"CMV app build {receipt['build']} commit {receipt['commit']}")
        cli, env = cli_of(app, args.control_socket)
        _, ver, vtext = call(cli, env, ["version"], timeout=30)
        print(f"CMV cli {vtext.splitlines()[0] if vtext else '?'}")
        t_sign = time.monotonic()
        signed, note = wait_signed_in(out)
        receipt["signed_in"] = {"ok": signed, "ms": round((time.monotonic() - t_sign) * 1000), "note": note}
        if not signed:
            if note.startswith("no token-store-path"):
                raise Rig(note)
            print(f"CMV FAIL sign-in: {note}")
            return finish(receipt, out, 1)
        print(f"CMV sign-in: {note} after {receipt['signed_in']['ms']} ms")
        t0 = time.monotonic()
        try:
            sid = start_chat(cli, env, args.folder, out, receipt, args.harness)
        except NoChat as none:
            answered, health = app_health(cli, env, out)
            receipt["app_health"] = health
            if not answered:
                raise Rig(f"no chat started on the copy: {none}; app health: {health}") from None
            # The copy's app answers on its socket, so the chat it could not start is the product's.
            print(f"CMV FAIL start: no chat started on the copy: {none}; app health: {health}; {attempt_line(receipt)}")
            return finish(receipt, out, 1)
        receipt["session"] = sid
        receipt["start_ms"] = round((time.monotonic() - t0) * 1000)
        if receipt.get("start_harness") in CLOUD_HARNESSES:
            raise Rig(f"the copy started chat {sid} on {receipt['start_harness']} (Cloud's own harness), not an agent on "
                      "this Mac: this runner's user has no Claude Code or Codex for the copy, and Cloud v2 moves only a "
                      "chat of an agent it runs; nothing here can move to Cloud")
        print(f"CMV chat {sid} started here in {receipt['start_ms']} ms; {attempt_line(receipt)}")
        if not args.local_only:
            # Starting the chat acknowledges its seed prompt before the turn ends. A manual move requires an idle chat.
            t0 = time.monotonic()
            code, answer, reply_log = call(cli, env, ["chat", "wait", sid, "--timeout", "120s", "--json"], timeout=130)
            (out / "seed-turn.json").write_text(reply_log + "\n")
            reply = payload(answer).get("reply")
            ready = code == 0 and isinstance(reply, str) and reply.strip().lower() == "ready"
            receipt["seed_turn"] = {"ok": ready, "exit": code, "ms": round((time.monotonic() - t0) * 1000)}
            if not ready:
                print(f"CMV FAIL seed: expected ready before moving, exit {code}: {reply_log[-600:]}")
                return finish(receipt, out, 1)
        BRIDGE["path"], BRIDGE["env"] = bridge_of(cli, env)
        sock = Path(BRIDGE["env"]["ACPMUX_SOCKET"])
        print(f"CMV bridge {BRIDGE['env']['CMUX_CLOUD_V2_URL']}; the copy's acpmux socket "
              f"{'is there' if sock.exists() else 'is missing'} ({sock})")
        status, read, tries = read_place_settled(cli, env, sid, "local")
        # With cloud.autoCloud on (as the .sh sets it), a new chat starts on AutoCloud, and read_place is a move:
        # run 46523868758 answered {"status":"moved","from":"auto","to":"local"} and failed though the chat then
        # read local. Record where it started; when the read moved it, poll until it reads local.
        receipt["start_place"] = "local" if status == "already" else read.get("from")
        if status in ("moved", "moving") and read.get("to") == "local":
            print(f"CMV start: the new chat started on {read.get('from')}; moved it to local to begin")
            deadline = time.monotonic() + LAND_DEADLINE_S
            while time.monotonic() < deadline:
                status, read = read_place(cli, env, sid, "local")
                tries += 1
                if status == "already" and read.get("from") == "local":
                    break
                time.sleep(1.0)
        receipt["start_read_tries"] = tries
        if not (status == "already" and read.get("from") == "local"):
            if reason := rig_move_reason(read, status):
                receipt["rig"] = reason
                print(f"CMV FAIL rig: {reason}")
                return finish(receipt, out, 3)
            print(f"CMV FAIL start: the new chat does not read local after {tries} reads "
                  f"({status} {json.dumps(read)[:300]})")
            receipt["start_read"] = read
            return finish(receipt, out, 1)
    except Rig as rig:
        print(f"CMV FAIL rig: {rig}")
        return finish(receipt, out, 3)
    if args.local_only:
        receipt["local_only"] = True
        print("CMV PASS local-only: the chat started on the copy and reads local (no move was asked)")
        return finish(receipt, out, 0)
    failed, paused = False, False
    for n, (frm, to) in enumerate(DIRECTIONS, 1):
        step = move(cli, env, sid, frm, to, out, n)
        receipt["steps"].append(step)
        if step.get("rig"):
            receipt["rig"] = step["rig"]
            print(f"CMV FAIL rig {ARROW[frm]}->{ARROW[to]}: {step['rig']}")
            return finish(receipt, out, 3)
        label = f"{ARROW[frm]}->{ARROW[to]}"
        if step["ok"]:
            print(f"CMV PASS {label} {step['status']} answered {step['answered_ms']} ms, reads {step['read_back']} "
                  f"at {step['landed_ms']} ms ({step['polls']} reads)")
            if to == "auto":
                # AutoCloud is only done when a prompt there gets its reply (autocloud-rc journey).
                said = turn(cli, env, sid, to, out, f"pong{n}")
                receipt["steps"].append(said)
                if said["ok"]:
                    print(f"CMV PASS turn on A after {label}: replied in {said['reply_ms']} ms")
                else:
                    failed = True
                    print(f"CMV FAIL turn on A after {label}: {said['why']}")
                    break
                if not paused:
                    # The journey pauses and resumes the first AutoCloud chat it reaches (autocloud-rc).
                    paused = True
                    woke, steps = pause_resume(cli, env, sid, out)
                    receipt["steps"].extend(steps)
                    if not woke:
                        failed = True
                        break
        else:
            failed = True
            print(f"CMV FAIL {label}: {step.get('why')}")
            break
    if not failed:
        step = move(cli, env, sid, "local", "cloud", out, 7, agent=True)
        receipt["steps"].append(step)
        if step.get("rig"):
            receipt["rig"] = step["rig"]
            print(f"CMV FAIL rig agent L->C: {step['rig']}")
            return finish(receipt, out, 3)
        if step["ok"]:
            print(f"CMV PASS agent L->C {step['status']} answered {step['answered_ms']} ms (agent turn), reads "
                  f"{step['read_back']} at {step['landed_ms']} ms")
            back = move(cli, env, sid, "cloud", "local", out, 8)
            receipt["steps"].append(back)
            if back.get("rig"):
                receipt["rig"] = back["rig"]
                print(f"CMV FAIL rig home C->L: {back['rig']}")
                return finish(receipt, out, 3)
            print(f"CMV {'PASS' if back['ok'] else 'FAIL'} home C->L {back.get('landed_ms')} ms")
            failed = failed or not back["ok"]
        else:
            failed = True
            print(f"CMV FAIL agent L->C: {step.get('why')}")
    return finish(receipt, out, 1 if failed else 0)


def finish(receipt: dict, out: Path, code: int) -> int:
    receipt["exit"] = code
    (out / "result.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print("CHAT_MOVE_READBACK " + json.dumps(receipt, separators=(",", ":")))
    return code


if __name__ == "__main__":
    sys.exit(main())
