# Program resume (OSC 7577) and the agent session ledger

Status: design, implemented in steps on `feat-cmux-next` (this page names each
step's code). Owner: the cmux-tui daemon (terminal side) and the hook helper
(program side).

Two features that answer one question: after cmux, its daemon, a terminal
host or the Mac goes down, what was running in each pane and how does it come
back?

1. **Program resume.** cmux implements the Program Resume Protocol, OSC 7577
   (https://www.superlogical.com/rex/docs/build/program-resume, revision 0.6,
   2026-12-01; 0.6 only adds Windows path rules, which a POSIX daemon does
   not use). Any program can tell its pane how to bring it back; cmux keeps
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
| Show held records | socket `program-resume-records` |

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
- It is set as `OSC7577_TOKEN` in the environment of the pane's first process
  (`Surface::spawn_prelude`, beside the launch credential). Every pane gets the
  variable: a minted token, or an empty value when none could be minted (no
  random source, root, a surface without a terminal id), so a token in the
  daemon's own environment (a cmux started from another OSC 7577 terminal)
  never reaches a child (spec: "MUST NOT pass on a token from its own
  environment"). The daemon's own environment is left alone: the same binary
  is also the CLI and the hook helper, which read their pane's token.
- The token is kept in the registry (`terminal_program_resume_token`, keyed by
  the terminal's public id, with the pane's first pid and start time), so a
  daemon that restarts and adopts the living host can still verify that
  pane's reports. The registry file is private to the user (see Records). The
  token is never returned by any socket command, CLI verb or event, and no
  state file outside the registry holds it (behavior test 1 scans them).
- `ssh` does not forward the variable unless a person adds it to `SendEnv`;
  cmux never does. A Cloud machine's own daemon gives its own panes tokens.

### Parser

`OscCollector` already frames OSC strings for OSC 9, 99, 133 and 777: whole
reports only, C1 ST accepted, CAN/SUB cancel, a body over 4096 bytes is
discarded whole. 4096 is above the protocol's 2048-byte minimum. A body that
starts with `7577;` is queued as raw bytes (at most 8 per output chunk, the
oldest dropped first) for the daemon's terminal runtime, which takes them
after each output read, like OSC 133 marks, and queues them with the
chunk's OSC 133 `A`/`C` marks on the mux's terminal publisher: the registry
commits and process reads run there, never on the output reader (#35413).
The terminal host runs the same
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
   earlier than the last verified report of the same pid on this terminal
   (accepted, cleared or rejected: the daemon keeps that time in memory after
   the record is gone, so bytes of an earlier report shown again, a `cat` of a
   log or a redrawn scrollback, never bring a record back); otherwise ignore.
   The exact bytes of the last verified report of a pid are ignored too. A
   time too large for `u64` ignores.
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
7. Owner check: the pid is not 0 or 1, runs as the daemon's user, and is the
   terminal's first process or a descendant of it (walk `parent_process`,
   bounded at 64 steps). Its start time is stored with the record, so a reused
   pid is a different owner. An owner already gone when its report is read
   cannot be checked further: when it already owns a record of this pane
   (checked while it lived; its last report read after it ended) the record is
   kept as already exited, so the exit rule below drops it; a gone pid the
   pane never had (a stale or made-up pid) is rejected ("owner is gone"). So
   a program in one tab cannot make a record for a process of another tab:
   a live one fails the descendant check, a gone one this check, and another
   tab's token gives a mac this pane ignores.
8. Unknown keys are ignored.

An accepted `clear` removes the owner's record. An accepted `argv` report
replaces the owner's record (one record per owner pid per terminal), with
`cwd` from the key, else the owner's current directory read from the OS at
acceptance (`proc_pidinfo` / `/proc/<pid>/cwd`), else none.

A daemon running as root accepts no report and resumes nothing.

### Records

Table `terminal_program_resume` in the workspace registry:
`terminal_id, owner_pid, owner_start, owner_ppid, argv_json, cwd, cwd_from_key,
accepted_at_ms, last_time, exited_at_ms, state ('active'|'resuming')`, keyed by
`(terminal_id, owner_pid)`; `terminal_id` is the stable host id.

- Durable at once: the registry commits each change in WAL mode with
  `synchronous=NORMAL` and `fullfsync` on its syncs, so a daemon crash, kill or
  restart keeps every acknowledged change (`workspace_registry.rs`). The state
  directory is 0700 and the registry file 0600 (checked by the behavior test).
- Kept when cmux quits, updates, restarts or crashes and when a host dies.
- Removed when: the program sends `clear`; a report of that owner is rejected;
  the person closes the tab or pane on purpose (the terminal is tombstoned:
  its records are no longer listed or resumed, and the terminal reap deletes
  the rows and the token); the owner exits on its own.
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
and the shell holds the foreground. A host snapshot, resize replay or
rebuilt parked mirror can restore the prompt phase without the input marks
that distinguish an empty prompt from a draft. If that phase is still the
only evidence at the time of prefill, the daemon skips this attempt
(`no_marked_prompt`). This applies to commands with and without Return.
A fresh shell integration mark restores the usual empty-prompt checks.

The order of what it types:

1. the resume command a person set for the terminal (`resume-command`);
2. the agent session the cmux hooks saw (`claude --resume <id>` with its
   launcher, flags and account directory): richer than any report;
3. **the OSC 7577 record** (new);
4. the last command of a parked shell (typed without Return).

Choosing the 7577 record: among `active` records whose owner did not exit
more than 2 s before the terminal ended, the ancestor wins: the topmost owner above a nested one
(`owner_ppid`: the nearest process above the owner that owned a record of the
pane when its report was accepted, else its parent; an owner that reports
after one it runs becomes that one's `owner_ppid`); among unrelated ones, the
most recently accepted. An accepted report also stamps the other owners of
the pane that are gone, so a nested run that ended under a TUI (no prompt
since) ages out. One record per pane.

Running it without building shell source:

1. The daemon writes the record's `{argv, cwd, cwd_from_key}` to a one-time
   file `<state>/resume-exec/<random>.json`, mode 0600, created new, in a 0700
   directory. A record whose `cwd` came from the key and no longer exists is
   dropped before this, and nothing is typed.
2. It types ` '<daemon executable>' __resume-exec '<file>'` and Return at the
   prompt (the leading space keeps it out of the history with
   `HISTCONTROL=ignorespace` / `HIST_IGNORE_SPACE`). The executable is the
   daemon's own path, with a Linux ` (deleted)` suffix (an in-place update)
   removed; when no file is there, nothing is typed and the record is not
   marked. A resume that is not typed removes its file. Both words are cmux's own; no part of any argv element is in the
   typed line, so `$(reboot)` and `a; b` stay text. A quoted absolute command
   path is never an alias, function or builtin.
3. `__resume-exec` accepts only an absolute `…/resume-exec/<16 chars>.json`
   in a private folder of the user (any other path, a typo or a pasted line,
   is never opened nor removed), opens it with `O_NOFOLLOW|O_NONBLOCK`, checks
   the open file is a regular file owned by the user and not group or world
   accessible, deletes it, reads it, changes to `cwd` (a `cwd` from the key
   that no longer exists: it prints "not resumed: <dir> is gone" and exits 1),
   then `execvp(argv[0], argv)`: PATH from the shell after its startup files,
   no shell parsing. It runs as the shell's foreground job, so ^Z, job control
   and direnv-style prompt hooks behave as for a typed command.

The shell must read the command as written: a POSIX shell (sh, bash, zsh,
dash, ksh) or fish; otherwise nothing is typed and the marker line shows the
command, escaped. A new shell that marks no prompt (macOS's /bin/bash) is
typed to once its line editor reads the terminal and nobody typed there. The tab is the same
tab: the L2 respawn keeps the terminal id, tab id, name, pane and position
(behavior test `a_crash_resumes_the_program_in_its_original_tab_and_adds_no_tab`),
and it is the one in-place mechanism the lost-session recovery uses too.

One resume per agent: when the agent's own resume (2. above) is typed, the
pane's OSC 7577 record of the same session (the agent reporting through its
hooks: its argv names the session id) becomes `resuming` too; another
program's record (a Neovim started later) is left as it is. The resumed agent's start hook reports again and
replaces it; if the agent's resume failed, the record is dropped at the next
restore instead of running the same session a second time.

Failure and retry: before typing, the record's state becomes `resuming`. Any
report accepted later on that pane removes its `resuming` records (the program
took over and reported again). A record still `resuming` at the next restore
is dropped, not run: a resume that failed, or one followed by another crash,
is not retried.

Setting: `sessions.resumeAgents` ("Resume Agents After Restart", default
`true`), the same one switch as for agent hooks. Off: records are still
kept and shown, nothing is typed, the marker line shows the escaped command.
The records list (socket `program-resume-records`) is
the review surface.

Displayed commands are escaped: control, bidi and zero-width characters are
shown as `\u{XXXX}`.

Deviation (SHOULD, not MUST): an owner that was the pane's first process is
still resumed as the foreground job of a new shell, not as the first process.

### Neovim

Neovim has no OSC 7577 support of its own, so cmux ships a plugin
(`cmux-tui-core/src/program_resume/nvim-program-resume.lua`, plain Lua,
Neovim 0.9 or later). The daemon writes it with its shell integration
scripts (`<scripts root>/share/nvim/site/plugin/`) and every integrated
shell (zsh, bash, fish) appends `<scripts root>/share` to `XDG_DATA_DIRS`,
so any `nvim` started in a cmux pane loads it; the person's own directories
come first. It also works in any other terminal that sets the token.

- At start it reads `OSC7577_TOKEN` and removes it from its own environment,
  so a `:terminal` or a job never reports in its place.
- It saves a session (`:mksession`, without `:terminal` buffers, with no
  autocommands and without changing `v:this_session`) to
  `stdpath('state')/cmux-resume/<16 hex>.vim` (directory 0700, file 0600)
  and reports `nvim -S <file>` for its own pid, with its global directory as
  `cwd`. `nvim` is the bare name when PATH finds the same Neovim, else
  `v:progpath`. A resumed Neovim keeps its file.
- It sends the report through `nvim_ui_send` where Neovim has it (0.12), else on
  `v:stderr` when that is a terminal (the one the TUI shares with its server),
  else `/dev/tty`. Not `/dev/tty` first: the TUI's server can have no
  controlling terminal (0.10 on macOS: `ENXIO`).
- It reports only while a terminal UI is attached (`nvim_list_uis()` with
  `stdout_tty`): never from `--headless` or a GUI's `--embed`. It reports at
  `VimEnter` and `UIEnter`, and 300 ms after window, buffer, tab or directory
  changes, `VimResume` and `FocusGained`.
- `VimLeavePre` with `v:dying` 0 and a terminal UI still attached (a quit the
  person asked for) sends `clear` and removes the file; SIGHUP, SIGTERM or a
  lost terminal (the UI is gone first) do not, so the session is there for
  the resume.
- Session files older than 30 days are removed at start.
- `vim.g.cmux_program_resume = false` turns it off.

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
- another tab: a report naming another tab's process is rejected, and one
  signed with another tab's token is ignored; neither tab holds a record;
- stale pid: a report for a gone process the pane never had is rejected, the
  pane's other records stay;
- one resume per agent: after the agent's own resume, its OSC 7577 record is
  `resuming` and is dropped at the next restore, never typed;
- Neovim (when `nvim` is on PATH; the Linux cmux-tui job installs it): the
  plugin reports `nvim -S <session>` for Neovim's own pid with its directory,
  the session follows a new split, a crash brings both buffers back and the
  resumed Neovim reports again, `:qa!` clears the record and the file;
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

The daemon adds two events for each resume it makes after a crash (an
agent's or an OSC 7577 program's), so a resume that was never typed or ended
at once shows afterwards (`cmux sessions show <id>`, `last_resume`):

```json
{"v":1,"event":"resume","harness":"claude","session":"8d2f…","kind":"harness",
 "outcome":"not_typed","why":"no_marked_prompt","command":"claude --resume 8d2f…",
 "at_ms":1796240100000,"machine":"lawrences-MacBook-Pro-2",
 "cmux":{"terminal":"term_…"},"source":"daemon"}
{"v":1,"event":"resume_exit","harness":"claude","session":"8d2f…","kind":"harness",
 "ran_ms":2140,"at_ms":1796240102140,"machine":"…","cmux":{"terminal":"term_…"},
 "source":"daemon"}
```

`why` is `shell_not_foreground`, `no_marked_prompt`, `input_on_prompt`,
`terminal_ended` or `write_failed`. `resume_exit` is the shell's next prompt
after the resumed command started (OSC 133 `C`, then `A`); a program's line
has its program name as `harness` and no `session`.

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
  report to `/dev/tty`, or, when the hook has no controlling terminal
  (Claude Code runs hooks in a new session), to the terminal cmux's `claude`
  or `codex` wrapper started the CLI on (`CMUX_TUI_AGENT_TTY`, set only in a
  pane with a token; opened `O_NOCTTY` and used only if it is a terminal). The end hook sends `clear` only when the CLI says the
  person ended it (`prompt_input_exit`, `logout`; Codex/Gemini/Cursor
  equivalents); never on `clear`, `other`, a signal or a lost terminal. A
  `/clear` in Claude starts a new session id, and the new start report
  replaces the record. The ledger line names the terminal (`cmux.terminal`),
  and the report goes to it, only when the terminal is the session's own: not
  for an agent another agent of the pane started (a nested `claude`), nor for
  a Codex session on a shared app-server that inherited the pane's variables.
  A non-interactive run (`claude -p`, `codex exec`; line `interactive: false`)
  is in the ledger but reports nothing.
- **Backfill** (`cmux sessions backfill`): one `seen` line per session found on
  disk that the ledger does not have, with first and last activity times:
  Claude `~/.claude/projects/*/*.jsonl`, `$CLAUDE_CONFIG_DIR/projects` and
  the account folders beside it; Codex `~/.codex/sessions/**/rollout-*.jsonl`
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

### Model and effort

Lawrence, 2026-12-02: agy sessions resumed with `agy --conversation <id>`
ran Claude Opus 5.5 instead of Gemini 4 Neon (High). A CLI resumed with no
`--model` takes its current default, and agy keeps one default for every
session (`~/.gemini/antigravity-cli/settings.json` "model", the last model
any session picked; its log at 17:18 shows three resumed sessions taking
"Claude Opus 5.5 (Medium)"). So the hook keeps each session's model, effort
and permission flag in its ledger line (`model`, `effort`, `permission`) and
puts them after the resume words of its report
(`cmux-tui-hook/session_model.rs`):

- model: the payload's `model` (a string, or an object's `id`), else the
  CLI's own `--model X`, `--model=X` or `-m X` (codex `-c model=X`), else for
  agy its settings model as an id (`Gemini 4 Neon (High)` is
  `gemini-4-neon-high`, as `agy models` lists it). 1-128 of
  `[A-Za-z0-9._:/@+,=[]-]`, never starting with `-`.
- effort: the payload's `effort`, `reasoning_effort` or `effort_level`, else
  the CLI's flag. claude and agy `--effort`, pi `--thinking`, codex
  `-c model_reasoning_effort=`; gemini, cursor-agent and opencode have none
  (cursor-agent names it inside its model). 2-10 lowercase letters.
- permission: only a fixed list per CLI (claude and agy
  `--dangerously-skip-permissions`, codex `--yolo`,
  `--dangerously-bypass-approvals-and-sandbox`, `--full-auto`, gemini
  `--yolo`/`-y`, cursor-agent `--force`/`-f`/`--yolo`, opencode `--auto`). No
  other flag: one may carry a prompt, a path or a secret.

`cmux sessions resume` takes the same three from the ledger line, each
checked again. Not covered: a model switched inside a session after its
start (no hook reports it), and claude and codex panes whose relaunch record
resumes them (Harness, before Program): that path keeps the flags the CLI
was started with (`relaunch_store/agent_launch.rs`), not a payload model.

`tests/session_ledger.rs` runs the hook helper once per CLI with that CLI's
own payload shape, inside a pty that has a token, and checks the ledger line
and the exact OSC 7577 bytes (mac verified with the token); and runs backfill
over a fixture home with one session per CLI.

### CLI

```
cmux sessions list [--live|--ended] [--since 2h|30m|7d] [--harness NAME] [--json]
cmux sessions show <id> [--json]
cmux sessions resume <id> [--print]
cmux sessions backfill
```

`list` folds the ledger files in the folder (every machine's file found there)
by `(machine, harness, session)`: first start, last end, `live` when there is
no end and the hook-recorded pid is alive (local machine only), else `ended`
or `unknown`. `--json` gives one array of `{session, harness, machine, state,
started_at, ended_at, end_reason, pid, cwd, tty, cmux, resume, source}`.
`resume <id>` (an id or a unique prefix) changes to the session's cwd and execs
its resume argv in the current terminal (`--print` prints it, shell-quoted).
The argv is rebuilt from cmux's list of agent CLIs and the session id, never
read from a ledger line (any file in the folder can hold one), and only a
session of this machine runs (another machine's says where to resume it).
The OSC 7577 records the daemon holds are socket `program-resume-records`.

Not built yet (next slices): merging paired machines' ledgers
(`--all-machines` over the machine channel), the plugin providers' ledger
lines (OpenCode, Pi, Amp report through their plugin stream; backfill covers
them meanwhile), and the hookless Antigravity fallback (agy 1.5.21 fired no
hook in the Dec 2 recovery; its store and `presence/<id>.lock` files are read
by backfill only).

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
