# optchat-chief

An OptChat Chief for cmux-next Home. It keeps the brain-host contract of
`mux/host` (so the app needs no changes) and replaces the long-lived `mux`
acpmux session with the turn loop of Victor Taelin's OptChat spec: every human
message is logged into one endless OptChat memory, and every turn is a fresh
model call that reads the memory's view (about 128 KB of one-line summaries of
the whole chat, with recent messages kept verbatim) plus the new messages.
Chief builds summaries in the background. You can choose a separate
[compactor](#compactor-routes) in Home without changing the model you talk to.

Two engines run a turn (`OPTCHAT_CHIEF_ENGINE`):

- `native`: the host's own Messages API loop with `bash`, the text
  editor, `zoom` and `date`. It is the engine that keeps sections 7 and 8
  whole: three cache breakpoints in the view plus the request end, model
  output resent verbatim and tool results capped at CAP.
- `acpmux` (default): the Chief on local ACP only. Each turn is a fresh
  acpmux session of the Chief's harness, named `optchat-<home id>-<first
  id>`. Summaries normally use a session too. The Morph Ultra text route
  below sends the memory request directly to the configured provider. The
  harness is one setting (`OPTCHAT_CHIEF_HARNESS`). By default it is
  acpmux's own Claude Code adapter (`claude_stdio`) running `claude`, the
  user's own login. claude-sr (the subrouter pool) only when set; codex
  or any acpmux harness also work.
  Claude Code's Task/Agent subagents are denied (their steps would be
  logged as the Chief's); `chief agents` starts agents instead. So are
  AskUserQuestion, EnterPlanMode and ExitPlanMode: acpmux keeps those for a
  human under every policy, and nobody answers them in a turn.

A message sent while a turn works is steered into it at once (user
2026-10-21: "we need to immediately interrupt and steer"; it replaces the
2026-10-09 "a message never stops a turn"). A message never kills a tool
call that runs (issue 74440: a cut `gh issue create` had filed its issue
and the next turn filed it again). When a person's message cannot go in now
(acpmux refuses the steer), the turn is stopped once no tool call runs.
When Claude Code has not read it within `OPTCHAT_STEER_DEADLINE_SECONDS`
(default 3; 0 waits for the next tool boundary), the running call first
moves to the background; when it cannot move, the message waits for the
call's end, where Claude Code reads it and the same turn answers it, and a
long think with no call running is stopped at once. A stopped turn's end
posts nothing and the next turn starts with the message. The host never posts a
message of its own about it (the old front desk receipt "Got it. The Chief
is busy with a turn ..." is gone: "no fake messages"). On the acpmux engine the brain steers the message into the running
session (`brain/steer.rs`): acpmux's Claude Code adapter writes it to
claude's stdin, where Claude Code reads it at its next tool boundary
(`--replay-user-messages` confirms it), and codex-acp takes it as a steer;
the turn's one reply answers it too. Every message is sent at once, in
order, and logged as `user` where it arrived: when Claude Code read it, and
at once on codex-acp (which answers a steer only at the turn's end). A
message too big to go in whole (over the view's 128,000 bytes or 20 images)
is not steered. When the turn cannot take it (its session has not started,
an item of another conversation is ahead, or acpmux refuses a report's
steer), the message waits at the head of the queue and the next turn starts
the moment this one ends. The native engine delivers it after the next tool results,
or the next turn takes it. Messages that arrive while a turn waits for
settle go into that same call. Subagent reports
are steered the same way but never stop a turn.

The owner's Stop (`chief.stop`) asks for cancellation immediately, even
when a tool is running. The host records `owner_stopped` on cancellation
and suppresses the generic turn failure and automatic replay. A tool
might have completed a side effect before it received the cancellation.
Check its result before repeating it. The Chief's own `stop` tool ends
its reply normally.

## Every person message gets a reply

User 2026-10-21: "make every user message in the Chief DM get a reply,
guaranteed." The reply ledger (`src/brain/reply_ledger.rs`,
`HostState::awaiting`) holds each person message of the Chief conversation
from the moment it is queued until the owner takes a post that answers it: a
reply that names it (`answers`, `reply_to`), or any text the Chief posts once
a turn has seen it (a `send`). The ledger is saved with the host state, so a
host crash, a restart, or a cloud VM deleted mid-turn keeps it (a restarted
host checks again after the longest wait, after its resume turn), and the mux
ack of a cloud wake waits until the ledger is empty, so the queue delivers
the wake again to the next host.

Ways a message used to end with no reply, and what happens now:

- The turn ends with `NO_REPLY`, or with `stop` and nothing sent: refused for
  a person message of the Chief conversation (channels keep `NO_REPLY`).
- The turn fails, times out, or is cut (acpmux lost, an upstream error past
  `MAX_CUTS`): the failure text posts as before; when nothing posts, the
  message waits for a retry.

A turn an error a retry may clear ends is cut, not failed, and runs again on
the resume note (`brain/turns.rs` `cut_kind`, issue 25577): the classes a
subagent auto-resumes on (`auto_resume::classify_error`: 429 and rate
limits, 500, 502, 503, 504, 529, overloaded) run again after
`UPSTREAM_RESUME_BACKOFF` (15 s, 45 s, 120 s); a network error (DNS, a
dropped connection, `fetch failed`, the Mac offline) waits until the model
endpoint answers (`auto_resume::wait_online`, every 30 s, at most 6 h) and
then runs again no sooner than that backoff. A person's message starts the
turn at once. At most `MAX_CUTS` (3) cuts in a row; a usage limit is never
cut. A cut turn's resume is saved with the host state, so a host that quits
while it waits (Cmd+Q, an update) runs the task again when it starts. Tests:
`tests/chief_turn_retry.rs`.
- The owner refuses the reply post (any reject other than `agent_rate`,
  which retries on its own): the message waits for a retry.
- The host dies before the reply posts: the ledger survives the restart.

A message left unanswered gets a check after 5 s, 30 s and 120 s
(`REPLY_RETRY_WAITS`). When no turn runs, the check starts a retry turn on
a `[no reply]` note that names the messages, says why, and forbids
`NO_REPLY`. After `MAX_REPLY_TRIES` (3) retries the host posts a short
failure note in the message's thread ("I could not answer your message ...
Please send it again.") and logs a note so the next turn does not answer it
again. Only the owner's stop (chief.stop) and a retraction close a message
with no post. Explicit `chief.continue` reopens the last stopped batch, and
`chief.retry` reopens a named owner message; neither resubmits that message.

Home (cmux-next, `ChiefReplyWatchdog`) shows a notice in the local Chief
conversation when the person's last message has had no reply for 2 minutes,
from the conversation head alone, so it also covers a host that is down.

## Several Chiefs and channels

One host is one Chief (`src/membership.rs`). Several Chiefs on one owner run
one host each, with their own `MUX_HOME`, acpmux home, participant id
(`OPTCHAT_CHIEF_PARTICIPANT`) and token (`conversation-agent-token` for that
id). With `OPTCHAT_GROUP_WAKE` set, a person's message in another local
conversation the Chief takes part in is a wake of that conversation, read and
answered as a cloud wake is (`brain/side.rs`); another Chief's message wakes
it too (never its own; other agents never do). Loop guard: the owner's
per-thread budget (`cmux_conversation::MAX_AGENT_TURNS`, 6): in a
conversation with two or more agents, at most 6 agent texts in one thread
(the replies of one root, or the top level) since a person's text in that
thread (the person's own Chief chat, with one agent, has no cap); the owner refuses more (`agent_budget`), and a
Chief pre-checks it from the messages it read (`thread_agent_streak` on the
thread its reply goes into) so it stays quiet instead of running that turn.
A person's text resets its own thread only. The outbox drops a refused
message (it never loops) but keeps the refusal for the Chief: `send` answers
an error ("refused by the conversation, nothing was posted (agent_budget)")
when the owner refuses it at once, `outcome: queued` while it still waits in
the outbox (the gap, an upload, link previews), and `outcome: done. sent`
only when the owner took it; a later refusal (a queued send, a turn reply)
is told on the Chief's next `send`. An `agent_budget` refusal in the Chief's
conversation also starts the hold (`brain/budget_hold.rs`): while the guard
refuses, `stop` and `sleep` are not refused for untold landed work, and the
`[untold]` and `[no text]` notes wait instead of starting turns that could post
nothing. The person's next message ends the hold, and its turn carries a
`<held-news>` block naming the owed outcomes and silent starts; a Chief message
the owner takes ends it too. A page shows "Chiefs paused" for
a thread when `thread_agent_streak` of its newest messages is at the budget. `every` adds a constant
"Channels" paragraph to the system prompt: the Chief acts on its own when a
message concerns its role, and a reply of exactly `NO_REPLY` posts nothing.
In a conversation of more than two participants the reply goes into the
thread of the message it answers (`reply_to` that message, `thread_root` its
root, else the message itself). The local owner has no wake queue: a side
conversation's messages that arrive while the host is down are not read after
the restart. Behavior test: `tests/channels_daemon.rs` (real daemon).

## Pure Rust over ACP

The Chief's own path is Rust end to end, checked 2026-10-05:

```
cmux-next app (Swift) --starts--> optchat-chief host (Rust)
optchat-chief --JSON-RPC over $ACPMUX_SOCKET--> acpmux daemon (Rust, cmux-tui/crates/acpmux)
acpmux --claude_stdio (Rust adapter)--> sr claude proxy (native subrouter client) --> claude -p (Node)
acpmux --codex harness--> codex-acp (Rust)
optchat-chief --cmux-sdk (Rust)--> session daemon (Rust); --tools.sock--> optchat-chief mcp (Rust)
```

No TypeScript or Node runs in our code on this path: turns, the compactor,
`spawn`/`tell`, the memory tools and the trace are this crate. The agent CLI
itself may be Node (Claude Code is). Two non-Rust hops remain and are not
TypeScript: `$MUX_HOME/optchat/bin/chief` is a 3-line `/bin/sh` launcher that
`exec`s this binary with the host's env baked in, and the agent tab that shows
a subagent's chat in cmux is the app's React page (UI only; it attaches to the
acpmux session, it is not on the model path). `mux/host` (TypeScript, Bun) is
not used when the app runs the bundled `optchat-chief`.

## Subagents (section 9)

The Chief's tools are `zoom`, `date`, `spawn(tasks)` and `tell(id, message)`,
all served by the host on `optchat/tools.sock` (the `optchat` MCP server on a
Claude harness, `chief spawn|tell|zoom|date` on any other).

- `spawn` in a turn takes that turn's view and its new messages at once
  (no wait for the compactor to summarize the turn's own tool calls:
  parity timing 2026-10-09, the settle took 7.2 s of an 8.7 s spawn);
  outside a turn it waits for settle (at most 1 s, as a turn does),
  renders the view with recent previews, and starts one acpmux session per
  task on `OPTCHAT_SUBAGENT_HARNESS` (default the Chief's), named
  `optchat-sub-<home id>-a<N>`, in the `cwd` it was given (`~` is the host's
  home; a directory that does not exist on the host is reported and
  `optchat/subagent/` is used, which is also the default), with the required preset
  `optchat-sub-<home id>`. Tags: `mux.parent=optchat-chief:<home id>`,
  `optchat.spawn=s<N>`, `optchat.subagent=a<N>`; never `cmux.chief`. It answers
  the ids at once (ids are unique per home, kept in host.json).
- `spawn` takes an optional `effort` (low, medium, high, xhigh, max): how
  hard its subagents think; by default the calling turn's effort.
- `cloud_workspace {title, size?, machine?}` (`optchat-chief cloud-workspace
  [--size S] [--machine machine:ID] "title"`, `src/cloud_workspace.rs`) starts a
  cmux Cloud workspace for a task through the app's control socket
  (`CMUX_SOCKET_PATH`): `cloudListMachines`, then `newCloudMachine {name}` (the
  title lowercased with dashes), which makes the machine and opens its first
  workspace in the sidebar under the machine; with `machine` it runs
  `newCloudWorkspace` on that machine instead (keyed, so a retry never opens a
  second one). The runs are `script` origin: the app's rules for an agent's
  create apply (on a paid plan it makes the machine at once), so the Chief calls
  it only for a machine the person asked for. A machine of that name, or a create
  of that name the list's `creating` still shows, is answered, never made again;
  an app without `creating` gets the names this host asked for, held 20 minutes.
  It rides on the `spawn` grant and runs only in the owner's turn; subagents do
  not have it; a host with no app answers that it has none.
- First message: the view at spawn time (one block per cached piece), then
  `Your task:\n\n<task>`. System prompt: section 9's subagent prompt (agent
  renamed Chief), VIEW_DOC, a short cmux section, then the person profile
  and the user's AGENTS.md
  (the preset's `systemPrompt` on Claude; CLAUDE.md when acpmux takes none;
  AGENTS.md on other harnesses).
- `zoom("a<N>")` (`chief zoom a<N> [AT]`) gives a subagent's whole chat from
  its acpmux session, one `i|kind: text` line per entry (its task and later
  prompts as `user`, replies `talk`, tool calls `tool`, results `echo`; never
  the view it got), in pages of 30,000 characters that say where to go on.
  Every report in the Chief log ends with `Full chat: zoom("a<N>")`.
  Subagents may zoom a subagent too.
- A finished result no Chief post told is posted by the host once its
  batching window passes (`brain/outcome_ledger.rs`): one message, one line
  per subagent, `a<N> (title): what happened`, from its report, else its
  kept last report, else its plain state. It never shows the log's `zoom`
  footer, never posts an empty line, and skips a subagent a Chief post
  already told or that runs again.
- Before it starts a subagent in its own subagent directory, the host
  records that folder as trusted in acpmux (`acp.trust.set`, level
  trusted), so the user's first message in the subagent's pane is not held
  behind "trust this folder". A spawn's `cwd` (a folder of the user's) is
  never trusted by the host: its pane asks as usual.
- Subagents get `zoom` and `date` only (`optchat-chief mcp --role subagent`;
  `chief` refuses spawn/tell under `OPTCHAT_SUBAGENT=1`, and the socket refuses
  them from a subagent). Their tool calls stay in their own session.
- Each subagent gets its own ordinary cmux workspace named from the task's
  short title (never `a<N> · <task>`). Its selected tab is the agent chat on
  the SAME acpmux session (app action `agent.openSessionWorkspace` over
  `CMUX_SOCKET_PATH`, with a key chosen by the host). The user watches it live
  in the left sidebar and can write to it; that input is a normal user message
  to the subagent and shows in the trace as `subagent.input`. The workspace
  stays named and stays open when the subagent finishes; there is no checkmark,
  hidden workspace, or close-on-finish switch. Closing the workspace or tab
  only detaches; the session is never killed by the host.
- Subagent workspaces always live in the Chief's own owner daemon (the
  host's `--daemon-socket`), also when the app started the Chief (hq-6d
  2026-10-09): one place, and they outlive the app. Before, the app's
  session took them while the app ran (E17's TargetWorkspaces switch). The
  app shows that owner daemon as a machine row named after the
  Chief, on the paired-server path (`ServerReach.localChief`, route `unix`
  to the owner's socket), signed in or not, so the workspaces appear when
  the app opens. Every subagent
  tab's host is `chief:<home id>`: the app attaches it to the Chief home's
  acpmux. A Chief turn starts subagents only with `spawn`: Claude Code's
  Task/Agent tools are not in `TURN_TOOLS`, and codex turns run with
  `features.multi_agent = false` (harness.rs guard test).
- A host with no app (`CMUX_SOCKET_PATH` unset) and a cloud install (the
  always-on brain on a server) makes each workspace in its OWN session
  daemon instead (`DaemonWorkspaces`: `create-workspace` by key, then
  `new-conversation-tab {workspace}` with `agent_session {host:
  install:<id>, host_name, session, harness}`, the chat as its only tab and no
  shell). The
  subagent runs on that machine, so its workspace belongs to that machine's
  session (data-model.md 1.2); an app shows it while connected to that
  session, and an app on another machine shows the chat tab as running on
  that host until it can attach to that host's acpmux.
- The spawn answer says, per subagent, the workspace it got and where it
  lives (`workspace "task" in the cmux app on this Mac`), or `no cmux
  workspace (<why>)`: no app socket or the open failed. The Chief is told to
  repeat only that. Before 2026-10-06 the answer
  always said "each in its own cmux workspace", and a headless brain without
  an app socket told the user about workspaces that did not exist.
- Each subagent's report (its last reply) reaches the chat as its own `user`
  message, `[a<N>] report`, when it finishes a turn; the Chief never waits for
  the other subagents of its spawn. A report starts a turn when Chief is
  idle. On acpmux, Chief tries to steer the report into a running turn.
  If the harness refuses it, the report waits for the next turn. The native
  engine delivers it at the next tool boundary. Reports queued while the Chief is busy go
  into one turn. A run the user stopped (stop in its pane, `session/cancel`)
  reports `[a<N>] (stopped by the user) ...` quietly: the next turn logs it,
  and it starts no turn. A subagent that runs again later (a `tell`, the user
  writing in its chat) reports again when it finishes.

- The machine limits local subagents at work (src/machine_limits.rs): at most
  `max(2, min(2 x cores, RAM GiB / 2))` (24 on a 15-core, 48 GB Mac), and while
  the machine is over budget (CPUs >= 90% busy, or memory pressure warn or
  critical) no new one starts past those at work (at least 2). Over it a
  subagent is queued with its place in line (`a5: queued, #2 in line`), never
  refused, and starts when a slot frees or the machine has room (checked every
  60 s). `OPTCHAT_MACHINE_HELPERS=N` sets the ceiling, `0` lifts the machine
  limit; an explicit cap below wins over it.
- Otherwise at most four subagents work at once by default; `OPTCHAT_MAX_LIVE_SUBAGENTS=N`
  changes that (one spawn takes at most 8 tasks, and one Chief turn may start at most 8 across its calls). A spawn
  over the cap answers `a<N>: queued`, naming the cap's source (`control cap N`,
  the env or the default) and that `control cap 0` removes it; a queued subagent starts, with the view
  of that moment and its task, when another finishes. Its record keeps its
  task, directory, effort and floor, so a host that restarts still starts it
  (a record from before launches were saved takes its task from the spawn
  call in the log, and the floor of that moment).
- A turn whose subagents are at work gets `Subagents at work now: a1, a3.`
  after the view, before its new messages (never logged), with a line that
  their tasks are not done until each reports, so the Chief never reports a
  task finished while its subagent still runs; its reply also carries those
  messages as `answers_pending`.
- `chief.stop` stops only the running turn; subagents at work and queued
  ones go on. It answers `{"stopped": bool}`. The Chief's own `stop` tool
  (`{"tool": "stop", "end_turn": true}` on the tools socket, or any call from
  a turn session) only ends its turn and is never taken for `chief.stop`.
  `chief.stop {name: "a3"}` stops only that subagent (`session/cancel`; its
  report comes quiet) and answers the note `Stopped by the user: a3.`; the
  turn and the other subagents go on. A stopped or cancelled subagent is not
  at work any more, even when its session never ends the turn: its slot frees
  at once.
- `chief.continue` reopens the person messages the last owner Stop closed and
  starts one turn with a `[continue]` note. It returns `{"continued": true}`;
  with no stopped turn it returns `{"continued": false}` and starts nothing.
  A stopped turn can continue even when it already answered its person messages.
  The stopped batch expires on the next person message or turn. A running turn
  returns `{"continued": false, "reason": "busy"}`. Home offers Continue in the
  Stop button's place after an accepted Stop.
- `chief.retry {message: "ID"}` reopens and re-answers that owner's message in
  this Chief conversation, with a `[retry]` note naming it. Existing replies
  stay in the conversation. It returns `{"retried": true}`, or
  `{"retried": false, "reason": "busy"}` while a turn runs or waits to start.
  Unknown, retracted, other-person and other-conversation messages are refused
  with `reason: "invalid_message"`; a disconnected conversation owner returns
  `reason: "unavailable"`. Home's Retry Reply menu action on delivered own
  messages uses this method; Not Delivered's Try Again still retries sending.
  Both methods use the same owner-only daemon control boundary as `chief.stop`.
- A subagent prompt the harness fails ends that run with `[a<N>] (failed:
  <error>)`, never a subagent that waits forever.

- A codex Chief's isolated turns run on the Chief's own `CODEX_HOME`
  (`optchat/turn-codex`: the user's routing and model keys, the sign-in
  linked, no user MCP servers, hooks, plugins or skills, and
  `features.multi_agent = false`), so `chief spawn` is its only way to start
  a subagent, as `TURN_TOOLS` leaves a Claude turn no Task tool.

`tell` to a running subagent is steered into its session and sent now
(acpmux steer with `steerNow`, 2026-10-26): acpmux stops the agent's current
step, as the Send now button in its chat does, so it reads the message at
once and its turn goes on; a running subagent or background shell is never
stopped for it. The chat in the subagent's workspace is that same session,
so the message shows there live as the Chief's (`optchat-tell:` prompt id).
A peer's message and `queue: true` wait for the step. The run's report
answers it. A session that cannot steer is interrupted and takes it as its
next prompt (tell-interrupt-DESIGN.md).
A subagent's first message carries no cache mark of ours, and all of a
spawn's subagents start at once: Claude Code marks its two system blocks and
the last two messages of every later request in a session, the API takes at
most 4 marks, and a subagent's long tool loop needs Claude Code's own rolling
marks (decision 2026-10-08; see Cache marks and TTL).

### Subagent control (2026-10-19)

- `tell(id, message, key?)` never fails for a known subagent. One with no
  session yet, whose task is not sent yet, or that is paused keeps the
  message in its saved inbox (`SubRecord.inbox`, host.json), delivered in
  order after its task; a queued one gets it appended to its task. The
  answer says `outcome: queued` or `outcome: done`, and a note tells the
  Chief when the inbox is delivered. A repeat of `key` is `outcome: noop`.
- `control(action, id?, message?, option?, n?)` (`chief control ...`), every
  answer `outcome: done|queued|noop|refused`, a repeat a noop:
  `status [id]` (queued, starting, running, waiting-on-permission, stuck,
  idle, stopped, failed, paused, cancelled; elapsed, last output, prompt,
  inbox), `interrupt id [message]` (`session/cancel`; the cut run reports
  nothing when a message follows, the message is its next prompt),
  `answer id OPTION|deny` (its pending prompt; acpmux takes an allow only
  from the person's app, so a refusal says to deny, steer or ask the user),
  `pause id` / `resume id [message]` (no auto-resume while paused),
  `cancel id`, `restart id [message]` (same session), `priority id`,
  `cap n` (the live cap now, 0 none; saved as `live_cap`, so it outlives a
  restart; a cap is opt-in, set only when the user asks for one).
- Pushed to the Chief: a prompt with its option ids and the approve policy
  (safe steps: reads, edits and tests in its worktree; the user for money,
  legal, destructive or credential steps).
- Stuck detection (`src/sub_watch.rs`, a204): each minute, a subagent whose
  session summary has not changed for 5 minutes has its events read. One
  alive in a wait or tool (Claude Code's 30 s `tool_progress` heartbeat) is
  left alone and shows as `waiting on fleet run ID` or `running Bash`. One
  with no event for 15 minutes is interrupted and continued automatically
  (up to 2 times a run; the prompt names the fleet runs to wait on again and
  says to keep uncommitted edits); the Chief gets one `is stuck` note only
  when that did not help, or one note when a wait on one fleet run passes
  3 h (another tool 90 min). A session acpmux reports idle with no turn end
  since the last report is settled as done, quietly.
- `control status id` shows the task, what it does now (thinking, running a
  tool for N min, waiting on a fleet run, stalled, done), its last line, its
  pushes and fleet runs, and its last report. `restart` of one alive in a
  wait steers the message in instead of killing the wait; `interrupt` cuts
  it and the follow-up names its fleet runs.
- A stopped report carries the state it stopped in; a short acknowledgement
  of a Chief `tell` ("Understood, I'm stopping") is quiet: logged, no turn.
- Tests: `tests/subagent_control.rs`, `tests/subagent_watch.rs`,
  `tests/sub_watch.rs`.

## Engine: harness, model and effort per turn

`$MUX_HOME/optchat/engine.json` (0600) holds `harness`, `model`, `effort`,
`speed`, `compactor_harness`, `compactor_model` and `compactor_speed`. Missing
fields use the host defaults.
The host reads the turn fields at EACH turn start, so a change applies from
the next turn and a running turn finishes on its engine. A turn on a Claude
harness gets the cached layout and the `optchat-chief-<home id>` preset; on
codex, AGENTS.md (always written) and `optchat-chief-codex-<home id>`; both
presets are installed at start. A harness acpmux does not know keeps the
default. Each change is a `note` in the memory ("engine changed to
harness=... model=... effort=... (was ...)") and an `engine` trace event;
`turn.start`/`turn.end` record the engine that answered. The next summary uses the latest
compactor choice. A request already sent can finish on the original
model. Direct Morph rechecks the selected route before each send. If
the route changes during a size retry, the trace can show a failed
attempt on the old model followed by a success for the same node on
the new model. The usage report retains both calls. Host environment
overrides take precedence.

Home on Mac and iPhone, `cmux chief engine`, and `optchat-chief engine
show|set` use the same file. In Home, Automatic clears the compactor
harness, model and speed together. The compactor follows the turn harness
when supported. Claude uses Haiku by default. Other harnesses use the
turn model or their own default.

### Open-source brains (Hermes, OpenClaw)

`chief engine set --harness hermes` (or `openclaw`) runs the turns on Hermes
Agent or OpenClaw through acpmux, once the brain is on PATH
(`brain_home.rs`, chief-cohesion OSS-LOCAL-BRAINS.md "Build"). The Chief keeps
the conversation, the memory, the schedules and the approvals; the brain runs
one turn at a time from a home the Chief owns (`optchat/brains/<family>`,
`HERMES_HOME`/`OPENCLAW_HOME` through acpmux's built-in
`optchat-chief-<brain>-<home id>` preset), never the person's own, with its
models through the gateway the person sets (`chief engine set
--brain-base-url URL` or `OPTCHAT_BRAIN_BASE_URL`; no built-in default: without
one the brain is unavailable and the default harness answers) and its own cron, memory and logins off. OpenClaw runs only in
sandbox mode `all` (Docker or Podman needed), with no skills, and gets cmux's
MCP servers in its own config (its ACP bridge takes none per session); the
host runs its Gateway on loopback. A brain that cannot run a turn (not
installed, unavailable, or it failed one in the last 10 minutes) gives way to
the default harness, with one note in the chat; `chief brains` shows each
brain's state and last fallback, and `chief brains migrate hermes` turns
Hermes' own cron jobs into cmux automations, one confirmed line at a time.

## Monitoring: trace and stats

Every turn (`turn.start`, `turn.end`), every model request in a turn
(`request`: Claude Code's per-message usage; codex-acp's last request; with
`message_id` and `harness_session`, Claude Code's session id, which the
subrouter pins an account to: its responses name no account, so these two
ids are what joins a cache miss to the subrouter's session assignment
`GET /_subrouter/sessions` (admin) and its proxy log), every
tool call (`tool`: name, argument bytes, result bytes, ok/error, ms from
acpmux's event times), every compactor node (`node`: ms, prompts, usage, cost,
ok, context hash and piece hashes), every subagent step (`spawn`,
`subagent.start|workspace|answer|input|resume|done`, `tell`, `spawn.report`)
goes to `$MUX_HOME/optchat/traces/YYYY-MM-DD.jsonl` (append only, 0600).
Texts are `{bytes, hash, prefix}` (FNV-1a 64, first 40 characters); tool
arguments are sizes only. `OPTCHAT_TRACE_FULL=1` adds whole texts and tool
arguments (debugging only). `turn.start` carries the view's bytes and lines,
`{bytes, hash}` of each cached piece, the system prompt's hash, and
`unchanged_prefix_bytes` (leading bytes equal to the previous turn's view in
this host), so cache stability is measurable.

```
optchat-chief trace [--since 1h] [--turn ID] [--json] [--mux-home DIR | --dir DIR]
optchat-chief stats [--since 24h] [--json] [--mux-home DIR | --dir DIR]
```

`trace` prints one line per event; `--turn` takes a turn's first message id or
its key and adds the nodes and subagent events inside it. `stats` prints, per
turn, latency, requests, cache hit rate (cache_read / (cache_read +
cache_write + uncached input)), the first request's hit rate (what earlier
turns' cache gave), the unchanged view fraction, cost and tool calls by name
with failures, then memory nodes, auxiliary calls and subagents. Both only read.

To see which work used a model, compare the requested `model` with
`served_model` when the harness supplied a receipt. The `node` event records
the history length in `context.bytes`. The fields `system_bytes`, `step_bytes`
and `room_bytes` in the same object measure the system prompt, task input and
reply allowance. These are byte counts. Provider usage distinguishes cached
and uncached input tokens. Reported reasoning tokens are part of output.

`stats --json` groups startup probes, descriptions, reaction checks and
memory reviews under `auxiliary`. Only memory summaries count toward
`nodes`. Use `optchat-chief usage --by agent` to see the breakdown by cost.
Older traces labeled reviews and reaction checks as `describe`, so those
entries cannot reliably identify an image. Existing ledgers keep their
original totals and labels.

For the bundled host in a tagged cmux-next DEV app, `MUX_HOME` is
`~/.cmux/mux/tags/<tag>` (`CMUX_NEXT_MUX_HOME` overrides; untagged:
`~/.cmux/mux`), and the binary is inside the app:

```bash
"$HOME/Library/Developer/Xcode/DerivedData/cmux-<tag>/Build/Products/Debug/cmux DEV <tag>.app/Contents/Resources/bin/optchat-chief" \
  stats --mux-home ~/.cmux/mux/tags/<tag>
```

## Run it with a tagged cmux-next build

1. Build the macOS binary on a fleet Mac (cargo never runs on the laptop):

   ```bash
   nx-remote --host cmux-mini-6 --xcode 26.6 --worktree "$PWD" --cwd Native/OptChat/optchat-chief \
     --fetch Native/OptChat/optchat-chief/target/release/optchat-chief \
     -- bash -c "umask 022; OPTCHAT_BUILD_COMMIT=$(git rev-parse --short HEAD) cargo build --release"
   ```

   Copy the fetched file to `Native/OptChat/optchat-chief/dist/optchat-chief` (gitignored).
   Build with `OPTCHAT_BUILD_COMMIT=$(git rev-parse --short HEAD)` in the
   command's environment: the host's first log line names the build, so a
   dogfood run shows which code it runs. Rebuild before every dogfood run.

2. Start the tagged app with `CMUX_NEXT_MUX_HOST` naming that file, in the
   app's own environment (launch its executable from a shell with the
   variable set, or `launchctl setenv CMUX_NEXT_MUX_HOST /abs/path/optchat-chief`
   before `open`). The app starts the host when Home first opens, as
   `optchat-chief host --daemon-socket <daemon socket> --mux-home ~/.cmux/mux/tags/<tag>`,
   with `MUX_AGENT_TOKEN_FILE`, `CMUX_SOCKET_PATH`, `ACPMUX_*` and `MUX_HARNESS`
   set. Its stderr goes to `$MUX_HOME/host.log`.

3. Open Home and write in the Chief conversation. The reply shows as the
   `mux` participant (the conversation is the same one mux/host creates).

Only one brain host runs per `MUX_HOME`: this host takes the same kernel lock
as `mux/host` and the P1 Rust Chief (`$MUX_HOME/state/host.lock`), so a second
launch exits 0. Stop a running `mux/host` for that home first.

## Commands

```
optchat-chief host --daemon-socket PATH [--mux-home DIR]   the brain host (one per MUX_HOME)
optchat-chief mcp [--socket PATH | --mux-home DIR] [--role subagent]  stdio MCP server: zoom, date, spawn, tell
optchat-chief spawn "task" ["task" ...] | tell ID "message"  section 9's tools as commands
optchat-chief trace [--since 1h] [--turn ID] [--json]        the monitoring trace, one line per event
optchat-chief stats [--since 24h] [--json]                   latency, tools, cache hit rates, cost
optchat-chief agents spawn --name N --cwd DIR [--harness H] [--policy P] "task"
optchat-chief agents list | prompt NAME "text" | allow NAME [OPTION_ID] | deny NAME
optchat-chief browse [--mux-home DIR] [--out FILE]          the whole memory as one HTML page
optchat-chief import [--mux-home DIR] FILE                  JSON lines {"text", "kind"?, "date"?}, default note, date RFC 3339 (host stopped)
optchat-chief import-claude-code dry-run|write [--projects DIR] [--mux-home DIR] [--append-after-live]
                                                           Claude Code transcripts as messages (host stopped)
optchat-chief memory export --text DIR [--mux-home DIR]    the memory as JSONL day files (read-only; host may run)
optchat-chief memory import [--mux-home DIR] DIR           an old JSONL home or an export into an empty memory (host stopped)
optchat-chief memory search [--mux-home DIR] [--limit N] [--json] WORDS  messages and summaries holding every word (FTS5);
                                                           --json: id, kind, date, snippet and full text per hit
optchat-chief memory stats [--mux-home DIR]                counts, schema, migration record, backup status
optchat-chief memory redescribe [--mux-home DIR] failed|ID...   the running host describes again the images these note
                                                           lines name (failed: every "no description" note), rewrites
                                                           each note in the change book and rebuilds the summaries above it
optchat-chief agent-memory search|get|remember|mcp|sync|sources|config ...
                                                           long-term memory shared by Codex and Claude Code sessions
```

`agent-memory` is a separate home (`~/.cmux/agent-memory`) built from the agents'
own memory files, with its own MCP server (`cmux-agent-memory`: `memory_search`,
`memory_get`, `memory_remember`) that cmux registers for agent sessions when
`agents.memory.enabled` is on. It never touches a Chief's memory, and `mcp`'s
tool list above is unchanged (section 7.2). Setup, several machines and the
migration from the leo-workspace script: [cmux-agent-memory](../../../skills/cmux-agent-memory/SKILL.md).

Inside a turn the Chief runs `chief agents ...` (a launcher in
`$MUX_HOME/optchat/bin`, first on the turn's PATH). A child's final reply of
each turn comes back as one message `[<name>] <report>`, which starts a new
turn when the Chief is idle.

### Importing Claude Code sessions

`import-claude-code` reads Claude Code transcripts (`--projects`, default
`$CLAUDE_CONFIG_DIR/projects` or `~/.claude/projects`) and turns each session
into a `note` (session id and working directory), then per turn the user's
message (`user`), one `ai` line with the turn's tool names, counts and the
files they named, and the final reply (`ai`: another AI's, not the Chief's
own, as the reference client logs them), each with its transcript
date (section 10: "the user's messages and the agent's final replies,
without repeated pastes and tool noise"). Thinking, intermediate replies,
tool inputs and outputs (which can hold secrets), meta lines, slash
commands, interruptions and subagent lines are dropped, as are lines a
resumed session copied (same uuid) and a user message of 500 or more
characters seen before. `dry-run` prints the counts and the date range and
writes nothing; `write` appends the items through the chat (`OptChat`'s
append, the store seam), so it needs the host stopped, and the items get
their ids from the end of the log. Sessions go in order of their first line.
Old history must not land after live messages: on a memory that already
holds messages, `write` refuses and writes nothing unless
`--append-after-live` accepts that the history appears after the current
messages, and `dry-run` warns about it.

Known limit: only imports made since the `ai` kind (cbc26745fac5) log
replies and tool lines as `ai`. Memories imported before keep `talk` and
`tool`: there is no migration and no read-time mapping, because the summary
lines built from them already say `talk`, and an imported `talk` line cannot
be told from the Chief's own (a legacy home's import is the Chief's own
replies).

## Environment

| variable | default | meaning |
| --- | --- | --- |
| `CMUX_DAEMON_SOCKET` | (`--daemon-socket`) | the session daemon (local-conversations-v1) |
| `MUX_HOME` | `~/.cmux/mux` (`--mux-home`) | where everything lives |
| `MUX_AGENT_TOKEN_FILE` | required (exit 2 without) | the app's agent_mux token |
| `OPTCHAT_CHIEF_PARTICIPANT` | `agent_mux` | the participant this Chief binds and answers as (one host per Chief, each with its own `MUX_HOME` and token); its main conversation is its oldest DM with the person ([Several Chiefs and channels](#several-chiefs-and-channels)) |
| `MUX_CHIEF_TITLE` | `Chief` | the title of the Chief's conversation when the host creates it; for a Chief that is not agent_mux, also its participant name |
| `OPTCHAT_GROUP_WAKE` | unset | local source: `mention` or `every` makes the other local conversations the Chief takes part in wake it (a mention or reply, or every person's message); unset, it answers only in its main conversation |
| `OPTCHAT_CHIEF_ENGINE` | `acpmux` | `acpmux` or `native` (Messages API loop in the host) |
| `OPTCHAT_CHIEF_MODEL` | `claude-opus-5-5` (native), harness default (acpmux) | the turn model |
| `OPTCHAT_CHIEF_EFFORT` | `medium` (Taelin runs Opus 5.5 at medium); acpmux: only on a Claude or codex harness | the turn effort: native `output_config.effort`, acpmux `effort` of each turn session |
| `OPTCHAT_CHIEF_LINK_PREVIEWS` | on | `0`: a reply line that is only a URL stays text instead of a link card ([Link previews](#link-previews)) |
| `OPTCHAT_CHIEF_SERVER_FALLBACK` | off | native: `1` sends `fallbacks: "default"` (beta `server-side-fallback-2026-07-01`) |
| `OPTCHAT_CHIEF_HARNESS` | `MUX_HARNESS`, else `claude` | acpmux: the harness of each turn session, and of the compactor unless `OPTCHAT_COMPACTOR_HARNESS` names another |
| `MUX_HARNESS` | `claude` (acpmux resolves it through `defaults.claude.prefer`) | acpmux: the children's default harness, and the turn harness when `OPTCHAT_CHIEF_HARNESS` is unset |
| `MUX_POLICY` | `approve-all` | acpmux: permission policy of each turn session |
| `ACPMUX_SOCKET`, `ACPMUX_HOME` | `~/.acpmux/acpmux.sock` | the acpmux daemon |
| `ACPMUX_BIN` | none | started as `$ACPMUX_BIN daemon run` when the socket does not answer |
| `CMUX_SOCKET_PATH` | none | the app's control socket, passed to the turn's tools |
| `OPTCHAT_ANTHROPIC_BASE_URL` | `https://api.anthropic.com` | the Messages API of the native engine, and of the compactor's `api` route (a gateway is the person's own setting) |
| `OPTCHAT_ANTHROPIC_API_KEY` | none | `x-api-key` for that URL; else `ANTHROPIC_API_KEY` for the official API only, or for another URL with `OPTCHAT_SEND_KEY_TO_BASE_URL=1`; else `subrouter` (no real key) |
| `OPTCHAT_COMPACTOR` | `acpmux` | how summaries are built; `api` only when set (see Compactor routes) |
| `OPTCHAT_COMPACTOR_HARNESS` | the Chief's harness | acpmux route: the harness of the compactor sessions |
| `OPTCHAT_COMPACTOR_MODEL` | `claude-haiku-5-5` on Claude, otherwise the matching turn model or harness default | override the model for summaries |
| `OPTCHAT_COMPACTOR_SESSIONS` | `4` | maximum parallel jobs when idle (1–64). During a turn Chief admits new work up to two jobs. |
| `OPTCHAT_COMPACTOR_SPARES` | `0` | extra slots where warm compactor sessions start ahead during a backlog (0-16; about 210 MB each) |
| `OPTCHAT_COMPACTOR_WARM_IDLE_SECS` | `600` | warm compactor sessions end after this long without compactor work |
| `OPTCHAT_COMPACTOR_EFFORT` | `medium` on a Claude or codex harness, else the harness's default | acpmux route: acpmux `effort` of the compactor sessions (section 4.2 runs the compactor at medium) |
| `OPTCHAT_CHIEF_ISOLATE` | `1` | `0` runs turns with the user's own Claude Code configuration; it never changes the compactor's isolation |
| `OPTCHAT_SUBAGENT_HARNESS` | the Chief's harness | section 9: the subagents' harness |
| `OPTCHAT_SUBAGENT_MODEL` | harness default | the subagents' model |
| Chief setting `subagents.showWorkspaces` | off | `true` puts every subagent in the main sidebar; `false` follows the task's sidebar rules and may use the existing `Chief's workspaces` group; both create a workspace |
| `OPTCHAT_CACHE_TTL` | the Chief setting `cache.ttl`, else `1h` on the Claude Code path and `5m` on the native engine | `5m` or `1h`: the TTL of every cache mark of a turn (see Cache marks and TTL) |
| `OPTCHAT_TRACE_FULL` | off | `1`: whole texts and tool arguments in the trace (debugging only) |
| `OPTCHAT_CHIEF_TURN_LIMIT_MIN` | `180` | a turn longer than this is stopped and says so (`0`: no limit) |
| `OPTCHAT_BACKUP_REMOTE` | `optchat/settings.json` `backup.remote`, else on with `gh auth` except tagged dev homes | `on`/`off`: push the text export to `manaflow-ai/chief-memory-<home id>` after each turn (see State and storage) |
| `OPTCHAT_BACKUP_URL` | the per-Chief GitHub repository | push to this git remote instead (no `gh` needed) |

## Files

```
$MUX_HOME/state/host.lock         kernel lock shared with mux/host ("<pid>\n<start ms>\nflock\n")
$MUX_HOME/optchat/memory.sqlite3  the OptChat memory (log, tree, host state, FTS5 indexes), WAL; see State and storage
$MUX_HOME/optchat/chat/           the chat's single-writer lock and the memory's text export: main/YYYY-MM-DD.jsonl,
                                  tree/YYYY-MM-DD.jsonl (.export.json: the export's watermark); a git repository,
                                  committed after every turn (section 10) and pushed to the backup repository
$MUX_HOME/optchat/memory-jsonl-backup-<stamp>/  the old JSONL files of a migrated home, copied before the import
$MUX_HOME/optchat/backup.json     the last backup outcome (ok, held with its text, retrying, off)
$MUX_HOME/optchat/backup-allow.txt  message ids or summary names whose possible secret the user allowed
$MUX_HOME/optchat/backup-kept-out.txt  file<TAB>owner of each export line kept out of the backup (a possible secret)
$MUX_HOME/optchat/settings.json   per-Chief settings: {"backup": {"remote": true|false}}
$MUX_HOME/optchat/person.md       the person profile: who the user is and how they want work done; written once with a default, then the user's (read at host start)
$MUX_HOME/optchat/AGENTS.md       the user's own instructions, the end of the system prompt (read at host start)
$MUX_HOME/optchat/memory.html     `optchat-chief browse` output
$MUX_HOME/optchat/host.json.imported  the old host state, moved into memory.sqlite3 at the first start
$MUX_HOME/optchat/tools.sock      the live memory for `optchat-chief mcp`
$MUX_HOME/optchat/session/        every turn's cwd: CLAUDE.md (Claude harness, old layout only) or AGENTS.md
                                  (any other harness), .mcp.json, .claude/settings*.json
$MUX_HOME/optchat/bin/chief       launcher for `chief agents ...`
$MUX_HOME/optchat/claude/         the turn sessions' CLAUDE_CONFIG_DIR (settings.json: no auto-memory, no hooks,
                                  transcripts kept 2 days)
$MUX_HOME/optchat/compactor-claude/  the compactor sessions' own CLAUDE_CONFIG_DIR (0700; same settings as below;
                                  unused on claude-sr, which resets CLAUDE_CONFIG_DIR)
$MUX_HOME/optchat/compactor-codex/slot-<k>/  a codex compactor slot's own CODEX_HOME (0700): only config.toml
                                  (the user's routing and model keys, plus no AGENTS.md, skills, apps,
                                  plugins, memories, hooks or history); emptied but for it around every node
$TMPDIR/optchat-compact-<home id>/slot-<k>/  the compactor sessions' working directories (0700), one per slot
                                  on a Claude harness (`shared/` for any other): .claude/settings.json (every
                                  tool denied, all hooks off, no auto-memory, no bundled skills, transcripts
                                  kept 1 day)
<acpmux state>/presets/<preset>/system.md  acpmux's own copy of a preset's systemPrompt (0400 in a 0700
                                  directory; acpmux checks its sha256 at every session start): the turn
                                  preset holds the system text and the view up to 50k, each compactor slot
                                  preset its node's (emptied when the node ends)
```

`$MUX_HOME/optchat/` is mode 0700 and memory.sqlite3 (with its -wal and
-shm) and the export's day files are 0600: the memory keeps everything the
user pasted.

The system prompt (and the acpmux session's `CLAUDE.md`) is the spec's MASTER
and VIEW_DOC (agent renamed "Chief"), a short cmux section, then the person
profile (`$MUX_HOME/optchat/person.md`) and `$MUX_HOME/optchat/AGENTS.md` when
it exists. The Chief runs with no user CLAUDE.md, settings or hooks, so the
profile is the one place that says how the user wants work done. A host start
writes the default once when the file is missing (act without asking for safe
operations; ask only for money, legal, physical or destructive actions; never
build or test on this Mac, use the fleet or remote routes through a subagent);
the user edits it, or empties it to drop it. Both files are read once per host
start, so the cached prefix changes only when a file changed and the host
restarted (`profile.json` is the app's avatar, a different file). The files
this host writes (CLAUDE.md, the MCP tool list, the settings) are
byte-identical across turns. The request the model gets is not fully ours:

- Turn sessions start through an acpmux preset (`optchat-chief-<home id>`,
  saved in acpmux's config) whose env sets `CLAUDE_CONFIG_DIR` to
  `optchat/claude` and turns auto-memory off, so the user's
  `~/.claude/CLAUDE.md`, settings, hooks and project memory never reach a
  turn and MASTER's "instructions at the end of this prompt" holds, except
  on claude-sr, which resets `CLAUDE_CONFIG_DIR` (see Compactor routes). When
  acpmux refuses the preset, turns still start (with the harness's own
  configuration) and host.log says so; compactor sessions never do.
  Each turn's transcript (the whole view) is kept for 2 days: Claude Code's
  `cleanupPeriodDays` in the isolated configuration, and the host's
  TurnRetention (`turn_retention.rs`), which prunes exactly the turn
  project (and the compactor's slot projects a crash left, after 1 day) in
  the user's Claude home. No Chief project settings file (turn, subagent,
  compactor slot) sets `cleanupPeriodDays`: Claude Code reads it from the
  merged settings and its sweep walks every project of the store the
  session runs on, which for these sessions is the user's own
  `~/.claude`, so a project-level 2 deleted the user's other chats'
  transcripts (checked against Claude Code 2.1.312; cmux#27740's
  investigation). `tests/harness.rs`
  `chief_project_settings_never_set_the_stores_retention` holds it.
- Claude Code's own system prompt still comes first, with its date and
  environment lines, so the cached prefix changes at least once a day.
  Machine-wide managed settings still apply.

## State and storage

Decision 2026-10-06: the memory is ONE SQLite file per Chief home,
`$MUX_HOME/optchat/memory.sqlite3`, and the JSONL day files the memory was
stored in before are a plain-text export rebuilt from it, for reading, `rg`
and backup.

**Owner.** The brain host is the only writer. It keeps its single-writer
locks (`$MUX_HOME/state/host.lock` and the chat's `lock` socket) and writes
through one connection, which the chat's mutex serializes (the brain thread,
turn workers and compactor workers take turns on it; no second writer
connection exists). Readers open read-only connections and work while the
host runs: the persister's export, `optchat-chief memory export|search|stats`,
and the app's debug view when it reads the file.

**File.** WAL, `synchronous=FULL`, `fullfsync=ON` and
`checkpoint_fullfsync=ON` (F_FULLFSYNC on Apple platforms, where a plain
fsync stops at the drive's cache), so a commit is on the disk when it
returns, as each fsynced line was; `busy_timeout` 10 s;
`journal_size_limit` 64 MiB; prepared statements cached per connection.
Mode 0600 (SQLite gives -wal and -shm the same mode).

**Tables** (`optchat-host/src/db/schema.rs`, `schema_version` plus one
migration per version, each in its own transaction):

| table | what |
| --- | --- |
| `messages(id INTEGER PRIMARY KEY, kind, date, day, text, conv_msg UNIQUE, attachments)` | the log; `id` dense 0..T; `day` is the export's day file; `conv_msg` is `<conversation>#<seq>` of a human message, so the same message is never logged twice; `attachments` a JSON array (unused until images land) |
| `nodes(level, idx, bytes, day, text, PRIMARY KEY(level, idx))` | the tree; the rowid is the storage order the export keeps; `nodes_size(level, idx, bytes)` covers what the start reads |
| `state(key PRIMARY KEY, value)` | the host state, one JSON value per `HostState` field (`host/<field>`: read cursor, pending turn with the acpmux session id, outbox, orphans, children, ...), each turn session's fold position (`fold/<session id>`: the last event seq in the log), the migration record (`memory/migration`) |
| `messages_fts`, `nodes_fts` | FTS5 over both texts, external content (the text is stored once), kept by insert triggers |

**Atomicity.** Each of these is ONE transaction, which closes the crash
windows the audits found:

- A turn's messages, their bookkeeping (the read cursor, each child's report
  marked) and the pending turn with its reply key (`Brain::log_items`, also
  for messages delivered between tool calls). Before, the pending turn was
  saved, the messages appended one fsync each, then the key saved; a restart
  had to infer which reached the log from its length.
- A fetch of a turn's acpmux events: the folded talk, tool and echo entries
  and the session's new fold position (`turn::append_folded`). Before, the
  entries were appended and the position reached host.json later through the
  brain, so a crash between them folded the same steps again at the next
  start (stale `after`). The session's position is written when the turn
  creates it, before its prompt starts, so a host that never heard the
  session's id still finds and folds it.
- A compactor node (or a batch of free nodes) and its completion: the row
  commits before the core counts the node built.

Restart recovery needs no harness session files: the pending turn and the
fold positions say where each turn session stands, and the session's acpmux
events after the stored seq are folded (any ACP harness). A crash before a
commit leaves nothing of that transaction, so its messages are caught up
again from the conversation and answered normally; one after it finds them
logged and the pending turn on record (the user hears the turn stopped).

**Traces** stay JSONL (`optchat/traces/`, the trace branch's format), not in
the memory file: they are a log of what happened, written often, never
read back by the host, and need no fsync.

**Export.** `optchat_host::db::export_text` writes `main/<day>.jsonl`
(`{i, kind, text, size, date}`) and `tree/<day>.jsonl` (`{l, i, text,
size}`) from one snapshot: each day file holds that day's messages in id
order and its nodes in storage order, so the export of a migrated home is
byte-identical to its old files (tested on the fixture). A day file whose
bytes did not change is not rewritten, so git sees no change. The persister
keeps `chat/` in step after every turn (`Exporter`: a full export the first
time, then only the rows stored since, by the watermark in `.export.json`),
commits it, and pushes it. `memory import` takes either layout (the old
store's files or an export) into an empty memory.

**Backup** (decision 2026-10-06). After the commit, the export's history is
pushed to a private `manaflow-ai/chief-memory-<home id>` repository, which
`gh repo create --private` makes on the first push. If another Chief moves the
branch, the persister fetches it and merges append-only `main/` and `tree/`
JSONL lines before retrying, so neither writer's memory is replaced. Before
each push the lines added since the last scanned commit
(`refs/optchat/backup-scanned`) are scanned (gitleaks when it is on PATH, else
built-in shapes: GitHub, Anthropic, OpenAI, AWS, Slack, Stripe, Google and npm
tokens, private keys). A hit is kept out and the backup goes on: its file and
message id go to `optchat/backup-kept-out.txt`, a `backup_kept_out` trace
event names the message (never the secret), and every later push is a commit
of HEAD's tree without the kept-out lines, so no pushed commit holds them.
`optchat/backup.json` counts them (`kept_out`). To push a line anyway, put its
message id or summary name on a line of `optchat/backup-allow.txt`. A failed push is retried by the persister thread
with bounded jittered backoff and becomes a visible `blocked` status after its
retry window; a turn never waits on it. On by default when `gh auth status`
succeeds, except for tagged dev homes (`.../tags/<tag>`), which would each
make their own repository; set `OPTCHAT_BACKUP_REMOTE` or `settings.json` to
choose.

**Migration.** On the first start with an old home (day files in `chat/`,
an empty database), the host copies them into
`memory-jsonl-backup-<stamp>/`, imports them in one transaction (torn,
invalid, duplicate and out-of-range lines reported and skipped, ids checked
to be 0..T), renders every stored row again and compares count and hash
with what it read, and records `memory/migration` in the same transaction.
A crash before the commit leaves the database empty and the next start does
it again; a recorded migration or a non-empty database never imports again.
`host.json` moves into `state` the same way (renamed `host.json.imported`).
The old files stay in `chat/` as the start of the export, so its git
history goes on.

**Resource use.** No index lives in memory: a message or node is read by
primary key. The start reads the largest message id and node rowid, the
saved checkpoint (`memory/checkpoint`: T, the lowest unbuilt index per
level, the view's parts), the frontier nodes above each level's low by key
range, and the view's sizes by key; then it folds the messages logged after
the checkpoint (fewer than 256 unless the host crashed after a long run).
optchat-core stays sans-I/O: a lazy `Memory` holds only the frontier and the
view's sizes and asks `Store::node_size` for a merged node's size when a
merge needs it (`Memory::resume`, `append_in`, `complete_in`). The fold from
message 0 (section 5.2, "At load") runs only when there is no usable
checkpoint: the first start after the migration or an upgrade, or a
checkpoint more than 4,096 messages behind.

Start, after the checkpoint exists (`optchat-host/tests/start.rs`, ignored
1M test; `optchat-chief memory check` on the Mac):

| messages | Testbox open | Testbox RSS | Mac open | Mac max RSS |
| --- | --- | --- | --- | --- |
| 10k | 8 ms | 6.6 MB | 1.9 ms | 8.8 MB |
| 100k | 10 ms | 6.9 MB | 2.0 ms | 8.9 MB |
| 1M | 10 ms (1 ms in the 1M test) | 7.0 MB | 2.0 ms | 9.0 MB |

The first start of a migrated home pays the import and one fold: on the Mac
0.34 s, 7.8 s and 70 s (822 MB peak) at 10k, 100k and 1M, once.

**Writer contention.** `tests/bench.rs contention`: four threads append
while a reader renders the view and zooms. Reader p50/p99 were 2.6/3.4 ms
during the writes and 3.6/3.7 ms with no writer, appends 0.14/0.73 ms; no
contention, so the writer stays one connection behind the chat's mutex. On
a Mac a reader can wait one commit (about 8.5 ms with F_FULLFSYNC); a
read-only connection for the tools would remove that, a writer thread would
not (reads need the same memory state).

**The migration's copy** of the old files is imported again into a scratch
database a week after the migration (on its own thread, the start does not
wait); when its counts and hash are the ones recorded, it is deleted and
the record gets `backup_deleted` (host.log says so); otherwise it is kept and
host.log says why.

The numbers before the checkpoint (2026-10-06, first SQLite commit):

Measured with `optchat-host/tests/bench.rs` on a Blacksmith Testbox (Linux
6.6, AMD EPYC, 32 vCPU, page cache warm; its fsync costs 0.2 ms, much less
than F_FULLFSYNC on a Mac), synthetic homes with every node built (about 2T
nodes), each number from a fresh process, append = 200 short messages one by
one:

| messages | store | open | RSS after open | peak RSS | append p50 / p99 | disk |
| --- | --- | --- | --- | --- | --- | --- |
| 10k | JSONL | 75 ms | 7.5 MB | 10.8 MB | 0.21 / 0.85 ms | 6.4 MB |
| 10k | SQLite | 71 ms | 7.6 MB | 8.7 MB | 0.22 / 1.79 ms | 13.2 MB db |
| 100k | JSONL | 852 ms | 22.3 MB | 86.4 MB | 0.22 / 0.81 ms | 63 MB |
| 100k | SQLite | 809 ms | 14.7 MB | 17.9 MB | 0.24 / 1.85 ms | 94 MB db |
| 1M | JSONL | 8.97 s | 215 MB | 849 MB | 0.21 / 0.82 ms | 637 MB |
| 1M | SQLite | 8.00 s | 111 MB | 156 MB | 0.18 / 1.75 ms | 898 MB db |

The migration (first open) took 0.35 s, 4.5 s and 48 s at 10k, 100k and 1M.

On a Mac (cmux-lawrence-2, Apple M5 Pro, macOS 27.0.1, F_FULLFSYNC), 500
short notes through `optchat-chief import` (each one message commit plus its
free node commit): 8.5 ms per append on SQLite (bd583f5eaa8), 11.5 ms on
the line store (0af8c9ba1b5, two fsynced lines).
The database is 1.4x the JSONL it came from (FTS and indexes), and a
migrated home also keeps the export (1x) and the backup copy (1x).

## Harnesses and cache layout

**Claude runs only on acpmux's own adapter** (`src/harness_gate.rs`,
2026-10-05). Before each turn, compactor node and subagent session the
Chief reads `_acpmux/harnesses` and admits a Claude harness only when
acpmux reports it as kind `claude-stdio`. `claude-sr` and `claude` are
routes: the Chief asks for the `claude-stdio` profile whose command is
`sr claude proxy` (or `subrouter claude proxy`), or `claude`, whatever
that profile is named. Any other Claude-family profile must also be kind
`claude-stdio`. `claude-sr` also accepts acpmux's routed copy (a failing `sr claude
proxy` replaced by a `claude-stdio` profile that runs `claude` with no
arguments) only when its `ANTHROPIC_BASE_URL` is the team subrouter on
cmux-lawrence (`harness_gate::TEAM_SUBROUTER_URLS`); a real `sr claude
proxy` profile wins over it. A refused turn starts no session and posts a short plain reply
(`harness_gate::refused_reply`): it quotes the message it answers, says what is missing and what
to do, and a repeat says how many turns in a row were refused, so no two in a row read the same. A session that acpmux resolved or moved onto another
profile is checked again by its own harness, at the start and at the end
of the turn. Every refusal is a `harness.refused` trace event (role,
harness, reason), and each `turn.end` records `harness_profile`,
`harness_kind` and `harness_argv0`. The gate exists because a tagged
acpmux home has no config of its own: it imports `~/.acpx` entries as
kind `acp`, and when `sr claude proxy --version` fails it replaces
claude-sr with a copy of `claude`. On Lawrence's laptop both names ran
the external claude-acp adapter on 2026-10-05.

Local ACP turns default to the user's own `claude` login, driven by
acpmux's Claude Code adapter. Set `OPTCHAT_CHIEF_HARNESS` or choose a
harness in Home to change it. The subrouter pool (`claude-sr`) requires
an explicit choice. Changing the harness selects its cache layout.
The family is what acpmux says the harness is
(`_acpmux/harnesses`: a declared `family`, else the harness kind and
command, so `claude-stdio` or a `claude` command is Claude and a
`codex-acp` command is codex), read once at host start; a harness's name
decides nothing. The host stops with a host.log line when acpmux cannot
answer (except the native engine with the API compactor, which needs no
acpmux):

| harness | turn layout | node layout | cache mechanism | measured (2026-10-04, cmux-lawrence-2) |
| --- | --- | --- | --- | --- |
| Claude family (claude, claude-sr) | turn preset `systemPrompt` = the constant system text; prompt = the view in 4-line blocks with ONE `cache_control` mark (`optchat_core::mark_piece`, 1 hour by default), then the new messages; no CLAUDE.md | slot preset `systemPrompt` = the same system text; the context in 4-line blocks with one 5-minute mark; then the step | Claude Code's own breakpoints (its system blocks, the request end) plus ours, all of one TTL | 2026-10-08, capture proxy: a warm turn reads everything up to our mark; see Cache marks and TTL |
| codex family | view pieces first, new messages last, no marker; instructions in the session directory's AGENTS.md; memory tools as `chief zoom` / `chief date` | system text, context pieces, step; all nodes in one shared cwd | OpenAI automatic prefix caching (1024-token blocks), routed by `prompt_cache_key`: `optchat-<home id>-turn` for turns, `optchat-<home id>-compact` for nodes (needs the cmux codex fork) | upstream key (thread id): 2nd turn read 12,032 of 56,632 (21%), 2nd node 12,032 of 48,653 (25%). Fork with the Chief's keys (2026-10-04, see Codex): 2nd turn read 56,064 of ~56,630 (99%) in 6 of 8 runs; 2nd node 44,800 of 45,662 (98%) in 3 of 5 |
| any other acpmux harness | as codex | as codex | whatever the harness does with a byte-stable prefix | not measured |

Every turn logs `turn <key> cache: first request read .. written ..
uncached ..; turn total|last request ...` to host.log (Claude Code reports
the turn's total and its first request; codex-acp reports the turn's last
request), and every node `compactor node <id> (<harness>, <model>): ..,
uncached .. cache write .. cache read .. output ..`. The live check is
`OPTCHAT_CHIEF_HARNESS=<h> cargo test --release --test live
two_turns_and_two_nodes_through_local_acp -- --ignored --nocapture` against
a private acpmux daemon built from `feat-cache-control-preset-args`
(measured at e2715f27657): two consecutive turns over a 120 KB view (marks
49,983 / 79,975 / 99,919) and two consecutive nodes over a 127 KB context,
the turns on the harness's default model, the Claude nodes on
`claude-sonnet-5-5`.

**Claude.** acpmux takes a preset's system prompt as text
(`systemPrompt`), writes it into its own preset directory, records its
sha256 and checks it at every session start, and passes
`--system-prompt-file` itself; preset `args` are an allowlist that can only
take capabilities away (`--tools ""`, `--strict-mcp-config`,
`--no-session-persistence`). A turn sets the turn preset's prompt just
before its session starts (turns run one at a time); each compactor slot
has its own preset (`optchat-compact-<home id>-slot-<k>`), so concurrent
nodes never race on one prompt. The prompt changes only when the view
before the 50k mark changes (a merge of old lines), so consecutive turns
send byte-identical system prompts. A 4-breakpoint refusal (`A maximum of 4
blocks with cache_control`) reruns the turn once without the marker, and
the next 10 turns skip it (`MARK_RETRY_AFTER`); then it is tried again. An acpmux without `systemPrompt` keeps the old layout
(no marker, CLAUDE.md, host.log says so).

**Frozen view and delta (spec 5a, cx-d7a4d).** A turn sends the view frozen at
the last re-render (`optchat_core::turn_input`; the host keeps only the
`frozen` record in its state), then every log entry after the view's front as
`<id>+1|<kind>: <text>` lines, one block per run of user or of other kinds
(the turn's new messages always start one). The view keeps the selected
previews and placeholders until the next render. Then come the turn's
images and the per-turn tail (subagents at work, the Home
workspace, resume notes). Our three marks sit on the `<chat>` header, the
view's end and the delta's end, so a turn reads the whole previous input. An
edit or retraction of a logged message is logged as a note (`edit of <id>:
<text>`, `retracted <id>`; a queued one takes the edit or leaves the queue). A re-render happens past 8,000 delta bytes when the
compactor folded over the front, past 32,000 bytes, or with no frozen view
(optchat-core `turn_input`, shared with the Cloud brain). Claude Code's own system message after our blocks (deferred
tools and the rest, below) stays uncached each request: 3,400 tokens with the
cmux MCP server's 165 deferred tools (measured 2026-10-16).

**Cache marks and TTL.** Measured on the requests Claude Code 2.1.287
sends (a capture proxy on a scratch route, 2026-10-08): Claude Code sends its
tools, a marked system block of its own, our system prompt (marked), our
user blocks, then a mid-conversation system message (cwd, model, date,
deferred tools, agent types, skills) with its own mark at the request end.
That message comes after the view, so it is written again each turn (about
1,800 tokens through `sr`, whose shared configuration lists the user's
skills, with Task and Agent denied as turns do) but never moves the prefix. Two consecutive turns send
the same bytes up to the earlier turn's mark, and the later turn reads
through it. Two rules keep that true:

- Our mark sits on the last whole 4-line block of the view, but never more
  than 16 blocks (`MARK_REACH`) past the last turn's mark: the API looks back
  only 20 blocks from a mark, so a turn that added more than 80 view lines (a
  long tool run) would otherwise write the whole view again. Such a turn
  writes the new lines once and the next turns catch up. The last turn's
  marked prefix (its size and hash) is saved in the host state with that
  turn's messages, so a restart keeps the rule.
- Every mark of one request has one TTL, since the API refuses a 1h mark
  after a 5m one. On the Claude Code path our mark is 1 hour by default
  (a human reply 5 to 60 minutes later still reads the view), and each turn
  writes `promptCacheTtl` into the session directory's Claude Code project
  settings so Claude Code's own marks match. `OPTCHAT_CACHE_TTL` (`5m` or
  `1h`) at host start (Claude Code's own `FORCE_PROMPT_CACHING_5M` or
  `CLAUDE_CODE_PROMPT_CACHE_TTL` in the host env win over it, since every
  turn's harness inherits them), else the Chief setting `cache.ttl`
  (`optchat-chief settings set cache.ttl 5m`, from the next turn), picks
  another TTL. The native engine (a direct API call) defaults to 5 minutes
  and reads the same two at host start. A route that refuses the 1-hour TTL
  reruns the turn at 5 minutes, and later turns stay at 5 minutes until the
  host restarts or `cache.ttl` is set again (`turn.ttl_refused` trace event).
  Compactor nodes on the Claude Code path take the turns' current TTL (one
  TTL per route, shared with the brain): their mark, their slot's
  `promptCacheTtl` (plus `FORCE_PROMPT_CACHING_5M` at 5 minutes) and the
  warm-session key follow it, so a warm session started under the other TTL
  is not reused. 1h and 5m entries are one cache (measured), so a node reads
  what a turn wrote either way.

**At most 4 marks.** Claude Code 2.1.287 marks its two system blocks and
the last message of a session's first request, and the last TWO messages of
every later request in the session (a tool step, a size-loop follow-up, a
steered message), on the subscription login and through `sr` alike
(measured 2026-10-08). Our view mark stays in the first message's history,
so it would make 5 on the session's second request, which the API refuses.
So a turn or a compactor node that carries our mark runs with
`DISABLE_PROMPT_CACHING=1` in its directory's settings env: Claude Code
places none, every request of the session reads up to our mark, and a
turn's tool steps send their own tail uncached. The `<chat>` header is its
own block, so a view with no whole 4-line block marks the header and every
turn and node carries our mark (early turns read 93-94% instead of 86-87%,
measured). The trade-off, measured on a 30 KB view through `sr`
(2026-10-08): our mark wins 11x on a one-request turn and 20% at 12 tool
steps with tiny outputs; Claude Code's own rolling marks win only past
about 400 output tokens per step at 12 steps (32% cheaper at about 1k).
Claude Code reads the setting at process start, so a turn cannot switch
after its first step, and 11 of 13 real turns made 1-2 requests: every
turn keeps our mark, and tool-heavy work goes to subagents (the prompt's
"Turns" section says so: builds, tests, many tool calls and long work go to a
subagent, one per ask, and a turn hands the rest on after about 8 tool calls).
Subagents never carry our mark: their
sessions are long, and Claude Code's own marks cache them step by step.

`turn.start` records the marked piece and the TTL (`layout.mark`,
`layout.ttl`) and the inspector lays the prompt out from them.
`optchat-core/tests/cache_replay_long.rs` replays 10,000 messages (batch
merges, 9 tree levels, human gaps, long tool runs, resumes) against a model
of the API's cache: warm turns read at least 95% of their prefix in every
50-turn window with 1-hour marks.

**Codex.** Its request is `instructions`, the tool list, the permission and
environment messages (cwd, shell, date), AGENTS.md, then our blocks, so
the prefix is byte-stable up to the first changed view line except once a
day (the date). Upstream codex sets `prompt_cache_key` to the thread id
(`codex-rs/core/src/client.rs`), and acpmux starts a fresh thread per
turn and per node, so every request had a new key: the measured 12,032
cached tokens were codex's own instructions and tools, and the view was
never read back. The cmux codex fork (manaflow-ai/codex
`feat/prompt-cache-key-override`) sends `CODEX_PROMPT_CACHE_KEY` (or
`prompt_cache_key` in config.toml) instead; the turn preset sets
`optchat-<home id>-turn` and every compactor slot preset
`optchat-<home id>-compact` through env only (the preset args allowlist
is unchanged). Upstream codex ignores the env, so the layout still works
there, without the reads. Measured on cmux-lawrence-2 (fork build
d73c9c33c6, acpmux e2715f27657, subrouter, `OPTCHAT_LIVE_CODEX_PATH`;
`OPTCHAT_LIVE_NO_CACHE_KEY=1` drops the keys): with keys the 2nd turn read
56,064 tokens in 6 of 8 runs (the misses read 0 and 12,032), and the 2nd
node read 44,800 in 3 of 5 (the misses read 9,984, codex's instructions
only). Without keys, the 2nd turn read 56,064 in 1 of 6 runs (otherwise 0
or 12,032), and the 2nd node never read more than 10,752 in 5 runs. The
remaining misses are most likely the subrouter placing the request on
another account (the cache is per account); that was not proven. The
subrouter keeps a codex installation id on one account: two
`CODEX_HOME`s with their own ids read 0 of a 31.5k-token prefix the other
wrote, and with one shared id they read 30,464. So every compactor slot
sends one stable Chief installation id.

**Codex compactor isolation.** Each compactor slot's preset points
`CODEX_HOME` at the slot's own directory, whose config.toml keeps only the
user's routing and model keys (`model`, `model_provider`,
`model_providers`, `openai_base_url`, `chatgpt_base_url`, `service_tier`,
`model_reasoning_effort`, `model_verbosity`) and turns off project
AGENTS.md, skills (none loaded, none listed), apps, plugins, memories,
hooks, subagents, code mode and history. The slot's auth.json is a
symlink to the user's: codex-acp refuses `session/new` without a sign-in
("Authentication required", checked live), a copy whose token refresh
rotated the refresh token would sign the user out, and codex rewrites
auth.json in place, so a refresh through the link updates the user's own
file. A sign-in kept in the keyring instead of auth.json is not linked. The node's rollout, thread database and logs are
deleted when it ends (and a crash's leftovers before the next node in the
slot). The start-up probe fails when the session lists any `$skill`
command.
acpmux gives codex no `optchat` MCP server, so the memory tools are the launcher's
`zoom` and `date` commands (`optchat-chief zoom ID N`, `optchat-chief date
ID`), named by absolute path in AGENTS.md.

**Session tags.** Every turn session and compactor session carries
`cmux.chief=<home id>` and `cmux.chief.role=turn|compactor`, set right
after `session/new` (a session that cannot be tagged is killed), so quit
counts and endAgents can exclude the Chief's own sessions. Children keep
`mux.parent` only.

**One subrouter account per Chief role.** Each turn is a fresh `claude -p`
with a new `X-Claude-Code-Session-Id`, so the subrouter placed turns on any
account and a turn often read nothing of the cache the previous turn wrote
(first-request hit 40% over 8 turns on cmux-lawrence-2, 2026-10-06; 0% in 4
of them). The turn, compactor and subagent presets set
`SUBROUTER_SESSION_KEY=optchat-<home id>-turn|compact|sub`, which `sr claude
proxy` (subrouter v0.1.137, PR 511) sends as `X-Subrouter-Session`; the
server keeps each key on one sticky account (failover still moves it). After
the change, 6 consecutive turns: the first wrote 17,950, each later one read
9,965 (55%) and wrote about 8,000, the part after Claude Code's system
breakpoint (the view below the 50k mark, the new message, Claude Code's own
context). Trade-off: one busy Chief concentrates on one account until failover.

**Grid marker in the turn's view.** The view after its first mark (all of
a view below 50k) goes as one block per 4,096-character grid piece (the last
line end at or before every 4,096 characters from the view's start, so an
unchanged prefix keeps its cuts), and our one marker sits on the piece that
ends at the last cut; the next turn has a block boundary at the same offset,
which the API's lookback from its marker reads. Measured on cmux-lawrence-2
(2026-10-06, six short turns, 8 KB view, subrouter v0.1.137): turns 2-6 read
15,630 and wrote 2,730-2,890 (84-85%), from 9,965 read and about 8,000
written (55%) with the session key alone. The compactor keeps its
50k/80k/100k layout (`cached_layout_at_marks`).

## Compactor routes

### Pi and OpenCode with Morph Ultra

Choose the Morph Ultra account under Pi or OpenCode in the summary
picker. Chief can send text summaries and the startup probe straight to
that account's configured Chat Completions endpoint. This skips agent
startup and tools. The request contains the summary instructions, the
selected memory for the node, the input and any size correction. Turns,
image descriptions, reaction classification and memory reviews keep
their own routes.

The nightly review updates durable memory files. It follows the active
review harness independently of the summary picker. For Pi with a Morph
Ultra model, Chief can run this review as a text request without tools.
It shares the model's rate limit with summaries and records usage as
`memory_review`. If Pi extensions could change the account, the review
stays paused. To explicitly select the static Pi profile for the review,
set `OPTCHAT_MEMORY_REVIEW_MODEL=direct:morph-ultra/morph-dsv41flash`
when launching Chief with Pi. This override requires an active Pi review
route. It does not apply to reactions, images or other harnesses.

Chief reads a literal HTTPS endpoint and key together from Pi's
`~/.pi/agent/models.json` or OpenCode's `opencode/opencode.json` in the
XDG config directory. A configured proxy stays in use. Before a call,
Chief checks the active acpmux profile, account directories and routing
rules. It refuses redirects. An explicit direct choice uses the static
provider configuration independently of extensions or plugins. If that
account cannot be used, the request fails without switching accounts.
For an ordinary harness choice, custom provider resolution stays with
the harness. Once a request is sent, an HTTP error follows the memory
retry policy without sending it again through a second transport.

For example, select Kimi K3.1 on Pi, then restore Automatic with the
second command.

```sh
cmux chief engine --compactor-harness pi --compactor-model direct:morph-ultra/morph-kimik31 --compactor-speed default
cmux chief engine --compactor-harness default --compactor-model default --compactor-speed default
```

Use `opencode` for an OpenCode account. The DeepSeek model names are
`morph-dsv41flash`, `morph-dsv41flash-1214` and the older
`morph-dsv41flash-1017` under the same `direct:morph-ultra/` prefix.
Chief only offers models listed in the chosen account. The Flash
snapshots share a [rate limit](https://docs.morphllm.com/ultra-plan).

Within a Chief, concurrent text calls share each model's input and output
budget. A request reserves an estimate and then charges actual uncached
input and output. When the provider throttles calls, workers share its
retry delay and one request checks for recovery. A long wait parks the
node so other routes can use the worker. The `node` trace records
`transport` as `chat.completions`, with token counts summed across size
retries. For providers that report it on every attempt, `reasoning_tokens`
is the part of `usage.output` spent on reasoning. A null value means the
breakdown is unavailable. Chief saves no reasoning text.

### Claude and other routes

The team subrouter serves Claude Code clients: a raw Messages API call for a
Claude model gets `429 rate_limit_error` every time (checked live on
2026-10-04), so a compactor that calls the API there builds no node that
needs a model, and every turn then reads those lines unsummarized (a turn
waits at most 1 s on compaction, see Deviations from the spec). The
default backend is acpmux. It can send eligible Pi and OpenCode Morph
summaries directly over HTTPS before opening a harness session.
`OPTCHAT_COMPACTOR=api` selects the separate API backend.

- On the Claude route, acpmux starts a separate session on the selected
  Claude harness for each node that needs a model. The session runs with the
  `deny-all` policy and the compactor's own acpmux presets
  (`optchat-compact-<home id>-slot-<k>`, one per slot), which it requires: when acpmux refuses the
  preset, no compactor session starts (a setup error: the node is stuck at
  once, no turn waits for it, it is retried every 5 min, and the probe says
  why), so a node never runs with the user's `~/.claude` hooks,
  MCP servers or auto-memory. The preset sets `CLAUDE_CONFIG_DIR` to
  `optchat/compactor-claude` (not the turn agent's) and turns off
  auto-memory, CLAUDE.md files, bundled skills and Claude Code's own refusal
  fallback. The cwd is a slot directory under the system temporary
  directory, outside any directory with instruction files, whose
  `.claude/settings.json` denies every built-in tool (the interactive ones
  included; a denied tool leaves the model's tool list), disables all hooks
  and auto-memory. The first prompt follows the cached layout (see
  [Compactor cache](#compactor-cache)) when acpmux took the presets' `systemPrompt`,
  else the old layout: the compactor's system text, the context pieces and
  the step. Each retry uses a fresh session with the original prompt
  and the latest correction. It takes a ready warm session when possible
  and otherwise reuses the slot the node holds.
  The reply text is the line, with a lead-in line ("Here is the line:") dropped. When the node
  is built or fails, the session is killed with purge and Claude Code's
  transcript of it is deleted, and host.log gets one line with the node's
  seconds, prompts and token use (`compactor node <id> (<model>): 9.8 s, 1
  prompt(s), uncached .. cache write .. cache read .. output .., $..`). At
  most COMPACTOR_SESSIONS (4 by default) compactor sessions prompt at once, main and
  fallback model together; the main compactor keeps up to WARM_SESSIONS (4)
  of them started ahead while no node waits, so the next turn's nodes prompt
  a ready Claude Code process (one node per session: each node needs a
  fresh conversation); warm sessions end after 10 minutes without
  compactor work. OPTCHAT_COMPACTOR_SPARES adds slots where warm sessions
  start ahead during a backlog; it is 0 by default (no gain measured, see
  Import time below).

  Import time (cmux-lawrence-2, 2026-10-09, 2,020 messages, 16 sessions,
  Claude Code 2.1.295, Haiku 5.5): 24-28 min, against the reference
  client's 3.8 min. Per node, the model answers in about 0.9 s to the first
  token and about 2 s per prompt, but every prompt starts a new Claude Code
  process (3.7-7 s), and merges take 3.4-4.4 prompts on average (size
  retries), so session starts are about half of the slots' busy time
  (3.0-3.5 h of starts against 3.1-3.3 h of prompts over the import). No
  slot change helps: 32 sessions took 29.7 min (more memory, 6.4 GB), a
  retry that keeps its slot 28.1 min, and 4 spare sessions started ahead
  26.0 min (175 of 1,207 starts hidden, about 1 GB more); run-to-run noise
  is about 2 min. The time goes to one Claude Code process per call; the
  reference calls the Messages API directly. Claude Code's start-up network
  calls are most of a bare start under load (stub server, 16 at once: 3-4.6
  s p50 and up to 17 s, 0.75 s and 1.2 s with
  CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1), but in a real import the
  variable did not help: session start p50 11.9 s and 41.3 min with it,
  10.6 s and 35.8 min without (2026-10-10, same corpus), so the compactor
  does not set it. A real session start is mostly acpmux and session setup,
  not Claude Code's own start-up.
  Nothing pretends to be Claude Code and no API key is involved:
  the harness signs in as it always does.
- `api`: the Messages API at `OPTCHAT_ANTHROPIC_BASE_URL` with
  `OPTCHAT_ANTHROPIC_API_KEY` (or `ANTHROPIC_API_KEY` off the subrouter),
  for an endpoint that takes API calls.

At start the host builds one probe node through the chosen route, with the
main model and then the refusal fallback model, and on the acpmux route
checks that the session's Claude Code offers no tool and no MCP server (its
`system/init`, which acpmux records). When any of that fails (acpmux down,
the harness not signed in, a 429, an unserved fallback model, a tool left
on), host.log gets one `The memory compactor cannot build summaries ...`
line and the Chief conversation gets the same text once, instead of a
silent wait later.
Checked live on 2026-10-04 on cmux-lawrence-2 against a private acpmux
daemon (claude-sr, Claude Code 2.1.287, `claude-sonnet-5-5`), with
`cargo test --release --test live the_acpmux_compactor -- --ignored`:

| call | seconds | uncached | cache write | cache read | output | cost |
| --- | --- | --- | --- | --- | --- | --- |
| probe (empty view) | 1.6 | 2 | 2,442 | 0 | 28 | $0.006 |
| one node, full-size view (127 KB) | 3.7 | 2 | 48,080 | 1,175 | 124 | $0.122 |
| a 120-line message (empty view) | 2.4 | 2 | 5,766 | 1,175 | 86 | $0.016 |

The probe's isolation check passed (no tool, no MCP server), and no
compactor transcript was left in either Claude home. Before the deny list
moved into each slot's project settings, the same probe offered 26 tools
and cost 37,436 cache-write tokens.

**Cost.** In the old layout a node pays for its whole view at the
cache-write price: about 48k tokens and $0.12 at full size, and about 4 s,
of which about 1.5 s is the harness start. Nothing carries the view from
one node to the next (only Claude Code's own 1.2k-token prefix is read
back). Summaries run at roughly 1.2 nodes per message, so a full memory
costs roughly $0.15 per message in compactor calls, $150 a day at 1,000
messages; level-0 nodes run one at a time (rule 3), so a burst of tool
steps can keep the next turn waiting by about 4 s per step. The cached
layout cuts a node whose view is unchanged up to the 100k mark to about
$0.035 (measured below).

## Compactor cache

acpmux with preset `args`, `systemPrompt` and `cache_control` forwarding
(landed on `feat-cmux-next` at 3a6d7b3ec59) lets each node read most of
its view from the cache. Each slot preset (Claude harnesses only) carries
the args `--tools "" --strict-mcp-config --no-session-persistence` and a
`systemPrompt` the node sets before its session starts (acpmux writes the
file into its own preset directory, never the slot directory the agent can
write, and checks its sha256 at the start). A node in the cached layout:

1. The slot preset's system prompt: the compactor's system text, a blank
   line, and the context up to its first cache mark (50k characters). It replaces
   Claude Code's default system prompt, whose cwd and date lines made every
   node (8 slot directories) miss the cache, so the cache now crosses slots.
2. The first prompt: the context from 50k on, one block per piece, with ONE
   `cache_control` marker (`{"type": "ephemeral"}`) on the piece that ends
   at the last mark (100k, else 80k; no marker when only 50k exists, since
   Claude Code's own breakpoint covers the system prompt), then the step.
   Size-loop retries stay in the session, unchanged.

Measured live on 2026-10-04 on cmux-lawrence-2 (claude-sr through the team
subrouter, Claude Code 2.1.287, `claude-sonnet-5-5`, a private acpmux daemon
built from #17283, the blocks built by `cached_prompt`): two consecutive
nodes of a full-size view (127 KB, marks at 49,857, 79,817 and 99,977),
identical up to the 100k mark, the second in another slot directory:

| node | seconds | uncached | cache write | cache read | output | cost |
| --- | --- | --- | --- | --- | --- | --- |
| first (cold) | 3.9 | 2 | 48,079 | 0 | 160 | $0.122 |
| next, same view up to 100k | 4.2 | 2 | 10,771 | 37,671 | 46 | $0.035 |

Both sessions reported no tool and no MCP server, and no transcript was
written. The cache lasts 5 minutes, so it pays only when nodes come close
together (they do in a burst, which is when cost adds up).

Trade-offs and risks:

- **The 80k mark is lost.** Claude Code places 3 of the API's 4 cache
  breakpoints itself, also with a replaced system prompt,
  checked live: three markers of ours got `400 A maximum of 4 blocks with
  cache_control may be provided. Found 6.` One marker is all a node gets, so
  it sits at 100k; a node whose view changed between 80k and 100k reads only
  the system prompt (up to 50k) back, about $0.075 at full size instead of
  $0.035 (cache research, 2026-10-04).
- **A fourth Claude Code breakpoint.** If a later Claude Code places all 4,
  every marked prompt fails with that 400. The compactor then ends the
  session, retries the node once in a fresh session without the marker, and
  logs `compactor node <id>: Claude Code refused the cache_control marker
  (...); retrying without it, and the next 10 nodes go without it`; those
  nodes skip the marker (only the system prompt is cached), then the next
  node tries it again.
- **Feature detection.** The host installs the presets with their args and
  a seed `systemPrompt`; an acpmux that does not know a key refuses it
  (`unknown preset key "systemPrompt"`), host.log says `acpmux refused the
  systemPrompt of preset ...; installed without it`, and turns and nodes
  keep the old layout. A non-Claude harness gets neither and the old
  layout.

**claude-sr resets `CLAUDE_CONFIG_DIR`.** `sr claude proxy` points Claude
Code at the user's `~/.claude` whatever the session's env says (checked
live: transcripts land in `~/.claude/projects/`, and deny rules in the
preset's configuration are not applied). So on claude-sr the isolation
presets change little: what isolates a session is its cwd's project
settings (applied, checked live) and the env flags that sr passes through
(not checked one by one). Compactor sessions therefore get their deny list,
`disableAllHooks` and no auto-memory as project settings in each slot
directory, `end` deletes the transcript from `~/.claude/projects/` too, and
the probe's tool and MCP check is the guard. Turn sessions get the same
three switches and the transcript retention in their project settings, but
the user's `~/.claude/CLAUDE.md` and MCP servers can still reach a turn on
claude-sr. The isolated configurations work as described for a harness
that keeps `CLAUDE_CONFIG_DIR`.

The native engine still needs an endpoint that takes API calls; through the
subrouter it gets the same 429 (`--test live two_native_turns` repeats it).

## Remote-origin messages

Taelin gives his Chief tasks from his phone. In cmux a paired device (the
iPhone, another Mac) reaches the Chief conversation through the session
daemon's remote relay as participant `remote_<install>`, and the owner stamps
each message it sends with `origin: {kind: "remote", install}`. The shared
wake rule (`cmux_chief::rules::wakes`, also used by the P1 Rust Chief) still
refuses every such message. The Chief uses `wake::chief_wakes`: the shared
rule for local messages, plus a remote-origin gate, default deny, that
passes a device message only when all of these hold:

1. `origin` is `Remote { install }` and the author is exactly
   `remote_<install>` (the owner stamps the origin from the op's actor, never
   from the request; a local author with a remote origin, a device author
   without one, or a mismatched install is refused);
2. the author is a human participant of this conversation with `person:
   "user_local"`: the daemon's system-only pairing path is the only way to
   create that participant, and it does so only for an install the server
   owner paired with their own account. A device of another person or of no
   person, or a non-human participant, is refused;
3. the message is not retracted and the Chief participates;
4. the shared rule's conversation test with humans counted as persons: one
   person and the Chief, a DM, a mention of the Chief or a reply to one of
   its messages. A device message in a group without a mention is not logged.

The Chief never asks a person before it acts (Lawrence, 2026-10-20: "remove
all chief approvals. chief should never have to ask for approvals"):

| The turn | Policy |
| --- | --- |
| The owner on this Mac: Home, the pet, `cmux chief -p` (same uid, `user_local` over the owner socket) | the configured one (`MUX_POLICY`, approve-all) |
| One that reads the Home workspace block (the host reads it on every turn) | the configured one |
| One a paired device of the owner started | the configured one |
| Another person wrote in it (a shared Chief, a channel), or it reads the report of a subagent spawned under such a turn | `ask`, and the host refuses every local effect at once |
| Another agent wrote it: `cmux chief -p`, `cmux chief send` or `cmux chief acp` run by an acpmux session (its `client_msg_id` names the session, `cmux_conversation::agent_sender`; the text shows `[from NAME]`) | `ask`, as for another person |

History: Lawrence added the device gate on 2026-10-05 (0654733226a, default
ask), made auto-approve the default on 2026-10-06 (8f1b5b9c65b, "i dont want
stuff to require my approval"); on 2026-10-20 asking became the default again
and every turn that read Home was gated (a4bbe5da6a1, e68aa1b4b53), Leo made
both gates opt-in (#22640), and Lawrence removed asking altogether. The
`remote.ask`, `home.ask` and `remote.autoApprove` settings are gone: the host
ignores them in an old settings file and drops them at its next write.

In a turn another person started, the turn session runs with acpmux policy
`ask` and the host answers each permission request at once. Nobody is asked:
there is no approval card, and an `allow` or `deny` message is only a message.

- Allowed: the memory tools (`mcp__optchat__zoom`, `date`, `version`) and the
  Chief's own tools that stay in the conversation: `reply`, `react`, `stop`,
  `sleep`, `spawn` (its children take the floor), `send` without
  attachments, `profile` reads (`history` or no field), and `control`
  `status`, `interrupt` with no message and `answer` with `deny`, plus a
  `tell` or `control` to a subagent that runs with `ask` itself. Plain replies need
  nothing: a reply to an agent's message goes back to it through the CLI
  that sent it.
- Refused: everything else (a shell command, a file write or edit, computer
  use, a `send` with attachments, a `profile` write or undo, a `tell` or
  `control` to an approve-all subagent, so another person cannot pass a
  command through one, and the acpmux tools `acpmux_send`, `ls`, `last`,
  `info` and `inbox_*`, so such a turn never starts a talk with another
  session).
- A refused request repeated three times in the turn stops it, and the turn
  posts one line saying so instead of its text.
- Every refusal goes to the trace (`optchat/traces/YYYY-MM-DD.jsonl`, event
  `approval`: turn, permission, tool, child, decision `deny`, option,
  approver `another person's turn`, delivered).
- Children inherit the floor, transitively. `chief agents spawn` asks the host
  for its spawn floor: `ask` while such a turn runs or while any child that
  runs with `ask` is live. The floor wins over `--policy` and `MUX_POLICY`; a
  host that does not answer gives `ask` (fail closed). Such a child is tagged
  `optchat.policy=ask`, its local effects are refused at once (the trace names
  the child), and `chief agents allow|deny` refuses to answer them. The
  host-served section 9 `spawn` takes the same floor (`Brain::spawn_policy`).
- The native engine refuses its bash and editor tools in such a turn and says
  so to the model.

Hidden local owner subagents can show an Allow once / Deny card in Home by
default. This is another view of an existing harness permission, not a new
Chief approval gate (#22747): it changes no turn or spawn policy. Only the
local native app can answer, using its person proof and a fresh click bound
to the exact pending request. Phone answers, cloud peers, turn sessions and
other-person `ask` children cannot use this path.

Once the conversation owner acknowledges the card, the request waits for the
person's Allow or Deny however long Home stays closed: it is never denied for
the 120-second no-answer deadline from #22941 (Leo, 2026-11-03: a subagent's
prompt must show in Home as an Allow/Deny card, never be declined silently).
Replayed events post no second card. The Chief can still deny or steer the
subagent, and opening its local workspace keeps the existing answer path. A
hidden request Home cannot draw as Allow once / Deny (no single allow-once and
reject-once option, a question, or a snapshot over the preview bound) opens
its subagent's workspace instead, whose tab answers it. The deadline still
applies until a card is acknowledged, to a card that was refused or retired,
and where this host makes no workspaces. A completed or replaced request
closes its card, including a late delivery acknowledgement. No Preview
Features setting is required, and there is no rollout polling timer.

Policy analysis (the relay rules of this repository's CLAUDE.md):

- Local command or content execution. No relay command, allowlist entry or
  parameter is added: the device still uses only the relay's existing
  conversation commands (`message.send` with text parts), whose gate refuses
  command-bearing params and non-text parts. A device message reaches a turn
  as the user's words and runs with the normal policy, like a message typed
  on the Mac. Only the owner's own person reaches a turn as the owner; another
  person's text never runs a local effect.
- Accepted risk: a stolen or compromised paired phone can run local commands
  on the Mac through the Chief until its pairing is revoked. Revoke it in
  cmux Settings > Server > Devices (the relay refuses its new streams at once
  on `host.revoke`).
- Accepted risk: ambient Home text (terminal screens, titles, URLs any local
  process can write) reaches every turn, so a prompt injected there runs with
  the owner's policy.
- Accepted risk: a subagent report or a startup failure of the owner's own
  subagent reaches the next turn with the owner's policy; only a subagent
  spawned under another person's turn holds the turn that reads its report.
- Access to unowned objects. Nothing is opened: the relay already scopes
  every id to conversations that list the install, and the Chief answers
  only in the conversation the message came from.
- Local-state exposure. A turn's reply can include local state (file
  contents, command output) as it does for a local message: the same
  exposure the device already has as a participant.

Tests: `tests/remote_wake.rs` (every refusal above, the mention rule, and a
device message logged and answered end to end) and `tests/approval_gates.rs`
(the owner's turns never ask, even with every old gate in the settings file;
the old settings are refused and dropped; another person's turn refuses
local effects at once, allows the memory and conversation tools, posts no
card and traces each refusal; a refused request repeated three times ends
the turn with a line; a child or a section 9 subagent spawned in such a turn
takes the floor and is refused without a question).

## Multiplayer rights, audit and caps

Design: cmuxterm-hq `plans/multiplayer-chief/DESIGN.md` (Lawrence's rights
table, `/audit` and `/cap`) and leo-workspace `design/multiplayer-chief.md`.
Code: `src/rights.rs`, `src/audit.rs`, `src/brain/rights_gate.rs`. On by
default; `OPTCHAT_RIGHTS=0` turns it off (the floor above still holds).

**Who may prompt.** Watching a shared Chief is always allowed. Another
person's prompt runs on the owner's model login, so it runs only when the
owner declared a commercial login (`/auth api-key|bedrock|vertex|foundry|team|enterprise`)
and listed that person in `$MUX_HOME/optchat/rights.json`. On a personal
subscription (the default, and what an undeclared login counts as) another
person's message is a suggestion: the host answers "Not run: ... a suggestion"
and no turn runs. A request from another person's Chief is held to the same
rule on this Chief's login.

**What they may trigger.** A listed person's turn still runs under the ask
floor. Each tool call passes the turn session's hook (`optchat-chief
rights-hook pre|post`, put in the turn folder's project settings): the host
allows a call every non-owner author of the turn holds a grant for
(`Read(/dir/*)`, `Bash(ls*)` and other read-only commands with plain
arguments only, `WebFetch`,
`mcp__server__*`), and denies the rest. A hook that cannot reach the host
gives no answer, so the call reaches the floor and is refused (fail closed).
No grant writes `$MUX_HOME/optchat` (the table, the audit). An approver
(`/approver PERSON on`, the owner only; never a Chief) runs as the owner.

**Audit.** `$MUX_HOME/optchat/audit/audit.jsonl`: every call of every turn
(before: allow or deny and why; after: the output's SHA-256 and size), every
refusal, every rights change and each turn's spend, with who, the turn, the
host and the cwd. Each record carries the hash of the one before it;
`optchat-chief audit verify` (or `/audit verify`) walks the chain. `/audit
[N] [PERSON]` in chat: the owner and approvers see everything, anyone else
their own records.

**Caps.** `/cap USD|off` (the Chief, every turn) and `/cap PERSON USD|off`
(a person's turns), per local day, from the audit's `spend` records. A
message over a cap gets one line and no turn; `/cap` itself always answers.

**Chat commands** (answered by the host, no turn): `/rights`, `/audit`,
`/grant PERSON PATTERN...`, `/revoke PERSON [PATTERN...]`, `/approver PERSON
on|off`, `/cap ...`, `/auth KIND|auto`. The CLI does the same:
`optchat-chief rights ...`, `optchat-chief audit [verify|head]`.

**Chief to Chief across people.** A peer Chief's message (peer_chiefs.rs) is
`chief:<name>`'s request: stamped with the person the owner says it acts for
(`owner` in its table entry, never the request's word), run under the floor
with that Chief's grants, and answered with `tell("chief:<name>")`, the one
`tell` its turn may make. A Chief in a shared group conversation is
`chief:<participant>` the same way.

## Deviations from the spec

Taelin's updated recipe (gist 3c190e0, 2026-10-08) is followed for the view
(due from the pair's last message, the 128 KB -> 64 KB sawtooth, the view
saved at every message and never rebuilt), the compaction view (16-32 KB),
the ready queue for compactions, the one system
prompt for turns and compactions, the 4-line cache blocks and single-flight. The replay
test `optchat-core/tests/cache_replay.rs` pins the cache rate: turns 99.3%,
compactions 98.1% of their prefix (spec: 98.6% and 96.2%). What differs:

- Section 6, settle (chief 2026-10-10: at most 10 s; hq-6d 2026-10-14, after
  "the chief responds too slow": at most 1 s). The spec starts no turn before
  every view line is a summary. Here a turn waits at most `SETTLE_BOUND` (1 s)
  for lines still building. A recent user message gets priority for a
  preview of up to 768 bytes, with room for 20 such messages. Tools and
  replies have separate limits. A long preview keeps both ends. Other
  pending lines can still show placeholders. `zoom` opens the original.
  By default Chief admits four summary jobs when idle and two during
  a turn. Jobs already in progress can finish. A node the compactor cannot
  build at all (a setup error such as a missing acpmux preset or a refused
  harness, or a request error on every try) is stuck at once and holds no
  turn; a transient failure (a session that does not answer under load)
  is stuck after `COMPACT_TRIES` and retried quietly, and a request the API
  refuses as too large keeps its input, cut to the room, as the line. Neither holds a
  turn; the Chief status says why. The class rule: a user message never
  waits more than 1 s on the compactor (a turn's start and `spawn` alike).
  A deferred turn's cache mark covers previews and placeholders, so the
  next turn, which reads the summaries there, misses the cache from that
  line on once. At 1 s, more turns defer: a quick follow-up may read the
  previous turn's long messages as previews and spend a `zoom` on
  them. `PROGRESS_TICK` (2 s) is longer than the bound, so `settle.json`
  (the app's "Organizing Chief history") never shows. Measured 2026-10-14
  (chiefux on cmux-lawrence-2, 7 turns with a 3-message burst): settle
  13-22 ms, no deferred turn, no zoom call; a busy compactor (an import) is
  not measured.
- **A slow session start.** The Chief's own sessions (its turns and the
  compactor's) ask acpmux to wait on the harness (`waitStart`) instead of a
  wall clock: a loaded machine slows a start down, and killing it there loses
  the start and the turn. acpmux ends the start once the harness has used no
  CPU (under 5 ms per 10 s: a launcher's own runtime ticks are no work), with
  no thread ready and no page read in, for 5 minutes. A turn's wait still ends
  on a stop or the turn's limit, and past 30 s `settle.json` has
  `startingSecs`: the app says the machine is busy and the Chief is still
  starting. A turn whose start acpmux ended that way posts no diagnostics: its
  person's message waits in the reply ledger, whose retry turns start a fresh
  harness and, if none starts, say so in plain words (#36028).
- **Turns paragraph.** The spec says "do the user's tasks yourself ... use
  subagents only when the user asks". The Chief's base prompt replaces that
  paragraph with `prompt.rs` `CHIEF_TURNS`: keep turns short, give builds,
  tests, many tool calls and long work to one subagent per ask, hand the
  rest on after about 8 tool calls. `optchat_core::TAELIN_PROMPT` stays the
  spec text for its other users (optchat-host's Taelin/Cmux prompts, wasm,
  cache replays).
- **Claude Code compactor tools.** Compactions send the turns' system text,
  but a compactor session keeps `--tools ""` and deny-all (isolation), so
  on the Claude Code route its tool prefix differs from the turns' and it
  does not read the turns' entry; compactions still read each other's.
  The native engine with the API compactor sends the same system and tools
  (tool_choice none).
- **Kinds.** The log keeps `talk` for the agent's replies (the spec renames
  it after the agent) and logs a subagent's report as a `user` message
  starting "[id] " (the spec's `work`): old nodes say `talk:` forever, and
  an older binary refuses an unknown kind. The prompt names both.
- **System prompt.** No paragraph on computers (no device tools), no
  `zoom("Name")`; the mid-turn line says messages arrive between tool calls.
- **view.json** is the `memory/checkpoint` state row of the SQLite store,
  written after every message.
- **Single-flight** releases waiting calls at the writer's response start
  (on acpmux: its first streamed output), and the prefix then counts as
  written for 5 minutes, so later calls on it go at once.
- **Model.** Automatic follows the turn harness when supported. Claude
  routes use Haiku by default. Other supported harnesses use the turn
  model or their own default. Choose a separate harness and model for
  summaries in Home or with `cmux chief engine`. The saved fields are
  `compactor_harness` and `compactor_model`. Host environment settings
  take precedence. A direct Morph summary uses the selected Pi or
  OpenCode account. Reviews, image descriptions and reaction checks
  have separate routing and can use a different model.
- **Width.** The core can look ahead 64 messages per side of an import.
  The host limits work that needs a model across both sides. By default
  it admits up to four jobs when idle and two during a turn. A job
  already started can finish. A summary that fits without a model call
  needs no slot. One job can make several requests to meet its byte limit.
- **Long messages.** A message over 200,000 characters is still logged
  whole and cut in its compaction call only (STEP_MESSAGE), not split.
- **Retries.** A transient error can be retried without waiting for a new
  message. Direct Morph requests share a cooldown after a rate limit.
  A setup problem can leave a node waiting for a change of configuration.
- **acpmux engine: cache marker.** Claude Code places 3 of the 4
  breakpoints, so a turn adds one, on the last whole 4-line block; codex
  has only automatic prefix caching (see Harnesses and cache layout).
- **Messages during a turn (section 7, MASTER).** Chief first tries to
  steer a new message into the current turn. If the harness cannot
  accept it, the next turn can pick it up. A follow-up lets an active
  tool finish. The owner's Stop explicitly requests cancellation.
- **cmux routing.** Every turn, the native bash tool, the acpmux daemon the
  host starts and each child's preset carry `CMUX_TUI_SOCKET` and
  `CMUX_MUX_SOCKET` set to the app's daemon (`CMUX_APP_DAEMON_SOCKET`, else
  `--daemon-socket`) and the bundled `cmux` first on PATH (src/cmux_env.rs).
  Without them the CLI guessed the untagged app from `CMUX_SOCKET_PATH` and
  a tagged build's Chief created workspaces in the user's release app.
- **Native engine: the bash tool.** Each command is its own `bash -c` (so a
  timeout kills all it started); the working directory carries over between
  commands, shell variables and exports do not. Tools are approve-all, like
  the acpmux engine's default policy; the text editor is not confined to a
  root. No MCP servers: the `cmux` CLI and `chief agents` run from bash.
- **Native engine: refusals.** A refused turn says so. Server-side
  `fallbacks: "default"` is off by default (`OPTCHAT_CHIEF_SERVER_FALLBACK`):
  the team subrouter may not forward its beta header.
- **Compactor through acpmux (section 4.2, 8).** In the cached layout the
  compactor's system text and the context's first piece are the session's
  system prompt (Claude Code's default prompt is replaced), and the context
  carries one breakpoint (100k) where the spec has three (50k, 80k, 100k):
  Claude Code keeps three of the four for itself (see Compactor cache). In
  the old layout (an acpmux without preset args) Claude Code's own system
  prompt (with its date and environment lines) comes first, the compactor's
  system text is the first block of the user prompt, the context pieces
  carry no breakpoints, and each node pays for its whole view at the cache
  write price. Measured live, see Cost and Compactor cache above. Each node
  also pays a harness start.
  Effort is `medium` on both routes, as section 4.2 says: acpmux passes it
  to Claude Code as `--effort medium` and to codex as `reasoning_effort`;
  another harness family keeps its default (`OPTCHAT_COMPACTOR_EFFORT`
  overrides this). The first request aims for roughly 55 words total.
  The host checks the byte count. An oversized draft gives the host an
  estimate of bytes per word or, for unspaced text, bytes per character.
  It uses that estimate to tighten the next request. On acpmux each size
  retry starts a fresh session with the original inputs and the latest
  correction. The direct Morph route sends a new HTTP request with the
  same inputs and correction. Neither needs a copy of the draft.
- **Huge messages (section 4.2, rule 3).** The spec sends a message whole to
  its compactor call; a paste or tool input larger than the model's context
  fails that node on every try, and rule 3 then blocks every later level-0
  node and every turn. A message longer than `STEP_MESSAGE` (200,000
  characters) shows only its first and last 100,000 characters in that one
  call (the log keeps it whole, and `zoom(id, 1)` returns it whole), and its
  line starts with `(cut: N of M characters unread) `, which the host adds.
  The model is told its reduced room (512 bytes less the prefix), and the
  size loop measures its reply against that room. Chief keeps the longest
  usable reply that fits. If no usable draft fits after five attempts, it
  favors the draft retaining the most input words, breaking ties by length.
  That draft can exceed 512 bytes. The input limit counts characters, so a cut CJK
  message can still be large in tokens (about 200k characters stays inside
  the context of the compactor models in practice, but is not checked). The
  WebAssembly build exports the cut: `compactRequest` returns `cut` and
  `room`, `sizeCheck(tries, room)` measures against the room, and
  `finishLine(cut, line)` adds the prefix.
- **Compactor refusals (section 4.1).** A node the compactor model declines
  keeps its input, cut to the room, as its line instead of being retried
  forever; no other model builds it unless `Config::fallback_model` names one. On the acpmux route a refusal arrives as acpmux
  sends it: a JSON-RPC error (code -32603) whose message is Claude Code's
  refusal text, which always links `anthropic.com/legal/aup`; a usage limit
  or an overload is not a refusal and is retried. Other failures retry with
  a growing wait; a node that fails every try, or fails with a setup error,
  is stuck: it holds no turn, it is retried every 5 min, and the
  conversation hears once which line is stuck and why (retracted once it is
  built). See the Section 6 item above for the 10 s bound.
- **Subagents (section 9).** `spawn`/`tell` follow the spec (see Subagents);
  `tell` lands after the subagent's current turn. The older `chief agents`
  children (named, any harness) still work and report alone, one
  `[name] reply` per ended turn; the prompt no longer advertises them.
- **Free nodes and JOBS (section 4.1).** The spec's pump returns as soon as
  JOBS calls run, before it looks at any node. Ours still builds free nodes
  (a short message verbatim, two children that fit together) when JOBS
  model calls run: JOBS caps compactor calls, and a free node makes none.
  The tree and the view are the same; only free nodes are not delayed.
- **Compactor reply (section 4.3).** The spec only trims the reply. On the
  acpmux route a lead-in line before the summary ("Here is the line:", a
  line that ends with a colon and has no other `: `) is dropped too
  (`strip_preamble`): Claude Code and the model sometimes write one, and it
  would become part of a permanent line.
- **System prompt (section 7.2).** Between VIEW_DOC and the user's own
  AGENTS.md there is a short cmux section (how to drive cmux, the subagent
  commands, the memory tools by name or path). It names no user and holds
  nothing per turn. The spec has the user's instructions file there; the
  section is what any cmux user would otherwise have to write into it.
- **Tool results inside an acpmux turn (section 7, CAP).** Every logged
  `echo` is capped at CAP. Inside an acpmux turn the harness resends its
  own tool result to the model, at its own size limits (Claude Code cuts
  long outputs itself), which the host cannot change; the native engine caps
  before it resends, as the spec says.
- **Who is logged (section 2: "every message").** Only human messages that
  wake the Chief are logged (`wake::chief_wakes`): in a group conversation a
  message without a mention is not. A message from the user's own paired
  device wakes and is logged (see Remote-origin messages); any other device
  message is refused. Non-text parts are not logged on this branch.
- **What the user sees (section 7, "show it").** Home gets each turn's last
  reply only; earlier replies and tool steps are in the memory (and in
  `browse`), not posted.
- **Reply keys.** `turn:optchat:<first id>:<its stamp>`: the stamp keeps keys
  unique after a memory reset or a restored backup.

## Always-on brain (cloud conversation source)

Design: `brains/DESIGN-cmux-lawrence.md` in the OptChat lab. The host can answer the
chief's CLOUD main conversation instead of the app's local one, so the Chief keeps
running when the laptop sleeps and every device sees it through its cloud Home source:

```
optchat-chief host --conversation-source cloud --cloud-install FILE --daemon-socket PATH --mux-home DIR
```

It connects to a cmux-tui daemon of its own that has `cloud-conversations-v1`
(feat-cmux-next), leases a chief token to it (`cloud-session-set`), subscribes to the
chief's main conversation and answers as `agent_<chief>`; inside the brain that id is
`agent_mux`, so the wake rule, cursor and outbox are unchanged (`src/cloud/idmap.rs`).
The token lives 600 s and is renewed 150 s before it expires and on
`cloud-session-needed`. The lease is daemon-wide: every unbound client of that daemon
acts as the chief, so never point it at a shared daemon.

Identity (once per brain host; the install key never leaves `install.json`, 0600). The
brain pairs like a cmux server (plans/cmux-next/server.md 6.2), so no session token
reaches it:

```
optchat-chief cloud pair   --install $B/cloud/install.json --api-base https://<api origin>
optchat-chief cloud status --install $B/cloud/install.json     # mints a test chief token
```

`cloud pair` makes the P-256 install key and a WireGuard key, proves the key to
`POST /v1/pair/begin`, and prints a code and four check words (never the collect
secret). In the cmux app, "Server > Add Server…" takes the code, shows the same words,
and approves it: `server.pair.approve` registers the key under the user as a `daemon`
install and adds the host to the team. The brain hears the result on the
`/v1/pair/wait` WebSocket, then waits (`--wait-chief`, default 300 s) for the app to
place a chief on it (`brain_place: {host, install}` in `chief.list`); only that chief's
token gets the rights a brain needs. `--chief default` falls back to the default chief
when none is placed (a backend without `brain_place`). A paired file without a chief
resumes at the chief step when `cloud pair` runs again.

Fallback without the app (a session token once, from where the Stack session lives):

```
optchat-chief cloud enroll   --install $B/cloud/install.json --api-base https://<api origin>
CMUX_CLOUD_SESSION_TOKEN=<the user's session token> \
optchat-chief cloud register --install $B/cloud/install.json     # install.register (session only)
optchat-chief cloud chief    --install $B/cloud/install.json --create   # default chief + main conversation
```

Memory move (both hosts stopped; `--seal` last):

```
optchat-chief memory export --mux-home OLD --out chief-memory.tar --seal
optchat-chief memory import --mux-home NEW chief-memory.tar
```

The archive is a git bundle of `optchat/chat/` (messages and summaries), AGENTS.md and a
manifest; host.json does not move. A sealed home (`optchat/MOVED`) never starts a host.

`deploy/brain/install.sh` installs three user LaunchAgents
(`ai.manaflow.chief-brain.{daemon,acpmux,host}`) under `~/.cmux/brains/chief` with
pinned binaries (optchat-chief, cmux-tui, acpmux and the Rust `cmux` CLI, all from one
build; the CLI beside optchat-chief is what the Chief's and its subagents' `cmux` calls run);
`deploy/brain/rollback.sh` removes them and keeps the memory and key.

On a shared Linux box (a fleet VM, a cmux Cloud machine), `deploy/linux-box/install.sh` installs
the same three processes as hardened systemd units under their own user, with one CPU and
memory cap over the Chief and its agents, and the `chief-box` command for pairing, the rights
table and the audit log (`deploy/linux-box/README.md`).

## Link previews

The Chief sends iMessage-style link cards, made by the sender as Messages
does (receivers never fetch). A reply line that is only an http(s) URL
(surrounding spaces allowed) becomes a `link_preview` part in its place; the
other lines stay text parts, a URL inside a sentence gets no card, and blank
lines around a card make no text part (MessagesLab's rule). A URL line inside
a fenced code block stays code. At most 16 parts: later URL lines then stay
text.

Only a URL that equals, exactly, a URL token a person wrote in one of the
conversation's last 200 messages (its text parts split on whitespace, with
leading brackets and trailing punctuation stripped, or the URL of its own
link card; never a card's title) becomes a card; a URL only the agent wrote,
or a shorter prefix of a person's URL, stays text and is never fetched, so a
model cannot be talked into making the host request an address of its
choosing. The conversation read, the fetches and the uploads run on the
preview thread's own connection, never on the brain thread; at most two
pictures decode at once. Cards go only to
an owner that advertises `link-preview-v1`; an owner that still refuses them
gets the reply's original text, unchanged, under a new key (`:text`), so a
reply is never dropped.

The reply enters the outbox at once, held while one thread fetches every
card concurrently, 8 s at most per URL (`src/link_preview`). The fetch goes
through the guard of MessagesLab's LinkGuard: http(s) on the default port
only, no credentials, no `localhost`, `.local`, `.internal`, `.lan`,
`.home.arpa`, `.intranet`, `.corp` or single-label names, and every resolved
address public (no loopback, private, CGNAT, link-local, ULA, multicast,
documentation, benchmark or reserved address, IPv4-mapped, compatible, NAT64
and 6to4 forms included; IPv4-translated `::ffff:0:0/96`, local-use NAT64
`64:ff9b:1::/48` and Teredo `2001::/32` refused outright; a name lookup
takes 3 s at most). The HTTP client's resolver IS that check, so it
connects only to the addresses checked (no DNS-rebinding gap). At most 5
redirects, each checked again, never https to http; no proxy and no cookies;
HTML up to 512 KB, stopping at `</head>`; an image up to 5 MB. The title is
`og:title`, `twitter:title` or `<title>` without a leading or trailing
`og:site_name`; the site is the page's host without `www.`; the image
(`og:image`, `og:image:url`, `twitter:image`), decoded only up to 4096 px a
side and 64 MB of memory and before the deadline, becomes a JPEG of at most
512,000 bytes, uploaded as an attachment record of the conversation
(`conversation-attachment-upload`, on its own connection from the preview
thread, never the brain's) and named by the card. A failed fetch
leaves the card with its URL only. The hold ends when the previews arrive or
after 12 s (`OutboxEntry::previews_until`), also after a restart, so a reply
never waits longer. The cloud conversation source has no upload yet: its
cards carry title and site without a picture. `OPTCHAT_CHIEF_LINK_PREVIEWS=0`
turns cards off.

## Tests

Only boundary tests are kept (the binary, real sockets, child processes,
the shared corpus, live and replay checks, benches). Run them on a Blacksmith Testbox (`skills/blacksmith-testbox/SKILL.md` in a
cmux checkout), in each of optchat-core, optchat-host and optchat-chief:

```bash
umask 022; cargo test --release; cargo clippy --release --all-targets -- -D warnings; cargo fmt --check
```

`tests/harness.rs` covers the harness switch, the Claude turn layout (preset system prompt, one marker, no CLAUDE.md, the 4-breakpoint rerun, the old layout), the codex turn layout and AGENTS.md, both usage shapes (also when the answer follows `turn_end`), `chief zoom`/`date`, and the `cmux.chief` tags;
`tests/acpmux_wire.rs` (preset args, `systemPrompt` and their feature detection, session tags included) and `tests/daemon_wire.rs` run the real clients against
fake servers on Unix sockets; `tests/lock.rs` runs the binary against a held
lock; `tests/mcp.rs` runs `optchat-chief mcp` against a live test memory;
`tests/crash.rs` aborts a child process (`OPTCHAT_FAULT=<point>[#n]`) at
each transaction boundary of logging a message and folding a turn and
checks that a fresh brain logs each message and step exactly once, and that
an old host.json moves into the database once; `tests/backup.rs` pushes to a
local bare repository (holds on a secret, retries offline, never forces).
In optchat-host, `tests/bench.rs` is
the ignored benchmark above.

### First-turn cost guard

A gate step of optchat-chief changes (not of every CI run): a new Chief's
first turn must stay under 50,000 input tokens. `scripts/ci/chief-first-turn-cost.sh`
runs the production trio on a scratch brain (`measure/chief_driver.py`,
smoke turn `s01`) with Claude Code against a local stand-in
(`measure/first_turn_cost.py proxy`) that answers with one canned reply,
so no model runs and no credential reaches the worker. It then counts each
recorded `/v1/messages` request with `count_tokens` on the team subrouter
(the request's own `anthropic-beta`, so deferred tools count as the API
counts them) and fails over the limit, or when no request names a cmux MCP
tool (the server never reached the turn). `force_full_tools=1` proves it
red: a `--settings` file turns tool search off, the behavior before
`session_dir::TURN_SETTINGS_ENV`, and every cmux MCP tool loads with the turn.

```bash
gate-run.sh --head "$HEAD_SHA" --out /tmp/gates/$HEAD_SHA.json -- \
  ~/.local/bin/cmux-ci run --class isolated --script scripts/ci/chief-first-turn-cost.sh --ref "$HEAD_SHA" \
  --key chief-first-turn-${HEAD_SHA:0:8} --arg=count_url=http://ROUTER:PORT --timeout 6000
```
