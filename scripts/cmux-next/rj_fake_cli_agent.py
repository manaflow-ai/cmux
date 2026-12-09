#!/usr/bin/env python3
"""A stand-in for the `claude`, `codex` and `agy` CLIs in a terminal tab, for the restore journey.

  rj_fake_cli_agent.py claude [--resume ID | -r ID] [flags...]
  rj_fake_cli_agent.py codex [resume ID] [flags...]
  rj_fake_cli_agent.py agy [--conversation ID | -r ID | --resume ID] [flags...]

It behaves as far as restore needs as the real CLIs do:
- its account is the folder CLAUDE_CONFIG_DIR (claude) or CODEX_HOME (codex) names; it is
  signed in only when that folder holds `rj-login`. Otherwise it prints Claude Code's
  "Not logged in · Please run /login" and answers nothing else, as a resumed agent that lost
  its account does;
- its sessions live in that account folder (`rj-sessions/<id>`); a resume of an id the account
  does not have fails as Claude Code does ("No conversation found with session ID");
- at start it reports SessionStart through the cmux hook helper the terminal names
  (CMUX_TUI_HOOK), or else through the app's own cmux-tui (`RJ_CMUX_TUI __agent-hook`, which
  is what the `claude` shim's hooks run), with Claude Code's hook payload, so the terminal's
  relaunch record learns its session id as it does from the real hooks;
- its flags are the arguments other than the session's; run by a cmux shim, the arguments the
  shim was given (CMUX_TUI_AGENT_ARGS), not the hook arguments it adds;
- it prints one banner line `RJ-AGENT <provider> session=<id> ...`, replays a resumed
  session's transcript, then answers each input line with `echo: <line>` and appends both to
  the session.
agy (Antigravity) as the real CLI does it: its sign-in and settings live in
$HOME/.gemini/antigravity-cli (`rj-login` there), it reports to the hooks as `antigravity` with a
`conversation_id`, it runs on its `--model` or else on the global default in settings.json
(`model`), and it writes each turn's model label into its conversation file
(`conversations/<id>.db`, table `gen_metadata`, protobuf field 1.21), the file a resume after a
reboot reads the conversation's own model from.
With RJ_NO_HOOKS set (`restore-journey.py --agy-no-hooks`), it reports to no hook: the daemon must
learn its session as it does for an agy whose hooks were never installed, from the presence lock
the agy process holds open (`presence/<id>.lock`). The journey's `agy` wrapper is then that
process: it holds the lock and runs this stand-in as its child, with RJ_SESSION naming the
conversation it locked.
Each start and answer is also one JSON line in RJ_AGENT_LOG (the journey reads that, not the
screen, whose lines wrap): {"event": "start"|"answer", "provider", "session", "resumed",
"flags", "signed_in", "hook", "pid", "text"}.
"""
import json
import os
import sqlite3
import subprocess
import sys
import uuid

NOT_LOGGED_IN = "Not logged in · Please run /login"


def log(**event):
    path = os.environ.get("RJ_AGENT_LOG")
    if path:
        with open(path, "a") as f:
            f.write(json.dumps(event) + "\n")


def report_session_start(provider, payload):
    """`yes` when a hook helper took the SessionStart, else why not."""
    hook = os.environ.get("CMUX_TUI_HOOK")
    commands = []
    if hook and os.path.exists(hook):
        commands.append([hook, provider, "SessionStart"])
    if os.environ.get("RJ_CMUX_TUI"):
        commands.append([os.environ["RJ_CMUX_TUI"], "__agent-hook", provider, "SessionStart"])
    if not commands:
        return f"no helper (CMUX_TUI_HOOK={hook!r})"
    why = ""
    for command in commands:
        try:
            done = subprocess.run(command, input=json.dumps(payload).encode(), capture_output=True, timeout=10)
        except (OSError, subprocess.SubprocessError) as error:
            why += f"{command[0]}: {error}; "
            continue
        if done.returncode == 0:
            return "yes"
        why += f"{command[0]}: exit {done.returncode} {done.stderr.decode(errors='replace')[:200]}; "
    return why


AGY_PICKS = ("--resume", "-r", "--conversation")


def agy_dir():
    return os.path.join(os.path.expanduser("~"), ".gemini", "antigravity-cli")


def agy_model(flags):
    """The model agy runs on: its --model, else the global default in settings.json."""
    for i, flag in enumerate(flags):
        if flag == "--model" and i + 1 < len(flags):
            return flags[i + 1]
        if flag.startswith("--model="):
            return flag.split("=", 1)[1]
    try:
        with open(os.path.join(agy_dir(), "settings.json")) as f:
            return json.load(f).get("model")
    except (OSError, ValueError, AttributeError):
        return None


def _varint(value):
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def _field(number, value):
    return _varint((number << 3) | 2) + _varint(len(value)) + value


def agy_turn(session, model):
    """One `gen_metadata` row of the conversation file, with the turn's model label (field 1.21)."""
    if not model:
        return
    folder = os.path.join(agy_dir(), "conversations")
    os.makedirs(folder, exist_ok=True)
    db = sqlite3.connect(os.path.join(folder, f"{session}.db"))
    try:
        db.execute("CREATE TABLE IF NOT EXISTS gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER NOT NULL DEFAULT 0)")
        row = _field(1, _field(19, b"rj-model") + _field(21, model.encode()))
        db.execute("INSERT INTO gen_metadata (data) VALUES (?)", (row,))
        db.commit()
    finally:
        db.close()


def split_session(provider, args):
    """(session id to resume or None, the other arguments)."""
    session, flags, i = None, [], 0
    while i < len(args):
        if provider == "claude" and args[i] in ("--resume", "-r") and i + 1 < len(args):
            session, i = args[i + 1], i + 2
        elif provider == "agy" and args[i] in AGY_PICKS and i + 1 < len(args):
            session, i = args[i + 1], i + 2
        elif provider == "codex" and args[i] == "resume" and i + 1 < len(args):
            session, i = args[i + 1], i + 2
        else:
            flags.append(args[i])
            i += 1
    return session, flags


def main():
    provider, args = sys.argv[1], sys.argv[2:]
    session, flags = split_session(provider, args)
    # Started through a cmux `claude` / `codex` shim (a new shell after a reboot puts the shims
    # first on PATH): the shim folds its hook arguments in and names the arguments it was given
    # in CMUX_TUI_AGENT_ARGS. Those are the flags a person typed; the folded hooks are cmux's own.
    try:
        given = json.loads(os.environ.get("CMUX_TUI_AGENT_ARGS") or "null")
    except ValueError:
        given = None
    if isinstance(given, list) and all(isinstance(arg, str) for arg in given):
        flags = split_session(provider, given)[1]
    resumed = session is not None
    model = agy_model(flags) if provider == "agy" else None
    if provider == "agy":
        account = agy_dir()
    else:
        account = os.environ.get("CLAUDE_CONFIG_DIR" if provider == "claude" else "CODEX_HOME")
    if not account or not os.path.exists(os.path.join(account, "rj-login")):
        log(event="start", provider=provider, session=session, resumed=resumed, flags=" ".join(flags),
            signed_in=False, account=account, pid=os.getpid())
        print(NOT_LOGGED_IN, flush=True)
        for _ in sys.stdin:
            print(NOT_LOGGED_IN, flush=True)
        return 1
    store = os.path.join(account, "rj-sessions")
    os.makedirs(store, exist_ok=True)
    if resumed and not os.path.exists(os.path.join(store, session)):
        log(event="start", provider=provider, session=session, resumed=resumed, flags=" ".join(flags),
            signed_in=True, missing=True, pid=os.getpid())
        print(f"No conversation found with session ID: {session}", flush=True)
        return 1
    session = session or os.environ.get("RJ_SESSION") or str(uuid.uuid4())
    path = os.path.join(store, session)
    if not resumed:
        open(path, "a").close()
    payload = {"session_id": session, "hook_event_name": "SessionStart", "cwd": os.getcwd(),
               "source": "resume" if resumed else "startup", "transcript_path": path}
    if provider == "agy":
        payload["conversation_id"] = session
        agy_turn(session, model)
    if os.environ.get("RJ_NO_HOOKS"):
        hook = "off (RJ_NO_HOOKS)"
    else:
        hook = report_session_start("antigravity" if provider == "agy" else provider, payload)
    log(event="start", provider=provider, session=session, resumed=resumed, flags=" ".join(flags),
        signed_in=True, hook=hook, pid=os.getpid(), model=model)
    if resumed:
        with open(path) as f:
            sys.stdout.write(f.read())
    print(f"RJ-AGENT {provider} session={session} resumed={int(resumed)} flags={' '.join(flags)} "
          f"pid={os.getpid()} hook={'yes' if hook == 'yes' else 'no'} RJ-END", flush=True)
    for line in sys.stdin:
        text = line.strip()
        if not text:
            continue
        with open(path, "a") as f:
            f.write(f"> {text}\necho: {text}\n")
        if provider == "agy":
            agy_turn(session, model)
        print(f"echo: {text}", flush=True)
        log(event="answer", provider=provider, session=session, text=text, pid=os.getpid(), model=model)
    return 0


if __name__ == "__main__":
    sys.exit(main())
