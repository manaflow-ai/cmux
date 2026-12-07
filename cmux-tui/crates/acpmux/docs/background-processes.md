# Background processes

Design for first-class background processes in acpmux. A background process
is a command a harness started in the background: a dev server, a watcher, a
long test run. Clients can list it, tail it and kill it. It runs past the
turn that started it and past the chat being closed, until it exits, someone
stops it, or the session's resource budget stops it.

Status 2026-10-14: partly built. What exists:

- Lifted harness limits (`harness_limits.rs`, #20585).
- Claude's `background_task_update`: `running` when a shell goes to the
  background, then `completed`, `failed` or `stopped` when it ends (#20585).
- The registry for Claude Code's shells (`hub/processes.rs`,
  `server/processes.rs`, #20724): `process/list`, `process/kill` and
  `process_update`. The idle reaper asks it whether anything runs.
- `process/tail` (cx-d2vha): reads the `output_file` Claude Code names for
  the shell, which the record keeps (`outputFile`); `outputBytes` is the
  file's length when listed. Claude Code only for now: a Codex process is
  refused.
- Codex's background terminals in the same registry (cx-gmkk5): the bridge
  (`codex_app_server/background.rs`) reports them as
  `background_task_update`, and `process/kill` calls
  `thread/backgroundTerminals/terminate`.
- `process/background` (Ctrl-B): Claude Code's `background_tasks` control
  request moves a chat's foreground work to the background; the shells it
  moved are listed with origin `user_backgrounded`.
- Auto-background (`hub/auto_background.rs`): a Claude Code shell still in
  the foreground of the chat's own turn after 60 s goes to the background
  through the same `background_tasks` request, so the turn goes on while it
  runs; it is listed with origin `auto_backgrounded`. The daemon's env
  `ACPMUX_AUTO_BACKGROUND_SECS` sets the wait, `0` turns it off. With
  `agents.slowForeground.enabled: true` (off by default; `ACPMUX_SLOW_FOREGROUND=1|0`
  in the daemon's environment overrides it), before a call starts, the session
  plugin's PreToolUse hook (`bg_hook.rs`) rewrites a known-slow foreground command (builds, test runs, CI waits, dev servers,
  follows) into `acpmux process start`, which runs it as a daemon-owned task
  and answers at once with its id, when the chat has `bg_start`; otherwise it
  turns the command away towards `run_in_background: true`, and the same call
  again runs as asked. A `# fg-ok` comment keeps a command in the foreground. Codex needs neither: its
  unified exec hands a long command back as a running background terminal.
- The person's message (`hub/auto_background.rs`): while the person's steer
  waits for Claude Code's step to end, each Bash or Agent call of the chat's
  own turn that has run 30 s in the foreground goes to the background with
  `background_tasks` for that call, a declared `timeout` and a foreground
  subagent included, so the agent reads the message and answers it at once.
  The hub asks the translator which calls run in the foreground and for how
  long (`_acpmux/claude/foreground_work`), and sleeps only until the next one
  reaches 30 s, until the message is read. Another agent's message moves
  nothing.
- Antigravity's commands (`hub/acp_background.rs`): a `run_command` call still open past its
  declared `WaitMsBeforeAsync` is listed as a process, origin `auto_backgrounded`, until the call
  ends. Details under "Where the records come from".

Not built yet: `process/watch`, Codex's output and its
`thread/backgroundTerminals/list` at session load, and the per-session
resource valve. The valve was dropped from #20585 because it
read `ps` and `/proc`, and cmux-next never scans processes
(`plans/cmux-next/pty-holder.md` §4). It comes back without scanning in
cx-v9s8g. The NEXT GUI (op-next-launch) is built
on the wire contract in this document. The decision to stay on ACP and extend
it rather than fork is recorded in cmuxterm-hq#2014.

## Why acpmux owns it

ACP has no process entity:

- v1's client-side `terminal/*` methods are about to be removed (RFD #1346).
- v2's agent-owned `terminal_update` and `terminal_output_chunk` only display
  output (RFD #1679).
- Nothing in the spec, in an RFD or in an open PR lists processes, tails them
  or kills them. agentclientprotocol issue #1847 asks only for a status on tool
  calls that outlive their turn.
- The only working convention is JetBrains AIR's `async_task_*` updates and
  `_session/async_task/stop`, which the adapters send only to AIR clients.

So the registry is an acpmux extension: `_acpmux/*` methods and
notifications, as ACP's extensibility rules allow. Once it works for us, we
offer it upstream as an RFD.

## Model

The daemon keeps one record per process, with the session's record, so a
daemon restart lists them again:

```
Process {
  id            // acpmux's own id: "<sessionId>/<harness task id>"
  sessionId
  toolCallId    // the Bash / exec call that started it
  harness       // "claude" | "codex"
  command, cwd
  description?  // what the call says it does (Claude's Bash `description`)
  startedAt, endedAt?
  state         // running | exited | failed | killed | lost
  exitCode?, signal?
  reason?       // why it stopped: "person", "agent", "harness_exit";
                // later "budget_memory", "harness_time_limit"
  detail?       // the harness's own words on its end (Claude's summary)
  origin        // background | auto_backgrounded | user_backgrounded | daemon
                // (auto_backgrounded: Claude Code moved it at its timeout,
                // or acpmux did after five minutes in the foreground,
                // or two when the person's message waits; daemon: a task
                // the daemon runs, below)
  daemonTask?   // true for a task the daemon runs (`hub/bg_registry.rs`)
  outputBytes   // the output file's length when listed; null with no file
  outputFile?   // the file the harness writes its output to
  preview?      // {url, port}: the dev server it runs, while it runs
  stoppable?    // false: process/kill cannot stop it (an ACP agent's command); absent: it can
}
```

As built (#20724), `subagentSessionId` names the subagent whose call started
it, and a task id a later harness reuses gets `-2`, `-3`. Each change is
logged once as a mux `process_update` record, which is how a daemon rebuilds
the table.

`preview` is the local server a running process serves, so the chat can
offer it as a link (`hub/process_preview.rs`). When a process with an output
file runs, the daemon reads the file's last 64 KiB 0.5, 1.5, 3.5, 7.5, 15.5,
31.5 and 59.5 s after, strips its terminal escapes, and takes the loopback
URLs it names (`localhost:5173`, `127.0.0.1:3000`, `0.0.0.0:8080`; the
`cmux-local-url` crate the daemon's `terminal-ports` uses too), newest first.
The first whose port accepts a TCP connect on 127.0.0.1 or ::1 is logged as
`preview: {url, port}` in one `process_update`, and the checks stop; they
also stop once the process ends, and after the last. A wildcard host reads
`localhost`, and an API path (`/api`, `/v1`, `/graphql`, `/rpc`, `/health`)
reads `/`. A process that ends drops its preview. Only the chat's own output
files are read: no process scanning, no ports table. Codex names no output
file, so its processes have no preview.

`lost` means the process ended without anyone seeing how, for example when the
harness itself exited. Its last output is kept and its command is shown with
**Run again**.

## Where the records come from

**Claude Code** (stream-json):

- `task_started` / `task_updated` / `task_notification` for `task_type`
  `local_bash` and `local_monitor`. `local_agent` stays in the subagent model.
- `background_tasks_changed` carries the full live set, so a missed event is
  repaired on the next one.
- Output comes from tailing the `tasks/<id>.output` file Claude Code already
  writes, named by `output_file` on its task events. That file lives on the
  agent host's machine; the host runs on the daemon's machine, so the daemon
  reads it (peers are refused). Claude Code does not need to stream the
  output.
- To stop a task, acpmux sends Claude Code's `stop_task` control request.
- To move running work to the background (Ctrl-B), acpmux sends Claude
  Code's `background_tasks` control request (2.1.305): with `tool_use_id`
  only the task that tool call started, without it every foreground task,
  as Claude Code's own Ctrl-B does. Its answer carries `backgrounded`
  (Claude Code's SDK reads a missing one as true). The moved shells then
  come as task events like any other, and the translator gives the ones
  that were in the foreground at the request origin `user_backgrounded`.
  The hub waits 10 s for the answer and passes that wait to the translator
  (`timeoutMs`). The marks go again when the answer says nothing moved, when
  that wait ends unanswered, or when the turn ends first, so a shell Claude
  Code moves later on its own stays `auto_backgrounded`. A shell that already
  moved, or that another request moved or still waits on, keeps its mark: of
  two Ctrl-Bs close together, the second's `backgrounded: false` leaves the
  first's shell the person's.

**Codex** (`codex app-server`, through the `cmux-codex-acp` bridge):

- A `commandExecution` item whose `processId` is still running when the item
  completes, which is unified exec handing back a session id. As built, the
  bridge (`codex_app_server/background.rs`) watches the raw app-server lines
  beside the translator, which drops `processId`. An exec item with a
  `processId` is a background terminal when its `item/completed` still says
  `inProgress`, or when its turn completes (status `completed`) before the
  item does; a turn that was interrupted or failed hands nothing to the
  background. It is
  reported as a `background_task_update` (`toolCallId` the item id, `taskId`
  the `processId`, `origin` `background`), so the hub's registry folds it as
  it folds Claude's. A later `item/completed` ends it (`exited` or `failed`,
  with its `exitCode`).
- Codex starts no turn when a background terminal ends, so such an end (it
  exited or failed on its own: not killed, not lost) comes to the chat as a
  daemon task's does (`hub/harness_end_wake.rs`, cmux#66011): the bridge
  marks the update `endWakes` with `outputTail`, the last 4 KiB of its
  `aggregatedOutput`, and while no turn runs the hub sends an `acpmux`
  notice, prompt id `bg-done-codex-<processId>`, naming the command, its exit
  and its last 20 lines. One that went well waits five minutes in an idle
  chat's inbox (`OWN_END_HOLD_MS`); a failure wakes it at once. Before, an
  agent that ended its turn on a CI wait in a terminal never heard of it.
- At session load, `thread/backgroundTerminals/list` (experimental) rebuilds
  the set. Not built: the hub rebuilds from the session log, and a
  terminal left running at a daemon restart stays `running` until the
  bridge sees its end or the harness exits.
- Output comes from `item/commandExecution/outputDelta`. The bridge spools it
  to a file per process in the session's state directory.
- To stop a process, acpmux calls `thread/backgroundTerminals/terminate`
  `{threadId, processId}` (built), on the thread that runs it: a subagent's
  own thread (its `subagentSessionId`), else the chat's. The bridge sends it
  under its own request ids. `terminated: true` ends it `killed` by the
  person, and so does an item end that arrives before the answer. `false`
  (Codex no longer had it) refuses the kill with that error and ends the
  process `exited` with that detail.
- `process/tail` is Claude Code only for now (#20917): on a Codex process
  it is refused with invalid params "tail is Claude Code only for now".
- Codex caps a session at 64 unified-exec processes; that cap is compiled
  in.

**An agent that speaks ACP itself** (Antigravity's `agy acp`, `hub/acp_background.rs`):

- ACP has no process entity, so such an agent never says that a command went to the
  background. Antigravity's `run_command` declares how long it waits for the command in the
  foreground (`WaitMsBeforeAsync`, often 5000). A command that still runs at that time goes on as
  an Antigravity task (the model reads it with `manage_task`), and on the ACP connection the call
  stays `in_progress` with no update until the command exits.
- The hub follows each `execute` call that declares `WaitMsBeforeAsync`, and arms a timer at
  that wait plus one second. When the timer finds the call still open, the command went to the
  background: the hub logs a `background_task_update` `running` for the call (origin
  `auto_backgrounded`, `startedAt` the call's start, `command` its `CommandLine`, `description`
  its `toolSummary`, `stoppable: false`), as the translator logs one for Claude Code. A command
  that ends inside that second never shows. The call's end logs the process's end: `failed` for
  a failed call or a nonzero `rawOutput.exit_code`, else `completed`. After a daemon restart, the
  end of a call whose row still runs ends it too (the only rows with `stoppable: false`). A
  harness exit drops the followed calls; the registry ends their rows `lost`.
- The rule reads the call's input, not the harness's name, and never runs in a chat with its own
  bridge (Claude Code's translator, Codex's app-server): those chats see no change, also when one
  of their tools' inputs names the field.
- Such a process cannot be stopped one by one: ACP has no request for it, and acpmux walks no
  process tree. `process/kill` refuses it, and its record says `stoppable: false`. Stopping the
  turn ends it (Antigravity ends its open calls on a cancel). `process/tail` reads it empty: no
  output file is named.

**The daemon's own tasks** (`hub/bg_registry.rs`). acpmux's Bash hook rewrites
a Claude Code background shell, or a known-slow foreground command, into a
task the daemon runs (`bg_hook.rs`, `hub/bg_tasks.rs`), so Claude Code reports
no background shell for it. Such a task, and one an agent starts with
`bg_start`, is a row with `daemonTask: true` and origin `daemon`:
- `toolCallId` is the Bash call the hook rewrote (`--tool-call`, from the
  hook's `tool_use_id`); none for an MCP `bg_start`.
- Its folder (`bg/<sessionId>/`) is the truth. A start logs the running row;
  every task is watched, and its end (exit, stop, signal, a runner that died:
  `lost`) logs the ended row; a daemon start watches every task still
  running and logs its row; each `process/list` first checks every row it
  holds as running against the folder, so an end while no daemon ran never
  stays `running`, and gives a row to a task that runs with none. A row is
  logged only when it changed, and put in the table only once the log took
  it. Publishes are ordered per chat.
- A wait moved with its chat (`server/bg_rearm.rs`) runs again as a new task
  that keeps its call; the old task's row ends (`killed`, reason `moved`)
  and gives the call up.
- Its row's records are bookkeeping for the idle clock (`idle.rs`): they
  start no idle period, as the task keeps no chat awake.
- It outlives the harness and never keeps a chat awake: a harness exit loses
  none, and the idle checks count none.
- `process/kill` stops it through its runner (`bg_stop`), and refuses when
  it still runs after the stop; `process/tail` reads its spool (`bg_output`),
  in a Codex chat too.
- A workflow's machine task (a stable id with its claim) is no row: its
  workflow shows it.

**Fallback for any harness:** when the harness is gone, its holder signals
the harness's process group; nothing walks the process tree (cx-t2sqm.3
replaces `agent_host/tree.rs`'s `ps` walk).

## Wire

All requests are `_acpmux/*`. Like `_acpmux/kill`, they are local: the unix
socket and the local app may call them (the socket is the same-user trust
boundary), and Web and Peer connections are refused before routing, so a
process's command line and its kill never leave the machine.

| Message | Params | Result |
| --- | --- | --- |
| `_acpmux/process/list` (request, built) | `{sessionId?, limit?, cursor?, recent?, endedWithin?, calls?}`. With `recent` (at most 1,000; `sessionId` required, no `limit` or `cursor`), every process of the chat still running, however old, the `recent` that ended last (by their end, not their start) and, with `endedWithin`, every one that ended in the last `endedWithin` ms, in one reply: what the agent pane holds while no list of the whole history shows (a chat of 56,000 shells gave its page 66 MB). With `calls` (1 to 1,000 tool call ids; `sessionId` required, nothing else), the processes those calls started, however old: the pane reads them for the calls its transcript and a subagent view show, so its counts and tray stay the whole history's. With `limit`, `sessionId` is required, `cursor` is the previous page's `nextCursor`, and the limit is capped at 1,000. Without `limit`, the newest processes that fit one reply (1 MiB, `rpc::REPLY_PAGE_BYTES`), of one chat or of every chat. A client that needs every process of a chat (to stop them all, or to find an older one) pages with `limit` and `cursor`: the Chief's `running_processes` and `acpmux process list --session`/`show` do. | Unpaged: `{processes: [Process], omitted?: number}`, oldest first, with `omitted` saying how many older processes were left out. Paged: `{processes: [Process], nextCursor: string|null}`, each page also cut to fit 1 MiB. Recent: as unpaged, with `recent` echoed (an older acpmux ignores the key and answers unpaged), `omitted` counting every process left out and, while an ended one is, `endedBefore`: every ended row kept ended at or after it, every one left out before it (ties stay together; a reply cut to size drops whole ends, the first to end first, never a running one; when the running ones alone do not fit, the read is refused with `message.too_large` and the client pages instead). A process ends once, so a client tells a later record of a left-out process by its end alone. Calls: `{processes: [Process], answered: number}`, in start order, `answered` saying how many of the calls (at least one) it answers; the client asks again for the rest. A record too large on its own goes as a stub that keeps the process's identity and state, with `omitted` set. |
| `_acpmux/process/tail` (request, built) | `{processId, fromByte?, maxBytes?}` (default: the last 64 KiB; at most 1 MiB) | `{data (base64), fromByte, nextByte, eof}`; `eof`: the process ended and `nextByte` is the file's end; a missing file is empty data |
| `_acpmux/process/watch` (request) | `{processId}` | `{}`; then `_acpmux/process/output` notifications `{processId, data (base64), atByte}`, the same shape as v2's `terminal_output_chunk`, until `unwatch` or the process ends |
| `_acpmux/process/kill` (request, built) | `{processId, sessionId?, signal?: "term" \| "kill"}`; a named `sessionId` must be the process's chat (the agent pane names it, and its host allows only a chat in the pane's scope) | `{}`; the outcome arrives as a `process_update` |
| `_acpmux/process/background` (request, built) | `{sessionId, toolCallId?}` (none: every foreground task) | `{backgrounded: bool}`; false when no turn runs or nothing ran in the foreground. Claude Code (a claude-stdio harness, whatever its name) only: any other chat is refused with invalid params (Codex moves long commands to the background itself). Every session summary says which chats it takes (`backgroundsWork`). Claude Code's error is the request's error. What moved arrives as `process_update`s, origin `user_backgrounded` |
| `_acpmux/process/census` (request, built) | `{callerSession?}`: the asker's session id, whose processes read owner `yours` instead of `live` and are never `orphaned` or a `gc` candidate, as `acpmux ps` run in that session reads them | What `acpmux ps --json` prints, built by the same code (`cli/process_census.rs`): `{product, home, summary, processes: [{pid, kind, owner, ownerPid, sessionId, sessionName, sessionStatus, state, reason, argv, ...}], state: {daemon, hostRecords, unreadableHostRecords, strayLiveLocks}, gc: {candidates, refused}}`. Each owner comes from the process's own environment and its agent host's live lock, never its command line; `state` is `in-use`, `idle`, `orphaned` (only these are `gc` candidates) or `unknown`. Session status is the daemon's own (`gone`: it has no such session). A census too large for one reply has its longest `argv` cut (8 arguments of 256 bytes each, then `"... (N bytes omitted)"`, counted in `omitted`); one that still does not fit is refused (`census.too_large`): run `acpmux ps --json`. Read-only; capability `process-census-v1` |
| `_acpmux/process_update` (notification, built) | `{process: Process}` | |

If a recent list's running rows cannot all fit its reply budget, or one row's identity cannot fit
even as a stub, the request fails with `message.too_large`; it never reports a partial running set
as a successful recent list. The agent pane then uses its existing `limit`/`cursor` fallback.
Each fallback reply stays bounded, but the client reads and temporarily retains the full history
before its registry keeps only running rows and the recent ended window. This preserves running
process visibility; it does not provide history-independent heap or wire cost on that overflow path.
The regression detectors are `a_recent_reply_refuses_running_rows_that_only_fit_individually`,
`a_recent_reply_keeps_every_running_row_when_ended_rows_exceed_the_budget`, and
`a_recent_reply_refuses_a_running_identity_that_cannot_fit_as_a_stub` in
`src/hub/processes_page_tests.rs`.

**Migration:**

- `process_update` replaces the non-spec `background_task_update` session
  update. Both are sent now (#20724); the old one is dropped once the GUI
  reads `process_update`. A shell left running at Claude's exit keeps its
  update unchanged and adds `_meta.acpmux.endedBy: "harness_exit"`.
- Clients that declare JetBrains AIR's `asyncTasks` capability also get the
  lifecycle as `async_task_*`, and may stop a process with
  `_session/async_task/stop`.

## Lifetime

| Event | Behavior |
| --- | --- |
| Turn end | Keeps running. |
| Chat closed, no client attached | Keeps running: a running process blocks the idle reap. |
| Over the session's memory budget (cx-v9s8g) | Enforced by the kernel, not by acpmux measuring: on Linux the session's cgroup scope (`MemoryMax`); `killed`, reason `budget_memory`. |
| Over the CPU budget (cx-v9s8g) | Lower priority, not killed: the cgroup's `CPUWeight` on Linux, `setpriority(PRIO_PGRP)` (the agent tier's nice) on macOS; background class only from the `dynamic` controller, while the Mac is contended (below). |
| Start (macOS) | The agent host and its harness start at the daemon's CPU class, with no utility clamp (disk I/O stays at utility) (W6, 2026-11-12: at load 125 to 256 a start under the clamp waited 10 to 82 s, and one used 1.8 s of CPU in 90 s). The harness starts at normal CPU class: a start has a deadline, and at background class a busy disk can hold it past that deadline (2026-10-30: a harness at background class used under 1 s of CPU in 90 s of trust-settings reads). The daemon also clears a background class that another process set, right after the spawn. Once the session's start is over (`initialize` and `session/new` or `session/load` answered), the harness and its process group (its MCP servers, a launcher's agent) go to the agent tier's nice (+11, the clamp's priority), with normal disk I/O, whatever the class. A start that still fails at background class is retried once, and a start that misses its deadline names its agent process's pid, class, run time, CPU time and running threads. |
| Running (macOS), class `dynamic` (the default since 2026-12-02) | Background CPU class (`PRIO_DARWIN_BG`: efficiency cores only, throttled disk I/O) only while the Mac is contended, never for good (`cpu_class/pressure.rs`, `hub/cpu_pressure.rs`). Leo, 2026-11-25: "lucas ran into slow stuff on the desktop gui app with claude bc he was at relatively high cpu and agents' tool calls ran at background priority and stuff so it took like 87 minutes to do things... and then even when his cpu went down to 80% the background priority stayed". Leo, 2026-12-02: "we ought to have more dynamic stuff", so it is the default when nothing names a class. While a `dynamic` session has a turn running (or is still demoted), every second the daemon reads how late a user-interactive thread (the GUI main thread's QoS) wakes from a 10 ms sleep and how busy the CPUs are. After 3 seconds in a row with the CPUs at 90% or more and that thread 2 ms or more late, every `dynamic` session's harness and every process it already started (its tree, read one parent at a time with `proc_listchildpids`, at most 1,024) go to background class, again each second while it lasts. After 3 seconds in a row under 85% busy or under 0.5 ms late they all come back (`setpriority(..., 0)`). A demotion within 30 s of the last promotion doubles the clear seconds the next promotion needs, up to 30; after a calm spell it starts at 3 again. No reading demotes nothing. A person's own turn keeps its harness and tools at normal class until its first token, thought, or tool result arrives; after that, it may yield under pressure, while a background lane can yield immediately. Each change is a `cpu class:` line in the daemon log; `acpmux session info` shows `cpu:` (its class, the one it runs at now, the time it spent demoted in how many spells, whether the person waits on it) and `--json` the `cpuClass` object. With `dynamic` chats idle (no turn, none demoted) the daemon does not sample; it looks for a started turn every 5 s, and a person's own prompt wakes it at once. `ACPMUX_CPU_PRESSURE=off` on the daemon keeps every `dynamic` session at normal class; `ACPMUX_SESSION_CPU_CLASS=normal` (or config `session.cpuClass`) opts a session or the daemon out. The default flip itself is behind `ACPMUX_DYNAMIC_CPU_DEFAULT` (on; `0` on the daemon gives sessions that name no class `normal` again) until it is tested on a real device. |
| Running (macOS), classes `background` and `normal` | `background` (by name only) puts the harness and every process it already started in background class once its start is over, for good, as before; every process it starts after that inherits it. `normal` (opt-in since 2026-12-02, the default before) never takes background class. A Claude Code profile whose `argv` does not start with `claude` is a launcher and defaults to `normal`, because it can carry the agent's stream (`sr2 claude` relays it), and so does a Codex `app-server` (its TLS failed at background class). The class, first set wins: a profile's env `ACPMUX_SESSION_CPU_CLASS`, the daemon's env, config `session.cpuClass` (`acpmux config --set session.cpu_class=normal`), each `dynamic`, `background` or `normal`. |
| A background task's process tree (macOS) | Runs as a shell in a terminal runs, as in cmux classic: the daemon's CPU priority (never above nice 0) and the default disk tier, with no utility QoS clamp (`qos.rs`, `Tier::Agent`). Until 2026-11-27 the runner re-executed itself under the utility clamp (priority 20, inherited by every process the task starts) with its disk I/O at `IOPOL_UTILITY`, and on a busy Mac a tagged build it ran took 21 to 41 minutes. `ACPMUX_QOS=background` on the daemon still puts tasks in background class; Linux keeps nice +5. |
| Harness time limit (Claude's `timeout`; acpmux lifts the ceiling to about 24.8 days) | `killed`, reason `harness_time_limit`. |
| Daemon restart | Keeps running (the agent host owns the harness); the list is rebuilt from the `process_update` records. A process still `running` there stays so until its harness reports its end. |
| Harness or host exit, app update relaunch | `lost` (built), with the last output kept and Run again offered. A real reattach needs Claude Code's background sessions (`claude agents`, 2.1.196); evaluated separately. |
| Quit cmux | Open question (below). |

## Client contract for the GUI (op-next-launch)

- **Running row:** a background call's tool row becomes a live row showing
  the command, elapsed time, last output line, **Tail** and **Stop**. It
  replaces the end-only `BackgroundTaskNote`.
- **Composer chip:** "N running" opens the session's list.
- **Sidebar:** a chat row shows a running process even when no turn runs.
- **Slash commands:** `/ps` and `/stop` (the names Codex uses) map to list
  and kill.
- **Ctrl-B:** while a Claude Code turn runs, Ctrl-B in the chat sends
  `process/background {sessionId}`, as Ctrl-B does in Claude Code itself; a
  running tool row's own button may name its `toolCallId`. On
  `backgrounded: true` the turn goes on and the moved work shows up as
  running rows (origin `user_backgrounded`); `false` means nothing ran in
  the foreground. Offer it only where the chat's session summary says
  `backgroundsWork` (a Claude Code chat whatever its harness is named, the
  `cmux` model router's profile too), never by the harness's name; other
  harnesses are refused. The CLI is `acpmux process background SESSION [--tool-call ID]`.
- **SHOW LEO:** a new visual, so it is shown to Leo before merging.

## Tests (behavior, at the hub boundary)

- Built (`tests/hub_integration/processes.rs`): the fake Claude reports a
  background task, a subagent's included; `process/list` shows it running;
  `process/kill` sends `stop_task`, after which a `process_update` says
  `killed` by the person; a harness exit marks running processes `lost`; Web
  and Peer connections are refused; `process/tail` returns the output file's
  bytes, pages with `fromByte`/`maxBytes`, says `eof` after the shell ends,
  reads a missing file as empty, and refuses unknown ids;
  `process/background` sends `background_tasks` with and without
  `tool_use_id`, answers Claude Code's `backgrounded`, lists the moved shell
  `user_backgrounded`, answers false with no turn running without asking,
  turns Claude Code's refusal into an error, leaves no mark when Claude Code
  never answers or the turn ends first, keeps the first of two requests'
  shell the person's when the second answers false, and refuses a chat of another
  agent (Codex too, in `codex_processes.rs`) and Web and Peer connections.
  A chat's summary says `backgroundsWork` by its harness's kind: the
  `cmux` router profile (claude-stdio) yes, and Ctrl-B moves its work; an
  ACP agent named `claude-acp` no, and it is refused.
- To build: after a daemon restart an adopted host's processes are listed
  again.
- Built (`tests/hub_integration/codex_processes.rs`, the fake Codex
  app-server): an exec item left open at its turn's end, or completed while
  its process runs, is listed `running` with harness `codex`; one that exits
  keeps its exit code; `process/kill` calls
  `thread/backgroundTerminals/terminate` and the process ends `killed` by
  the person, once, also when Codex ends the item before answering; a
  subagent's terminal is terminated on its own thread; a terminal Codex no
  longer has is refused and ended; an interrupted turn lists nothing; the
  app-server's exit marks it `lost`; `process/tail` on one is refused; a
  wait that fails after its turn wakes the chat once with its output, and a
  killed one wakes nothing.

## Open questions

- Should quitting cmux leave background processes running? Restore-everything
  argues for leaving them and marking `lost` only those that really died.
- Interactive stdin (Codex `write_stdin`; Claude Code has none): out of scope
  for this design; tail and kill cover servers and watchers.
- Decided (coordinator, 2026-10-14): `process/list` stays symmetric with
  `_acpmux/kill`, with no `hub/person.rs` change. A person-only list across
  all chats is bead cx-r6tvw.
