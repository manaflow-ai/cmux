# Codex emulator

A Codex for stress tests. It has no model, so it uses no credits. It runs in two places:

- **The agent chat** (Mac and iPhone). acpmux runs it the way it runs every real Codex chat:
  `codex-emulator app-server` speaks Codex's app-server JSON-RPC. acpmux's built-in Codex
  translator turns that into the ACP updates cmux draws. `codex-emulator acp` speaks those ACP
  updates directly.
- **A terminal**. Run as `codex`, it draws a Codex-like screen and sets Codex's title. It fires the
  hooks that cmux's `codex` shim hands it, runs the `notify` program, and keeps Codex's session
  record. cmux's process and screen detection see it as Codex.

The prompt picks what a turn does: a scenario and its knobs. Flags and `CODEX_EMU_*` variables set
the defaults. Output is seeded: the same seed and prompt give the same turn.

It is Python 3.9+ with no third-party packages. acpmux starts one emulator process per chat, as it
does for Codex. Each process is one thread around a `select` loop.

Measured on an M-series MacBook Pro, 120 chats each in a 60 s `busy` turn:

- 10 to 12 MB RSS per chat (9.8 and 11.7 in two runs);
- 0.09 of one CPU core for all 120 together;
- about 980 messages a second in total.

An idle chat uses no CPU.

## One-command setup in a tagged app

```sh
scripts/cmux-next/codex-emulator/stress.py setup --bundle-id com.cmuxterm.app.debug.<tag>
```

This adds one harness, `codex-emu`, to that build's own acpmux home
(`~/.acpmux/builds/<bundle id>/config.json`, `harnesses`). The entry is
`{"argv": [".../codex-emulator", "app-server"], "env": {"CODEX_HOME": ...}}`. The first run keeps
a copy of the old file as `config.json.before-codex-emu`. Then it runs the app's own
`acpmux harness reload` with that home's `ACPMUX_HOME` and `ACPMUX_SOCKET`, so the running app
picks up the harness without a restart.

Setup refuses:

- any bundle id that is not `com.cmuxterm.app.debug.<tag>`, where the tag is a single folder
  name (letters, digits, dots and dashes; no `..` or `/`);
- the shared homes (`~/.acpmux`, `~/.config/cmux-next/harnesses`, and `~/.codex` or any folder
  inside it).

The emulator's `CODEX_HOME` is a folder of its own: `~/.cmux/codex-emulator/<bundle id>/codex-home`.
The emulator never writes in `~/.codex`, even when `CODEX_HOME` points there or inside it.

`--wire acp` registers the direct ACP wire instead. `--name` picks another harness name. `remove`
takes the harness out again. `--app` or `--acpmux` give the tag's paths when the app is not in
DerivedData or `/Applications`.

## Start N chats and N terminals

```sh
E=scripts/cmux-next/codex-emulator/stress.py
TAG=com.cmuxterm.app.debug.<tag>
$E chats 100 --bundle-id $TAG --prompt 'busy duration=1800' --run       # 100 agent chats, 30 min each
$E terminals 20 --bundle-id $TAG --scenario busy --duration 1800 --run  # 20 workspaces running `codex`
$E terminal-line --scenario busy --duration 1800                        # the line to paste into one terminal
```

Without `--run`, these commands only print what they would run. Each chat and terminal gets its
own seed (`seed=emu-chat-07`), so no two of them look alike.

- **Chats.** `chats` runs the tag's own `cmux agents chat new --harness codex-emu --name emu-chat-NN -- '<prompt>'`.
  It runs them 0.2 s apart (`--every`). A first prompt given to `agents chat new` is not rate
  limited.
- **Terminals.** `terminals` runs `cmux workspace create --name emu-term-NN --shell '<line>'`. The
  line sets the emulator's `CODEX_HOME`. It puts cmux's agent shims first on `PATH`, then
  `bin/codex`. cmux's `codex` shim then wraps the emulator exactly as it wraps a real Codex: it
  adds `--enable hooks` and `-c hooks.<Event>=...`, plus acpmux's `-c` limits.
- **Busy chats.** `cmux agents chat send` from an agent caller is limited to 5 sends per 10 s. To
  keep many chats busy, use long turns (`busy duration=1800`) rather than many sends. One
  `chats 100` run keeps 100 chats working for half an hour.

For more variety, mix the scenarios across chats: some `subagents: 6 600 depth=2`, some `ask exec`
(these wait for the person), and the rest `busy`.

## Scenarios

The first word of a prompt names the scenario. `key=value` words and bare numbers set its knobs.
A prompt that names no scenario runs the default scenario (`--scenario`, else `chat`), with the
whole prompt as its text.

| Scenario | Knobs | What a turn does |
| --- | --- | --- |
| `chat` | size | Reasoning, one or two commands, then an answer. This is the default. |
| `busy` | duration, round, tools, size, patches, asks, subagents | One long working turn: a round of tools and text every `round` s for `duration` s. |
| `subagents` | count, duration, depth, fanout, fail | Spawns `count` subagents, nested `depth` deep. They work for `duration` s, and some fail. |
| `pressure` | k | One mixed 2-6 s turn of size k. This is the stress agent's `pressure: K`. |
| `tools` | count | `count` tool calls of every kind (exec, read, search, patch, MCP, web search), then a summary. |
| `plan` | steps | A plan worked through step by step. Sends plan updates only while Codex's plan tool is on (see below). |
| `patch` | files | One apply_patch over `files` files. |
| `ask` | kind | An approval or a question. kind is `exec`, `patch`, `permissions` or `question`. |
| `goal` | | `goal: <objective>` sets a Codex goal. While a goal is active, every turn that completes is followed by a goal turn, which works toward the goal and then marks it complete. An interrupted or failed turn starts none. `/goal pause\|resume\|clear` also work. |
| `usage-limit` | resets | Fails the turn with Codex's usage-limit error (`usageLimitExceeded`). The limit resets in `resets` hours (default 96). acpmux holds that chat until then and resumes it (`rate_limit_held`, `auto_resume_scheduled`), as it does for real Codex. `resets=0.02` resumes it after about a minute. |
| `error` | kind | Fails the turn: `fatal`, `capacity` or `auth`. `stream` retries, then recovers. |
| `md` | sections | A long markdown answer. |
| `flood`, `seq`, `long`, `think` | chunks, count, duration, lines | Stream tests: no delay, numbered chunks, one chunk a second, reasoning lines. |
| `until-cancel` | | Works until the turn is cancelled. |
| `echo`, `turns-done` | | Answers with the prompt's text, or with `ok`. |
| `compact` | | A context compaction. `/compact` does the same. |

Every scenario also takes these knobs: seed, speed (`speed=4` runs four times as fast), chunk,
delay, size, tools, asks, subagents, depth, fanout and rate. `codex-emulator --help` lists the same
scenarios and knobs.

## Terminal runs

```sh
codex --scenario busy --duration 1800                 # one long turn, then the prompt
codex --scenario chat --turns 0 --idle 20             # a new turn every 20 s, forever
codex 'ask exec' --approve-after 5                    # answers its own approval after 5 s
codex exec --json 'tools 6'                           # `codex exec`: one turn as JSON lines, then exit
```

- Typing works as in Codex: a prompt, Enter, Esc to interrupt, Ctrl-C twice to quit. The slash
  commands are `/status`, `/goal`, `/compact`, `/new`, `/scenarios`, `/help` and `/quit`.
- **Hooks.** The emulator fires the hooks cmux hands it: SessionStart, UserPromptSubmit,
  PreToolUse, PermissionRequest, PostToolUse, PreCompact, PostCompact, SubagentStart, SubagentStop,
  Stop and SessionEnd.
  - It sends each hook Codex's JSON on stdin.
  - It honors the answers: a PreToolUse deny, a PermissionRequest allow or deny, and a Stop block,
    which runs another turn.
  - It reads `hooks.json` under its `CODEX_HOME` and applies its `hooks.state` trust entries.
- **notify.** `notify` (in `-c` or `config.toml`) runs after each turn, with Codex's
  `agent-turn-complete` JSON as its last argument.
- **Title.** The title is Codex's. A braille spinner and the project name mean working,
  `Action Required · <project>` means waiting on the person, and the bare project name means idle.
  cmux's codex screen manifest reads these.
- **Desktop notifications.** OSC 9 desktop notifications go out only with `tui.notifications=true`
  or `CODEX_EMU_OSC9=1`, as in Codex.

## Tests

```sh
python3 tests/test_codex_emulator.py        # wires, terminal hooks, screen, setup guards (about 25 s)
scripts/cmux-next/codex-emulator/integration_check.py \
  --acpmux 'PATH/cmux DEV <tag>.app/Contents/Resources/bin/acpmux' --out /tmp/codex-emu-check
```

The integration check starts its own `acpmux daemon run`, in a fresh `/tmp` home with its own
socket. It never uses an app's home or socket. It registers the emulator there with
`stress.py setup`, including a live `harness reload`. Then it runs one chat per scenario through
the real translator and reads each chat back (`session tail`, `last`, `info`).

## How close it is to real Codex

Matches:

- **App-server wire.** `initialize` (Codex's user agent and version), `thread/*` and `turn/*`.
  Every item type comes with its deltas: command output, reasoning summaries, message chunks,
  file changes, MCP calls, web searches, collab agent calls and compaction. Also token usage,
  rate limits, titles, goals, steering and interrupts.
- **Approvals.** Exec, patch, permission and question approvals use Codex's request methods and
  decisions. `cancel` ("Deny and stop") denies the tool and ends the turn as interrupted.
- **Order.** A `turn/start` reply goes out before `turn/started`, as in Codex. acpmux's translator
  sends a cancel or a steer queued behind a prompt only in that order. `thread/read` and
  `thread/resume` list the running turn as `inProgress`.
- **Failures.** The usage-limit failure carries `codexErrorInfo: usageLimitExceeded`. Retry
  notices are sent too.
- **What cmux sees.** acpmux's own translator produces the ACP updates, so cmux's chat sees what
  it sees for real Codex. That includes `prompt_suggestion`, titles, `subagent_spawned` and
  `subagent_state_update`. The `acp` wire is a port of that translator: the same updates, tool
  call shapes and permission options. It also has the older `spawnAgent` collaboration calls
  (`--subagent-style legacy`).
- **Plan tool.** acpmux launches Codex with `-c tools.update_plan.enabled=false`, and the
  emulator honors it. So under cmux, a `plan` turn shows its steps as messages and tools, and no
  to-do list. acpmux drops ACP `plan` updates in any case (`todo_tools.rs`).
- **Terminal.** The hook payload fields cmux parses: `session_id`, `turn_id`, `transcript_path`,
  `tool_name` and `tool_input` (Bash `command`, the `apply_patch` envelope, `request_user_input`
  questions), `last_assistant_message`, the subagent ids, and `stop_hook_active`. Also the hook
  answers Codex honors, the `notify` argument, the session record under `CODEX_HOME/sessions`, and
  `codex exec --json`'s event shapes.

Differs or unverified:

- **The screen** is a likeness, not Codex's ratatui layout. The working line, the prompt marker,
  the approval wording and the title follow Codex, because cmux's screen detection reads them.
  Wrapping, colors and the `/` popup do not.
- **No real tools run.** Commands, patches and searches are scripted text. Nothing in the
  project folder changes. The ACP wire's patch diffs are synthetic, so a missing file shows its
  diff as text, as the translator shows it.
- **Stop after a failure.** Whether real Codex fires Stop after a failed turn (a usage limit) is
  not confirmed. The emulator fires it, so cmux shows "Codex finished" for that terminal.
- **Questions.** A question fires PreToolUse with `request_user_input`, but no PermissionRequest.
  That is how the emulator reads Codex's hook set. cmux shows such a terminal as working until
  its screen rule (`enter to submit answer`) marks it blocked.
- **No model.** Model, effort and collaboration-mode changes are recorded and echoed. Nothing
  changes the output except the seed and the prompt.
- **`codex exec` text output** (without `--json`) prints the TUI's cells, not exec's own
  human-readable format.

## Why it lives here

It is cmux-next stress tooling. It is used against the Mac app, the iPhone app and terminals,
and it needs only `python3`, so it sits with the other cmux-next tools in `scripts/cmux-next/`.

It grew out of three existing tools:

- `cmux-tui/crates/acpmux/tests/fake_agent.py` is a test double for one ACP wire inside acpmux's
  tests.
- `cmux-next-ios/verify/agentqa/` drives iPhone QA with its own fake agent.
- The live stress agent behind the iPhone list runs.

None of them speaks Codex's app-server, so none can stand in for Codex in cmux, and none runs as
`codex` in a terminal. This tool keeps the stress agent's scenario names (`busy`, `pressure: K`,
`subagents`), so prompts written for it run here unchanged.
