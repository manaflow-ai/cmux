"""cloud-chat-proof.py --moved-chat: a chat that starts on this computer, moves to Cloud and answers there.

The guide's main path (docs/cmux-next/guide/cloud.md) is a local chat, `cmux chat move SESSION_ID --on cloud`, and more
work in the same chat. The move probes ended at "it moved": none asked a chat for a reply while it was in Cloud.

  prepare()  before the app launches: Codex in the run's own acpmux home, answering from the shared model stub
             (codex-stub-home.py, as the move measurements set it up). No real model and no real login.
  prove()    in the launched app: a local chat replies, the CLI moves it, and the moved chat replies through the app's
             Cloud bridge (`cloud send`). The move takes the run's only machine; the caller deletes it.

`cmux chat send` to the moved chat is tried as well and recorded, never judged: it does not reach a chat in Cloud yet.
"""
from __future__ import annotations

import json
import os
import re
import secrets
import signal
import subprocess
import sys
import time
from pathlib import Path

STUB_HOME = Path(__file__).resolve().parents[1] / "measure/codex-stub-home.py"
SEND_S = 300
MOVE_S = 900


# A DEV app runs the acpmux this names instead of its own (AcpmuxEnvironment+DebugOverride.swift). acpmux offers Cloud
# only with cmux-cloud-v2-bridge beside it, and that is in the app's bin, not beside the job's fresh build.
OTHER_ACPMUX = "CMUX_NEXT_ACPMUX_BIN"
BRIDGE = "cmux-cloud-v2-bridge"


def app_env(env: dict[str, str]) -> dict[str, str]:
    """`env` for an app that runs the acpmux it was built with, as a person's app does."""
    return {key: value for key, value in env.items() if key != OTHER_ACPMUX}


def stub_home(*words: str) -> tuple[int, str, str]:
    done = subprocess.run([sys.executable, "-I", str(STUB_HOME), *words], capture_output=True, text=True, timeout=120)
    return done.returncode, done.stdout, done.stderr


def last_json(text: str) -> dict:
    """The last line that is a JSON object (`harness install` prints progress before its answer), else the whole text."""
    for part in [*reversed(text.strip().splitlines()), text]:
        try:
            value = json.loads(part)
        except ValueError:
            continue
        if isinstance(value, dict):
            return value
    return {}


def find(value: object, *keys: str) -> str:
    """The first non-empty string under one of KEYS, outermost first."""
    level = [value]
    while level:
        for item in level:
            if isinstance(item, dict):
                for key in keys:
                    if isinstance(item.get(key), str) and item[key]:
                        return item[key]
        level = [child for item in level
                 for child in (item.values() if isinstance(item, dict) else item if isinstance(item, list) else ())]
    return ""


class MovedChat:
    def __init__(self, *, cmux, bridge, record, why, tag: str, work: Path, home: Path):
        self.cmux, self.bridge, self.record, self.why = cmux, bridge, record, why
        self.tag, self.work, self.home = tag, work, home
        self.stub_pid = 0
        self.machine = ""

    def step(self, name: str, answer: tuple[int, str, str], ok: bool, started: float, **extra) -> bool:
        code, out, err = answer
        self.record(name, 0 if ok else (code or 1), "", "" if ok else (self.why(err, out) or "unexpected answer"),
                    elapsed_ms=round((time.monotonic() - started) * 1000), **extra)
        return ok

    def prepare(self) -> str:
        """Empty when Codex answers from the stub here, else why not."""
        started = time.monotonic()
        answer = self.cmux("acp", "harness", "install", "codex", "--json", timeout=600)
        codex = last_json(answer[1]).get("path") or ""
        if not self.step("install codex here", answer, answer[0] == 0 and bool(codex), started):
            return "codex could not be installed here"
        started = time.monotonic()
        answer = stub_home("pick-home", str(self.home), str(self.work))
        codex_home = answer[1].strip()
        if answer[0] == 0 and codex_home:
            answer = stub_home("local", codex_home, str(self.work))
        running = re.search(r"port (\d+) pid (\d+)", answer[1])
        if not self.step("model stub here", answer, answer[0] == 0 and bool(running), started):
            return "the model stub did not start here"
        self.stub_pid = int(running.group(2))
        started = time.monotonic()
        answer = self.cmux("acp", "harness", "add", "codex", "--example", "codex", "--command", codex, "--arg",
                           "app-server", "--home", codex_home, "--force", timeout=60)
        if not self.step("codex answers from the stub", answer, answer[0] == 0, started):
            return "the codex harness was refused"
        return ""

    def prove(self, folder: Path) -> str:
        """`pass`, or `fail: WHY`. `machine` names the machine the move took, for the caller to delete."""
        nonce = secrets.token_hex(4)
        make_repo(folder)
        started = time.monotonic()
        answer = self.cmux("chat", "--on", "here", "--cwd", str(folder), "--name", self.tag, "--harness", "codex",
                           "--no-focus", "--prompt", f"Reply with exactly: here-{nonce}", "--wait", "--timeout",
                           f"{SEND_S}s", "--json", timeout=SEND_S + 60)
        body = last_json(answer[1])
        session = find(body, "session_id", "chat")
        if not self.step("chat here", answer, answer[0] == 0 and bool(session) and
                         find(body, "reply").strip() == f"here-{nonce}", started, session_id=session or None):
            return "fail: the chat gave no reply on this computer"
        if refused := self.offers_cloud():
            return refused

        started = time.monotonic()
        answer = self.cmux("chat", "move", session, "--on", "cloud", "--json", timeout=MOVE_S)
        moved = last_json(answer[1])
        thread = find(moved, "thread_id", "threadId", "thread")
        ok = answer[0] == 0 and find(moved, "status") == "moved" and bool(thread)
        if not self.step("chat move --on cloud", answer, ok, started, thread_id=thread or None):
            return "fail: the chat did not move to Cloud"

        started = time.monotonic()
        answer = self.bridge("status", thread, "--json", timeout=120)
        self.machine = find(last_json(answer[1]), "machine_id")
        if not self.step("the moved chat's machine", answer, bool(self.machine), started, machine_id=self.machine or None):
            return "fail: the moved chat names no machine"

        # Cloud picks the machine when the move lands, so the stub goes on it now, before the chat's next turn.
        started = time.monotonic()
        answer = stub_home("remote")
        if answer[0] == 0:
            answer = self.bridge("exec", "--chat", thread, "--json", "--", "sh", "-c", answer[1], timeout=180)
        if not self.step("model stub on the machine", answer, answer[0] == 0 and "@@port " in answer[1], started):
            return "fail: the model stub did not start on the machine"

        started = time.monotonic()
        answer = self.bridge("send", thread, f"Reply with exactly: cloud-{nonce}", "--no-model-login", "--wait",
                             "--timeout", str(SEND_S), "--json", timeout=SEND_S + 60)
        said = last_json(answer[1])
        ok = (answer[0] == 0 and said.get("thread_id") == thread and said.get("machine_id") == self.machine
              and said.get("timed_out") is False and str(said.get("reply") or "").strip() == f"cloud-{nonce}")
        if not self.step("reply in Cloud after the move", answer, ok, started, state=said.get("state"),
                         reply_matches=str(said.get("reply") or "").strip() == f"cloud-{nonce}"):
            return "fail: the moved chat gave no reply in Cloud"

        # Recorded, not judged (module docs): the evidence says when this starts to work.
        started = time.monotonic()
        code, out, err = self.cmux("chat", "send", session, f"Reply with exactly: cli-{nonce}", "--wait", "--timeout",
                                   "60s", "--json", timeout=120)
        works = code == 0 and find(last_json(out), "reply").strip() == f"cli-{nonce}"
        self.record("note: cmux chat send to the moved chat", 0, "", "", works=works, send_exit=code,
                    why=None if works else (self.why(err, out) or None),
                    elapsed_ms=round((time.monotonic() - started) * 1000))
        return "pass"

    def offers_cloud(self) -> str:
        """Which acpmux answers here, and whether the bridge that lets it offer Cloud lies beside it. Empty when so."""
        started = time.monotonic()
        answer = self.cmux("acp", "--json", "daemon", "status", timeout=60)
        status = last_json(answer[1])
        exe = find(status, "exe")
        there = bool(exe) and os.access(Path(exe).parent / BRIDGE, os.X_OK)
        if answer[0] == 0 and not there:
            answer = (1, answer[1], f"{exe or 'an unnamed acpmux'} has no {BRIDGE} beside it")
        if self.step("the acpmux that moves the chat", answer, there, started, exe=exe or None,
                     build=find(status, "build") or None, bridge_beside_it=there):
            return ""
        return f"fail: the app's acpmux can't offer Cloud ({exe or 'none answered'}; no {BRIDGE} beside it)"

    def close(self) -> None:
        """Stops the stub this run started here."""
        if self.stub_pid:
            try:
                os.kill(self.stub_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            self.stub_pid = 0


def make_repo(folder: Path) -> None:
    """A commit to move: what a move carries is a Git folder."""
    git = ["git", "-C", str(folder), "-c", "user.name=cmux proof", "-c", "user.email=proof@example.invalid"]
    for words in (["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "--allow-empty", "-m", "proof"]):
        subprocess.run([*git, *words], check=True, capture_output=True, timeout=60)
