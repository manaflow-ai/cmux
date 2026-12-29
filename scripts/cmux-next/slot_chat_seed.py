#!/usr/bin/env python3
"""Put a recorded chat into a warm slot's acpmux home, so the slot's chat has a transcript with no sign-in.

    python3 -I slot_chat_seed.py ACPMUX_HOME [--fixture NAME|PATH] [--id ID] [--reply FILE|-] [--fixtures-dir DIR]

A warm DEV slot comes up with no signed-in account (the agent account's password stays on the Mac that signs a
step in, `cmux-ci run --sign-in agent`; no slot host holds it), so its chat cannot start an agent and shows
"Sign in again". A transcript does not need one: the app reads a chat from `ACPMUX_HOME/sessions/ID/` (the layout
`cmux-tui/crates/acpmux/scripts/scorecard-replay-fixture.py` writes). This writes one chat there from a sanitized
chat-sim fixture (`webviews/test/fixtures/chat-sim/NAME.ndjson`, every word replaced), so an agent can show a
reply's rows, tool chips and hover cards on a slot. It touches only sessions/ID, writes it whole or not at all, and
leaves it alone when it is already there. --reply FILE gives the fixture's last assistant message that text
(Markdown: the PR references, links or code a change is about), so a change to how a reply draws is shown on a reply
that has the thing in it; the fixture's other records are kept. Detector: tests/test_slot_chat_seed.py.
"""
from __future__ import annotations
import argparse
import json
import os
import sys
import tempfile
from pathlib import Path

DEFAULT_FIXTURE = "ask74-opencode-probe"
DEFAULT_ID = "chat-sim-fixture"
FIXTURES = Path(__file__).resolve().parents[2] / "webviews" / "test" / "fixtures" / "chat-sim"


def fixture_path(name: str, fixtures_dir: Path) -> Path:
    path = Path(name)
    if path.suffix == ".ndjson":
        return path
    if not name.replace("-", "").replace("_", "").isalnum():
        raise SystemExit(f"slot_chat_seed: {name!r} is not a fixture name")
    return fixtures_dir / f"{name}.ndjson"


def read_records(path: Path) -> list[dict]:
    records = []
    with path.open(encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            if not line.strip():
                continue
            record = json.loads(line)
            if not isinstance(record, dict) or not isinstance(record.get("seq"), int) or not isinstance(record.get("at"), int):
                raise SystemExit(f"slot_chat_seed: {path} line {number} is not an event record (seq, at)")
            record.pop("sessionId", None)
            records.append(record)
    if not records:
        raise SystemExit(f"slot_chat_seed: {path} holds no records")
    return records


def with_reply(records: list[dict], text: str) -> list[dict]:
    """RECORDS with the last assistant message (a run of agent_message_chunk records of one messageId) saying TEXT
    in its first chunk; its other chunks go. SystemExit when the fixture has no assistant message."""
    def chunk(record):
        update = (((record.get("msg") or {}).get("params") or {}).get("update") or {})
        return update.get("messageId") if record.get("kind") == "agent_message_chunk" else None
    ids = [chunk(r) for r in records if chunk(r)]
    if not ids:
        raise SystemExit("slot_chat_seed: this fixture has no assistant message to give a reply to")
    last, given, out = ids[-1], False, []
    for record in records:
        if chunk(record) == last:
            if given:
                continue
            given = True
            record = json.loads(json.dumps(record))
            record["msg"]["params"]["update"]["content"]["text"] = text
        out.append(record)
    return out


def session_doc(session_id: str, name: str, records: list[dict]) -> dict:
    claude = any(str(r.get("kind", "")).startswith("claude.") for r in records)
    return {"schema": "acpmux.session.v1", "id": session_id, "name": f"Chat sim: {name}",
            "harness": "claude" if claude else "opencode", "family": "claude" if claude else "opencode",
            "cwd": "/fixture", "status": "idle", "createdAt": records[0]["at"], "updatedAt": records[-1]["at"],
            "lastSeq": records[-1]["seq"]}


def write_whole(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=".seed-")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.replace(tmp, path)


def seed(home: Path, session_id: str, name: str, fixtures_dir: Path = FIXTURES, reply: str | None = None) -> str:
    """Seeds HOME/sessions/SESSION_ID from fixture NAME (its last reply saying REPLY when given); "seeded" or
    "already there" (the same session.json and the same events)."""
    records = read_records(fixture_path(name, fixtures_dir))
    if reply is not None:
        records = with_reply(records, reply)
    doc = session_doc(session_id, Path(name).stem, records)
    events = "".join(json.dumps(r, separators=(",", ":")) + "\n" for r in records)
    target = home / "sessions" / session_id
    try:
        if (json.loads((target / "session.json").read_text(encoding="utf-8")) == doc
                and (target / "events" / "000001.ndjson").read_text(encoding="utf-8") == events):
            return "already there"
    except (OSError, ValueError):
        pass
    # Events first, session.json last: a reader that finds session.json finds the whole chat.
    write_whole(target / "events" / "000001.ndjson", events)
    write_whole(target / "session.json", json.dumps(doc, indent=2) + "\n")
    return "seeded"


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("home", type=Path)
    parser.add_argument("--fixture", default=DEFAULT_FIXTURE)
    parser.add_argument("--id", default=DEFAULT_ID)
    parser.add_argument("--reply", help="a file (- for stdin) whose text the last assistant message says")
    parser.add_argument("--fixtures-dir", type=Path, default=FIXTURES)
    args = parser.parse_args(argv)
    if not args.id.replace("-", "").isalnum():
        raise SystemExit(f"slot_chat_seed: {args.id!r} is not a session id")
    reply = None
    if args.reply:
        reply = sys.stdin.read() if args.reply == "-" else Path(args.reply).read_text(encoding="utf-8")
    print(f"slot_chat_seed: {args.id} from {args.fixture}: "
          f"{seed(args.home, args.id, args.fixture, args.fixtures_dir, reply)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
