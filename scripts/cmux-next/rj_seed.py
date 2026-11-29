"""Pure pieces of the restore journey's seed (restore-journey.py), kept apart so they are tested without an app.

  python3 -I scripts/cmux-next/tests/test_rj_seed.py
"""
import shlex


def counter_command(pidfile):
    """The shell line that starts the journey's counter: it writes its own pid to `pidfile`, then prints rj-tick-N
    every second. The pidfile is passed as the inner shell's $1, never spliced inside `sh -c '...'`: a quoted path
    with a space (a fleet step's checkout under /Library/Application Support/...) closed the outer quote there, so
    the pid went to a file named by the path's first word and the seed's "counter running" check failed."""
    script = 'echo $$ > "$1"; i=0; while :; do i=$((i+1)); echo rj-tick-$i; sleep 1; done'
    return f"sh -c {shlex.quote(script)} rj-counter {shlex.quote(pidfile)}\n"


def seeded_transcript(state):
    """The seeded turns a chat page draws (`chat_state` transcript rows, by first line): the prompts and their echoes."""
    lines = [str(r.get("text")).split("\n")[0] for r in (state or {}).get("transcript") or []]
    return [t for t in lines if "rj chat turn" in t or t.startswith("echo: rj chat turn")]


def transcript_loaded(state, prompts):
    """Whether a chat page has drawn every seeded turn: each prompt and its echo. The page reports its session as
    soon as it attaches, before its rows load; reading the transcript then read [] for a chat whose tab was not
    shown (rj-codex-0, 2026-11-28), and the seed failed although the chat was fine."""
    return len(seeded_transcript(state)) >= 2 * len(prompts or [])


def spaces_on_reply_ok(reply):
    """Whether `settings.set sidebar.showSpaces true` took (no error in the reply)."""
    return isinstance(reply, dict) and "error" not in reply
