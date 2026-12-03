# Program resume (OSC 7577) and the agent session ledger

Status: design, implemented in steps on `feat-cmux-next` (this page names each
step's code). Owner: the cmux-tui daemon (terminal side) and the hook helper
(program side).

Two features that answer one question: after cmux, its daemon, a terminal
host or the Mac goes down, what was running in each pane and how does it come
back?

1. **Program resume.** cmux implements the Program Resume Protocol, OSC 7577
   (https://www.superlogical.com/rex/docs/build/program-resume, revision 0.5,
   2026-11-25). Any program can tell its pane how to bring it back; cmux keeps
   that record durably and runs it in the pane's new shell after a restart.
2. **Session ledger.** One append-only record of every coding-agent session
   that starts and ends on this machine, in cmux or not: Claude Code, Codex,
   Gemini, Cursor, Antigravity (`agy`), OpenCode, Pi and the other hooked CLIs.
   `cmux sessions list` reads it; `cmux sessions resume <id>` brings one back.

The ledger is the history ("which sessions existed, which ended, how to resume
each"). OSC 7577 records are the per-pane present ("this pane runs this, bring
it back"). The hook helper feeds both from the same hook call.

## 1. Program resume (OSC 7577)

### Where it sits

| Concern | Code |
| --- | --- |
| Token minted, put in the first process's environment | `cmux-tui-core/src/program_resume/token.rs`, at host launch |
| OSC framing (bounded, whole reports only) | `terminal_metadata.rs` `OscCollector` (shared with OSC 9/99/133/777) |
| Parse and validate a report body | `cmux-tui-core/src/program_resume/report.rs` |
| Accept / reject / ignore, owner checks | `cmux-tui-core/src/program_resume/accept.rs` |
| Durable records | `workspace_registry/program_resume_store.rs` (registry table `terminal_program_resume`) |
| Restore at respawn | `mux/terminal_respawn/prefill.rs` (a fourth prefill kind) |
| Run argv without shell source | `cmux __resume-exec FILE` (`cmux-tui/src/cli/resume_exec.rs`) |
| Show held records | socket `program-resume-records`, `cmux sessions records` |

OSC 7501 (program status) already runs in the same daemon
(`program_status.rs`): libghostty-vt parses it, the daemon keeps one record set
per terminal and restores it from the terminal host. Claude Code 2.1.334 emits
7501. OSC 7577 records live beside the 7501 records under the same terminal id,
so a client reads one pane's status and its resume command from the same
terminal row. They stay two tables because their lifetimes differ: 7501 records
end at the next prompt or the process end; 7577 records must outlive the
terminal itself.

### Token

- The daemon mints one token for every new pty (every launch and every
  respawn, so a respawned pane has a new token): 32 characters of
  `[A-Za-z0-9_-]` from `getrandom` (192 bits).
- It is set as `OSC7577_TOKEN` only in the environment the terminal host gives
  the pane's first process. It is not in `SurfaceOptions.extra_env`, so it
  never reaches the relaunch record, the creation receipt (`terminal-env-v1`,
  whose credential filter would also drop it), the journal or a log line.
- The daemon removes `OSC7577_TOKEN` from its own environment at start, so a
  cmux started from another OSC 7577 terminal never passes that terminal's
  token on (spec: "MUST NOT pass on a token from its own environment").
- The token is kept in the registry row of the terminal's current incarnation
  (`terminal_program_resume_token`), so a daemon that restarts and adopts the
  living host can still verify that pane's reports. The registry file is
  private to the user (see Records). The token is never returned by any socket
  command, CLI verb or event.
- Remote panes (Cloud machines) get no token: the protocol is for programs
  on this machine. `ssh` does not forward the variable unless a person adds it
  to `SendEnv`; cmux never does.

### Parser

`OscCollector` already frames OSC strings for OSC 9, 99, 133 and 777: whole
reports only, C1 ST accepted, CAN/SUB cancel, a body over 4096 bytes is
discarded whole. 4096 is above the protocol's 2048-byte minimum. A body that
starts with `7577;` is queued as raw bytes (at most 8 per output chunk, the
oldest dropped first) for the daemon's terminal runtime, which takes them
after each output read, like OSC 133 marks. The terminal host runs the same
collector and ignores the queue: it has no token.

### Validation (spec order)

For one body after `7577;`:

1. `?` exactly: ignore (reserved).
2. The last `:mac=` must be followed by exactly 64 `[0-9a-f]` and end the body;
   otherwise ignore. `sha256(body_before_mac + ":" + token)` must equal it
   (constant-time compare); otherwise ignore. No key is decoded before this.
3. Split the pre-mac body on `:`. Each pair must match `key=value` with
   `key := [a-z]+`, `value := [A-Za-z0-9_.,+/=-]*`. A malformed pair or a
   repeated key, from here on, rejects (after step 4 found a usable `pid`).
4. `time` is required and must be within 60 s of the daemon's clock and not
   earlier than the last accepted report of the same pid on this terminal;
   otherwise ignore. A time too large for `u64` ignores.
5. `pid` is required, `[1-9][0-9]*`, fits `u32`; without a usable pid the
   report has no owner and is ignored (nothing to remove).
6. Reject (remove every record of that owner on this terminal) when:
   a pair is malformed or repeats; `need` names a key cmux does not implement
   (cmux implements `pid time mac argv cwd clear need`); not exactly one of
   `argv` and `clear`; `clear` is not `1`; `argv` is empty, has a bad base64
   element (padding present but wrong, non-alphabet bytes), an element that is
   not UTF-8 or contains U+0000-001F, U+007F or U+0080-009F; `argv[0]` is empty,
   starts with `-`, or is a relative path (contains `/` but does not start
   with `/`); more than 256 elements (the minimum is 64); `cwd` fails the same
   decoding rules or is not absolute; the owner check fails.
7. Owner check: the pid is alive, runs as the daemon's user, and is the
   terminal's first process or a descendant of it (walk `parent_process`,
   bounded at 64 steps). Its start time is stored with the record, so a reused
   pid is a different owner.
8. Unknown keys are ignored.

An accepted `clear` removes the owner's record. An accepted `argv` report
replaces the owner's record (one record per owner pid per terminal), with
`cwd` from the key, else the owner's current directory read from the OS at
acceptance (`proc_pidinfo` / `/proc/<pid>/cwd`), else none.

A daemon running as root accepts no report and resumes nothing.

### Records

Table `terminal_program_resume` in the workspace registry:
`terminal_id, owner_pid, owner_start, argv_json, cwd, cwd_from_key, accepted_at_ms,
last_time, exited_at_ms, state ('active'|'resuming'), uid`.

- Durable at once: the registry commits each change in WAL mode with
  `synchronous=NORMAL` and `fullfsync` on its syncs, so a daemon crash, kill or
  restart keeps every acknowledged change (`workspace_registry.rs`). The state
  directory is 0700 and the registry file 0600 (checked by the behavior test).
- Kept when cmux quits, updates, restarts or crashes and when a host dies.
- Removed when: the program sends `clear`; a report of that owner is rejected;
  the person closes the tab or pane on purpose (the terminal is tombstoned;
  the rows go in the same registry transaction as the tombstone); the owner
  exits on its own.
- Owner exit, without polling: at each OSC 133 prompt start of the pane (the
  shell got its terminal back, which is when a foreground owner ended) the
  daemon checks the pane's record owners and stamps `exited_at_ms` on each
  that is gone or has another start time. A stamped record is dropped at the
  next prompt start that is more than 2 s later, or at restore when the owner
  exited more than 2 s before the terminal ended (spec: "a second or two").
  A pane without shell integration never stamps; its records stay until clear,
  reject or close.
- No other escape sequence (RIS, DECSTR, alt screen, ED, OSC 133) removes a
  record.

### Restore

Restore runs in the existing L2 respawn (`mux/terminal_respawn.rs`): when a
host loss ends a placed terminal (crash, kill, daemon restart, update,
reboot), the daemon starts a new shell under the same terminal id and types
one command at the shell's own first prompt, once shell integration marks it
and the shell holds the foreground. The order of what it types:

1. the resume command a person set for the terminal (`resume-command`);
2. the agent session the cmux hooks saw (`claude --resume <id>` with its
   launcher, flags and account directory): richer than any report;
3. **the OSC 7577 record** (new);
4. the last command of a parked shell (typed without Return).

Choosing the 7577 record: among `active` records whose owner did not exit
more than 2 s before the terminal ended, the ancestor wins (an owner whose
pid is an ancestor of another record's owner, from `owner_ppid` stored at
acceptance); among unrelated ones, the most recently accepted. One record per
pane.

Running it without building shell source:

1. The daemon writes the record's `{argv, cwd, cwd_required}` to a one-time
   file `<state>/resume/<random>.json`, mode 0600, in a 0700 directory.
2. It types `'<daemon executable>' __resume-exec '<file>'` and Return at the
   prompt. Both words are cmux's own; no part of any argv element is in the
   typed line, so `$(reboot)` and `a; b` stay text. A quoted absolute command
   path is never an alias, function or builtin.
3. `__resume-exec` reads the file, deletes it, checks it is owned by the user
   and not group or world accessible, changes to `cwd` (a `cwd` from the key
   that no longer exists: it prints "not resumed: <dir> is gone" and exits 1),
   then `execvp(argv[0], argv)`: PATH from the shell after its startup files,
   no shell parsing. It runs as the shell's foreground job, so ^Z, job control
   and direnv-style prompt hooks behave as for a typed command.

The shell must be POSIX (sh, bash, zsh, dash, ksh) or fish; otherwise nothing
is typed and the marker line shows the command, escaped.

Failure and retry: before typing, the record's state becomes `resuming`. Any
report accepted later on that pane removes its `resuming` records (the program
took over and reported again). A record still `resuming` at the next restore
is dropped, not run: a resume that failed, or one followed by another crash,
is not retried.

Setting: `sessions.resumePrograms` (default `true`). Off: records are still
kept and shown, nothing is typed, the marker line shows the escaped command.
`sessions.resumeProgramsAllow` (optional list of command basenames): when set,
only those resume. These two keys are the whole opt-in/allowlist surface; the
records list (`cmux sessions records`) is the review surface.

Displayed commands are escaped: control, bidi and zero-width characters are
shown as `\u{XXXX}`.

Deviation (SHOULD, not MUST): an owner that was the pane's first process is
still resumed as the foreground job of a new shell, not as the first process.

### Behavior tests

`cmux-tui/tests/terminal_host_recovery/program_resume.rs` drives a real daemon
over its socket, with real panes and the pane's own token; reports are built
inside the pane by `tests/support/osc7577-report` (POSIX sh, `shasum`/`sha256sum`,
the same construction as the spec's `resume-wrap`). The test first checks that
the helper reproduces the spec's published macs for its four valid examples
with token `dummy-token-replace-me`, so every later case is anchored on the
spec's own vectors. Cases:

- token: present, 22-64 of the alphabet, different in two panes, not the
  daemon's own inherited value, absent from the state directory's files other
  than the registry, absent from socket replies;
- valid: the Neovim, lazygit (with `cwd`) and `resume-wrap ssh devbox` reports,
  then the Neovim `clear`;
- ignored (record kept): wrong mac, no mac, mac not last, stale time, missing
  time;
- rejected (record removed): relative `argv[0]` (`./run.sh`), `argv` with
  `clear`, relative `cwd` (`project`), `need=later`;
- restore: a stand-in program with arguments `$(reboot)`, `a; b`, `x y` and an
  empty element resumes after its shell and host are killed, each argument
  intact, in its `cwd`; a missing `cwd` is not resumed; a failed resume is not
  run at the next restore; a closed tab's record is gone; an owner that exited
  on its own is not resumed.

## 2. Session ledger

### Store

`~/.cmux/sessions/<machine>.jsonl` (directory 0700, file 0600), one JSON
object per line, appended with one `write` on an `O_APPEND` descriptor, so
concurrent hooks never interleave a line. `<machine>` is the host name; each
machine writes only its own file, and paired machines' files merge in the
view. Line format v1:

```json
{"v":1,"event":"start","harness":"claude","session":"8d2f…","at_ms":1796240000000,
 "pid":51234,"cwd":"/Users/me/src/x","tty":"/dev/ttys012","machine":"cmux-lawrence",
 "cmux":{"terminal":"term_…","workspace":"ws_…"},"source":"hook",
 "reason":"startup","transcript":"/Users/me/.claude/projects/…/8d2f….jsonl",
 "resume":["claude","--resume","8d2f…"]}
```

`event` is `start`, `end` or `seen` (a backfilled session); `reason` is the
CLI's own (`startup|resume|clear|compact`, `prompt_input_exit|logout|other`).
No prompt text, no environment, no token.

### Writers

- **Hooks, everywhere.** The session start and end hook entries cmux installs
  (`cmux agent hook install`, crate `cmux-tui-hooks`) now run the installed
  helper (`~/.local/share/cmux-tui/bin/cmux-tui-hook`) even outside a cmux
  pane: the command is `"${CMUX_TUI_HOOK:-<installed helper>}" <cli> <event>`
  for those two events (other events keep the `:` no-op outside cmux). Without
  `CMUX_TUI_SOCKET` the helper only writes the ledger line and the OSC 7577
  report and exits; inside cmux it also sends the journal event as today. So a
  plain `claude` in Terminal.app, another terminal, tmux, an ssh session to a
  machine with the hooks, or another agent's subprocess is recorded.
- **OSC 7577 from the hooks.** When `OSC7577_TOKEN` is set, the start hook
  reports the session's resume command for the CLI's pid (the hook's parent
  chain, the first ancestor that is not a shell) with `cwd`, writing the
  report to `/dev/tty`. The end hook sends `clear` only when the CLI says the
  person ended it (`prompt_input_exit`, `logout`; Codex/Gemini/Cursor
  equivalents); never on `other`, a signal or a lost terminal. A `/clear` in
  Claude starts a new session id, and the new start report replaces the record.
- **Backfill** (`cmux sessions backfill`, also run once by `list` when the
  ledger has never been backfilled): one `seen` line per session found on
  disk that the ledger does not have, with first and last activity times:
  Claude `~/.claude/projects/*/*.jsonl` and every `$CLAUDE_CONFIG_DIR/projects`
  the ledger or `--root` names; Codex `~/.codex/sessions/**/rollout-*.jsonl`
  and `$CODEX_HOME/sessions`; Gemini `~/.gemini/tmp/*/chats/*.json`;
  Antigravity `~/.gemini/antigravity-cli/conversations/*`; OpenCode
  `~/.local/share/opencode/storage/session/**/*.json`; Pi
  `~/.pi/agent/sessions/**/*.jsonl`; Cursor `~/.cursor/chats/**`; and the
  acpmux session store. It reads only ids, cwd and times.
- **acpmux.** Sessions acpmux starts run the same CLIs, so their hooks write
  the ledger; backfill covers acpmux sessions from before the hooks.

### CLIs and their resume commands

No installed CLI emits OSC 7577 itself (checked 2026-12-02: claude 2.1.334,
codex 0.173.0, agy 1.5.21, gemini 0.72.0, opencode 1.19.6, cursor-agent,
pi 1.5.2, amp), so cmux emits the record for each from its hooks or plugins:

| CLI | Session start/end source | Resume argv |
| --- | --- | --- |
| claude | `SessionStart`/`SessionEnd` hooks | `claude --resume <id>` |
| codex | `SessionStart`/`SessionEnd` hooks | `codex resume <id>` |
| gemini | `SessionStart`/`SessionEnd` hooks | `gemini --resume <id>` |
| cursor-agent | `sessionStart`/`sessionEnd` hooks | `cursor-agent --resume <id>` |
| agy (Antigravity) | `SessionStart`/`SessionEnd` hooks where installed, else backfill | `agy --conversation <id>` |
| opencode | journal plugin `session.created`/`session.deleted`, plus backfill | `opencode --session <id>` |
| pi | journal extension session events, plus backfill | `pi --session <id>` |

`tests/session_ledger.rs` runs the hook helper once per CLI with that CLI's
own payload shape, inside a pty that has a token, and checks the ledger line
and the exact OSC 7577 bytes (mac verified with the token); and runs backfill
over a fixture home with one session per CLI.

### CLI

```
cmux sessions list [--all] [--live|--ended] [--since 2h|DATE] [--harness claude]
                   [--machine NAME|--all-machines] [--json]
cmux sessions show <id> [--json]
cmux sessions resume <id> [--print]
cmux sessions backfill [--root DIR]...
cmux sessions records [--json]       # OSC 7577 records the daemon holds
```

`list` folds the ledger by `(machine, harness, session)`: first start, last
end, `live` when there is no end and the pid is alive with the same start
time (local machine only), else `ended` or `unknown`. `--json` gives one array
of `{session, harness, machine, state, started_at, ended_at, end_reason, pid,
cwd, tty, cmux, resume}`. `resume <id>` changes to the session's cwd and execs
its resume argv in the current terminal (`--print` prints it, shell-quoted).
`--all-machines` merges the ledgers of machines paired with cmux: each paired
machine is asked for `cmux sessions list --json` over the existing machine
channel, and rows carry `machine`.

### Relation to the existing hooks and to crash recovery

- The cmux journal hooks keep feeding the daemon's agent roster and the
  relaunch record (`relaunch_store` `agent`), which the respawn already uses
  for agents (step 2 above). The ledger does not replace them; it adds the
  sessions they never see.
- Crash recovery of lost terminal sessions (a1408, 2026-12-02) matches each
  lost pane to its agent session through `cmux sessions list --json` (the
  `cmux.terminal` field), not through a second store.

## Threat model notes

Same as the protocol's: untrusted output and remote hosts cannot create a
record (no token); programs of the same user are trusted. cmux additionally
requires the owner pid to be the pane's first process or its descendant and
to run as the user, refuses all of it as root, and shows held records. Agents
that run tools in a sandbox should unset `OSC7577_TOKEN` for them.
