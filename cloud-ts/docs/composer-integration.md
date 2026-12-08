# Cloud v2 from the cmux next composer

With the switch on, a person picks Cloud (or Auto) in the composer exactly as today and the chat runs on Cloud v2.
With it off, nothing in the existing Cloud path runs differently. This page maps how the composer reaches Cloud
today, names the seam Cloud v2 plugs into, says how to turn it on, what was verified, what each composer behavior
does today, and what the bridge still needs from Cloud v2.

## Turn it on

```sh
cd cloud-ts
env -u BUN_OPTIONS bun install
env -u BUN_OPTIONS bun run start                               # control plane, local driver, http://127.0.0.1:4780
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts enable      # the switch: writes the cloud-v2 harness profile
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts status
env -u BUN_OPTIONS bun apps/cmux-bridge/src/cli.ts disable     # off again: removes the profile
```

The switch is one file, `cloud-v2.toml`, in cmux's harness folder (`~/.config/cmux-next/harnesses/` on macOS). cmux's
agent daemon watches that folder, so on and off need no restart. A DEV build keeps its own harness folder in its
own agent-daemon home (`<home>/harnesses`); name it with `--dir`, and the profile then never shows in another build.

`enable` options, each also read from the environment when the flag is absent:

| Flag | Environment | Meaning |
| --- | --- | --- |
| `--url URL` | `CMUX_CLOUD_V2_URL` | Control plane address. Default `http://127.0.0.1:4780`. |
| `--token T` | `CMUX_CLOUD_V2_TOKEN` | Bearer token, written into the profile. For local use only. |
| `--token-keychain` | | The profile reads the token from the system secret store; `cmux harness secret set cloud-v2 CMUX_CLOUD_V2_TOKEN` stores it. |
| `--agent claude` | | Agent a chat runs when the Cloud pick names none Cloud v2 has. |
| `--size sm` | | Machine size when the Cloud options name none. |
| `--models a,b` | | Model ids to offer while the control plane reports no harness (no machine is linked yet). |
| `--dir DIR` | | Harness folder to write to. |
| `--state DIR`, `--debug FILE` | | Where the chat-to-thread map is kept (`~/.cmux/cloud-v2`); a log of every ACP message. |

### The setting and the env switch

`cloud.backend` is a cmux setting with the values `v1` (default) and `v2`. It is one row of the settings schema
(`schemas/settings/source/machines.json`), so the palette's Set Setting, `cmux settings set cloud.backend v2` and the
MCP settings tools all reach it. The agent daemon reads it at each harness discovery
(`cmux-tui/crates/acpmux/src/config/discover.rs` `add_cloud_v2`): with `v2` it offers the bridge as a built-in
`cloud-v2` harness, and the page then routes Cloud sends to it as with a profile file. A profile file named
`cloud-v2` still wins.

| Environment (of the daemon) | Meaning |
| --- | --- |
| `CMUX_CLOUD_V2=1` / `0` | On or off, over the setting. |
| `CMUX_CLOUD_V2_URL` | Control plane address the bridge uses. |
| `CMUX_CLOUD_V2_TOKEN` | A bearer token given outright. With none the bridge signs in as the cmux account. |
| `CMUX_CLOUD_V2_BRIDGE` | The bridge to run: a program, or `…/apps/cmux-bridge/src/main.ts` (run with `bun`). Without it: `cmux-cloud-v2-bridge` beside the daemon binary, then on PATH. No bridge found: nothing is offered. |

Sign-in with no token typed: the built-in profile gives the bridge `CMUX_CLOUD_V2_TOKEN_COMMAND`, the argv
`[<cmux CLI>, "--json", "auth", "token"]` (the CLI the daemon already mints Cloud v1 tokens with,
`login_env::cmux_cli`). The bridge runs it when it needs a token (`apps/cmux-bridge/src/auth.ts`): the account JWT
is kept in memory only, replaced a minute before it runs out and once on a 401, and the live socket reads the
current one on each connect. The control plane takes it when `CLOUD_TS_JWT_ISSUER`, `CLOUD_TS_JWT_AUDIENCE` and
`CLOUD_TS_JWT_JWKS_URL` name cmux's identity provider. A signed-out cmux fails the prompt with "Sign in to cmux to
use Cloud v2".

Included models (cmux NEXT Plus, Pro and Max, on by default): the bridge also hands each minted account token to the
model route (`model-route` `account.token`), so a Claude chat with no login of its own runs on the models the
person's plan includes, through the cmux platform's router, counted in the plan's credits (DESIGN.md "Model
route"). A control plane that trusts cmux's identity sets `CLOUD_TS_INCLUDED_UPSTREAM` to the same platform's
`https://<platform>/v1/inference`. A fixed `CMUX_CLOUD_V2_TOKEN` (an API token) hands nothing on.

State on 2026-12-02: the setting row, its strings, the schema export, the daemon code and its unit tests are
written; the daemon code is **not compiled or run** (this Mac refuses local cargo builds), so the setting and
`CMUX_CLOUD_V2=1` are unproven in an app. No shipped app carries a compiled bridge yet. What turns v2 on in an app
today is still the profile (`enable`) or, for one app copy only, an `agents.harnesses.cloud-v2` entry in that copy's
own settings file.

## How a composer chat reaches Cloud today

```mermaid
flowchart TD
  P[Composer page<br/>webviews/src/agent-session/acpmux] -- "local chat: ACP JSON-RPC<br/>session/new, session/prompt, ..." --> A[acpmux on this computer]
  A -- "ACP on stdio" --> H[Harness process<br/>claude, codex, a profile's command]
  P -- "Cloud pick, first send:<br/>cloud.startChat (native bridge)" --> S[App: CloudStartChat]
  S -- "plan, pin, copy folder (cmux CLI)<br/>create machine (cloud.machine.place)" --> B[Cloud API]
  S -- "carrier to the machine,<br/>open chat on its daemon" --> R[Machine: daemon + its own acpmux]
  P -- "after the start: the same page protocol,<br/>translated to daemon verbs over the carrier" --> R
```

1. **Composer.** The Where menu's Cloud row sets the run mode `cloud`
   (`webviews/src/agent-session/acpmux/EnvironmentPicker.tsx`, `sandboxRun.ts` `RunMode`). Auto asks this
   computer's acpmux where the chat goes (`_acpmux/place_chat`, `autoWhereModel.ts`) and then takes the local path or
   the Cloud start. On Send with Cloud picked, `pane/PaneComposer.tsx:1196` builds the start from the Cloud picks
   (agent and model `cloudAgentPick.ts`, mode `cloudModePick.ts`, effort and account `cloudRun.ts`
   `cloudPickExtras`, size, snapshot, variables and tool servers `cloudOptions/`) and calls `sendToCloud`.
2. **The start call.** `pane/useCloudSend.ts` (`beginCloudSendWith`, line 276) keeps one key per start, draws the
   start card, and calls `startCloud(request, key)` (line 342). `startCloud` is built once in `App.tsx:4960`:
   folder grant, readiness gate, the pick's local session, the compose reservation, then the native call
   `cloud.startChat` (`cloudRun.ts:337` `startCloudChat`). The call answers ok once the chat is open on its machine,
   or an error code (`cloud_start_failed`, `cloud_plan_required`, `run_on_this_mac`, ...).
3. **App.** `cloud.startChat` is handled in Swift (`CmuxNextApp/Cloud/CloudStartChat.swift`): it asks the bundled CLI
   for a plan (`cmux link start-chat plan`, `cmux-tui/crates/cmux-tui/src/link/start_chat_cli.rs`), creates or
   claims a machine through the Cloud app server (`cloud.machine.place`, `cmux-cloud-start-core/src/create_flow.rs`),
   copies the chat's folder, connects the carrier, and opens the chat on the machine's own daemon.
4. **The chat itself.** A Cloud chat is an ACP session in the machine's acpmux. The page speaks the same protocol
   it speaks to the local acpmux; the app translates it to daemon verbs over the carrier (`AgentTabRemoteHost`,
   `cmux-acpmux-remote-wire`). Which host a tab talks to is the app's `AgentPaneHostProviding`.

**What the page consumes.** For the start: the `cloud.startChat` answer, plus host progress events that fill the
start card's checklist and clock (`cloudStartProgress.ts`, `cloudStartViewModel.ts`). The card stays until the
chat's first row is drawn (`cloudStartOpened.ts`), so an ok answer followed by a session with a row is the whole
hand-off. For the chat: acpmux's session snapshot and event stream (`_acpmux/attach` with `eventStream`), which carry
ACP `session/update` records (text, thinking, tool calls), permission requests, modes, models and config options,
the queue, and turn ends. Machine state (paused, waking, deleted) and the Cloud-only chrome (machine chip, wake
card, terminals, Move to Cloud and Bring Back) come from the app and from acpmux's own Cloud code
(`acpmux/src/auto_session`, `hub/transfer_out.rs`), not from the session stream.

## The seam

Every chat the composer renders is an ACP session of a harness process that acpmux starts. A harness is a program
plus arguments and environment, and a person can add one with a profile file (`docs/add-your-harness.md`,
`cmux-tui/crates/acpmux/src/config/profiles.rs`). That is the narrowest boundary where a second backend fits, and it
needs no Rust or Swift:

- **The bridge** (`cloud-ts/apps/cmux-bridge`, TypeScript) is a harness. It speaks ACP on stdio to acpmux and the
  Cloud v2 client protocol to the control plane, and presents each Cloud v2 thread as an ACP session. acpmux
  journals, queues and replays it like any other chat, and the page renders it with no page change.
- **The route** (`webviews/src/agent-session/acpmux/cloudV2.ts`, TypeScript) is the one place the page chooses
  between the two backends: `cloudV2Start` wraps `startCloud` (`App.tsx:4975`, passed on at `App.tsx:5351`). While
  acpmux's catalog lists the `cloud-v2` harness, a Cloud start opens a chat on that harness through the page's
  existing harness switch (`harnessSwitch.ts:412` `switchTo`) and sends the prompt there. It answers with
  `cloud.startChat`'s contract, so the start card, prompt hand-back and Retry are the existing ones. Without the
  harness, the wrapper calls `startCloud` and returns its answer: the existing path, unchanged.

The only other edit to existing code: with Cloud v2 on, the page reserves no warm machine of the current Cloud while
the person composes (`App.tsx:4689`, `App.tsx:4950`).

```mermaid
sequenceDiagram
  participant P as Composer page
  participant A as acpmux (this computer)
  participant B as Bridge (harness process)
  participant C as Cloud v2 control plane
  P->>A: session/new {harness: cloud-v2}
  A->>B: initialize, session/new
  B-->>A: sessionId, modes, models, config options
  P->>A: set model / mode / effort / machine size
  A->>B: session/set_model, set_mode, set_config_option
  P->>A: session/prompt
  A->>B: session/prompt
  B->>C: POST /v1/threads {prompt, agent, model, effort, mode, size, repo}
  B->>C: WS /v1/live: sub
  C-->>B: snapshot + events (text, thinking, tool, permission, turn_end)
  B-->>A: session/update, session/request_permission
  A-->>P: event stream
  B-->>A: prompt result {stopReason}
```

How the bridge maps the two protocols (`apps/cmux-bridge/src/bridge.ts`):

| ACP (from acpmux) | Cloud v2 |
| --- | --- |
| `session/new` | Nothing yet. The chat gets an id; the thread is made with the first prompt, so an opened, unsent chat costs no machine. |
| `session/new`, `session/load` answers | The pickers: `GET /v1/harnesses` before the thread exists (every installed harness's models as `<agent>/<model>`, the chat's harness's modes, efforts and other settings; a harness no machine has started is probed), the thread's `options` after. |
| `session/set_model` `<agent>/<model>` | The agent and model of the start. `<agent>/default` is the agent's own default model. After the start, the model only. |
| `session/set_mode`, `session/set_config_option` `effort`, `cloud_machine_size`, a harness's own setting id | Mode, effort, size and other settings of the start. Mode `default` is the harness's own default and is not sent. |
| any of those on a running thread | `POST /v1/threads/:id/config`. The call answers once the machine's `config` event says what is in effect; a pick the harness refuses fails with its reason and the picker stays. |
| first `session/prompt` | `POST /v1/threads` with the prompt pipelined (`prompt`, and images and embedded files as `content`), then `sub` on the live socket. |
| later `session/prompt` | `POST /v1/threads/:id/prompt` (`text`, `content`). The control plane resumes a paused machine. |
| `_session/steering`, or `session/prompt` marked `_meta.steer` while a turn runs (cmux's shape) | `POST /v1/threads/:id/prompt` with `steer`. The harness takes it into the turn, or the machine interrupts the turn and runs it next; the chat's prompt ends when the steered work does. |
| `session/cancel` | `POST /v1/threads/:id/cancel`; the turn ends `cancelled` (after 5 s if the machine never answers). |
| `session/load`, `session/resume` | `sub` from 0; the log is replayed as `session/update` (load) or skipped (resume). |
| `session/update` out | `text`, `thinking`, `tool` (kind, diffs, locations, input, output, terminal and exit in `_meta`), `tool_output` (`_meta.terminal_output`), `plan`, `commands`, `usage`, `info`, `config` (`current_mode_update`, `config_option_update`), and `raw` (an update the machine has no event for, as the harness sent it). |
| an adapter's own notification out | A `raw` event whose kind is the method (`_claude/…`), under that method. |
| `session/request_permission` out | A `permission` event with the tool call's details and the harness's option kinds; the answer goes back as `permission` on the socket. |
| `elicitation/create` out | A `question` event (ask-user), when cmux says it shows forms; otherwise the first choice field as a permission card. The answer goes back as `answer` on the socket. |
| prompt result | `turn_end` (`stopReason`, with the turn's token `usage`), or an error when the thread's start or turn failed. |

Only the person's words go to the machine. cmux adds context blocks to each prompt that describe this computer and
its own tool servers; the bridge leaves those out. The chat's folder on this computer goes to the machine as the
thread's working folder (Folders, below).

## Verified

All on this checkout, 2026-12-01, local driver. Nothing here launched or built a cmux app.

- `cd cloud-ts && env -u BUN_OPTIONS bun test`: 15 pass, 1 skipped (the daemon test below). `bun run typecheck`:
  clean.
- `test/cmux-bridge.test.ts` runs the bridge as cmux does (a process, ACP on stdio) against a real control plane:
  start with the first prompt (one thread, prompt pipelined), streamed reply, follow-up, follow-up after the
  machine paused, cancel, then a new bridge process loads the chat and replays its history in order and goes on in
  the same thread. Also: the picks ride in the thread's start; thinking, a tool call and a permission ask with its
  answer (a fake ACP agent on the machine); a card left unanswered at cancel; an unreachable control plane and a
  wrong token fail the prompt in words.
- `test/cmux-daemon.test.ts` puts a real cmux agent daemon in between. It runs when `CMUX_ACPMUX_BIN` names an
  acpmux binary (a built or installed cmux app carries one) and speaks the page's own JSON-RPC to it: the catalog
  lists `cloud-v2`; `session/new` on the harness; first prompt and streamed reply; follow-up; a prompt queued and a
  prompt steered during a running turn; cancel; a permission ask from the machine answered by the daemon; then the
  daemon is restarted, the chat's history is there on attach, and the next prompt goes to the same thread and
  machine. Ran 3 times with the full suite: 16 pass each.
- The same daemon's `harness doctor cloud-v2` passes every step (profile, launch, initialize, session, prompt).
- Claude harness, once, by hand: a chat on `cloud-v2` with model `claude/default` through the daemon answered a
  one-word prompt (thread agent `claude`, pool path, first text at 7.6 s of which 4.4 s was a cold harness start;
  the machine used this computer's Claude login).
- `cmux-cloud-v2 term --thread ID` ran a command in the thread's machine shell and printed its output.
- Page route: `webviews/src/agent-session/acpmux/cloudV2.test.ts` (7 pass) covers off (the host's start is called
  with the same request and nothing else happens), on (harness, folder, picks, then the prompt), failure, and one
  start at a time. `vp fmt --check` and `vp lint` are clean on the changed files; the type check reports no error in
  them. The two failing tests in `cloudRun.test.ts` and `cloudSetup.test.tsx` fail the same way with this change
  removed.

### In a running app, 2026-12-02

An app copy from `cmux app try .` (the nightly's binary, this checkout's page), with `cloud-v2` defined only in
that copy's settings file and a local control plane on a non-default port, driven in the background through its
accessibility tree. Screenshots are in [evidence/](evidence/); [evidence/STATUS.md](evidence/STATUS.md) lists them.

- Picking Cloud in the composer's Where menu: `01-where-menu-cloud.png`, `02-cloud-picked.png`.
- Found: a Cloud send never reached v2 in the app. The start asked `snapshotRef.current.catalog`, which the
  client's snapshot never carries, so v2 read as off and the current Cloud's "Connect Claude" card blocked the send
  (`03-before-fix-v1-gate-blocks-send.png`). Fixed: the start reads the catalog the pane fetched.
- After the fix: Cloud picked, a prompt typed and sent, a real Claude turn answered through v2 in about 5 s
  (`04-first-prompt-claude-reply-before-chrome-fix.png`). That shot is from before the chip changes: the machine
  chip still names this Mac and the model chip shows the raw id.
- The copy's daemon: `harness doctor cloud-v2` passes with the bridge of this commit (reply "OK").

Not verified in the app: everything after that first reply. The Mac locked during the run, and Computer Use and
the copy's own window stop answering on a locked Mac. The changes that make a v2 chat draw as a Cloud chat, the
start card's steps and the terminal button are covered by unit tests only.

## What works

| Composer behavior | Status | Why |
| --- | --- | --- |
| Start a chat with the first prompt (Cloud pick) | works at the bridge and daemon; page route untested in the app | The page's existing offer gates still run first (signed in to cmux, plan), since they sit before the start call. |
| Streaming text, thinking, tool calls | works | Tool calls carry kind, diffs, locations, input, output and terminal output; plans, usage and slash commands too. |
| Permission cards | works | With the tool call's details and the harness's own option kinds. |
| Question cards | works at the bridge; a card, not a form, in today's cmux | The bridge sends a form (`elicitation/create`) to a client that says it shows forms. cmux's daemon does not say so today, so it gets the first choice field as a permission card. |
| Send, queue, cancel | works | acpmux queues; the bridge runs one turn at a time. |
| Steer | works | The daemon passes a steer on at once (the bridge says it takes steers). Claude and Codex take it into the turn; for the others the machine interrupts the turn and runs it next. |
| Model picker | works | The list is every installed harness's models as machines report them. A change after the start reaches the machine; a refused one is said. A harness no machine has started shows one `<agent>/default` entry until a machine has started it. |
| Effort, mode pickers, other harness settings | works | The harness's own lists (and its other settings, such as fast mode); a mode the agent changes itself moves the chip. |
| Machine size picker | works for the start | Sent as the bridge's `cloud_machine_size` option. The local driver ignores sizes. |
| Mode chip | works | It is the local chat's chip over the bridge's modes. |
| Startup clock and checklist | works in tests; not seen in the app | The bridge sends the thread's start stage on `session_info_update` (`_meta["cmux.cloud"]`); the page pushes it into the start card (machine, folder, agent) and holds the card until the agent runs. |
| History load on reopen | works | acpmux keeps the chat's journal; the bridge reloads the thread when its process is new. Events of a turn that ran while no bridge was attached show after the next load. |
| Follow-up after the machine paused | works | The control plane resumes on prompt. No "waking" line is drawn. |
| Cloud terminals | works in tests; not seen in the app | `cmux-cloud-v2 term --thread ID` opens the machine's shell in any terminal. The chat's terminal button opens a terminal tab running the command the bridge names for the thread (no token in it; a bridge given a fixed token names none unless `CMUX_CLOUD_V2_TERM_COMMAND` is set). |
| Auto (AutoCloud) placement at Send | untested | Auto's Cloud answer goes through the same start call, so it reaches v2. |
| Move to Cloud, Bring Back | works at the bridge and daemon; page route untested in the app | The bridge moves the chat (Moves, below). The same conversation goes on: the harness's own session travels with the folder. |
| AutoCloud moves at sleep and wake | partial | The bridge reports presence and acts on the answer; `cmux-cloud-v2 presence --state sleeping` is the app's call at sleep. The app does not make it yet (At merge). |
| Use my GitHub login | works | Every gh account of this computer (each host and user, the active one) rides in the start and to a running thread, by `cloud.useMyGitHubLogin`; the machine's `gh auth status` lists the same accounts, and `git push`/`gh pr create` work. |
| GitHub login card | works | A v2 machine's git or gh refusal prints the line the page reads (`cmux github credential: …`), so the card appears; its Connect opens Cloud v2's connect page. Device sign-in: `cloud_github device`. |
| Folder on the machine | works at the bridge; not seen in the app | A chat started in a folder here has that folder on the machine as its cwd (same name): a git folder with its branch, history, staged, unstaged and untracked work, `.gitignore` respected; any other folder as its files minus junk; over 268 MB or 100,000 files is refused in words before anything starts (Folders, below). The start card shows the `folder` stage. A repository picked with no folder here is cloned (`repo`). |
| Environments, snapshots, variables of the Cloud options | works at the bridge; page route untested in the app | Sent as the bridge's `cloud_environment`, `cloud_snapshot`, `cloud_env` options (need 8). A variable that names a vault secret is left out. |
| Hosted tool servers of the Cloud options | not yet | Not passed on. |
| Host calls | one operation | `chat.read`, read-only (move-and-host-calls.md). |
| Attachments (images, pasted files) | works | Images and embedded files ride in the prompt; a harness that takes no images says so in the chat. A link to a file on this computer stays a mention. |
| Chat shown as a Cloud chat (machine chip, model name, picker, tab mark) | works in tests; not seen in the app | The page reads a `cloud-v2` chat's summary and chat-list rows as a Cloud chat's running its agent (machine chip "Cloud", every "is this chat on this Mac" check, family `claude`/`codex` for the mark and mode menu), hides the app's `place` for it (the app's place is this Mac's: `headerState.ts` `setPagePlace`), names the bridge's models as the agent's ("Opus 5.5" with Claude Code's levels), and never lists the bridge as an agent. It sets the chat's acpmux icon to the agent's mark (`_acpmux/rename` `newIcon`), so the tab and sidebar draw Claude or Codex. The tab's cloud marker and its hover card (folder, model id) are drawn by the app from acpmux's summary and still read a local chat: that needs the app (see below). |
| Wake card, "waking" line after a pause | not yet | The control plane resumes on prompt; nothing is drawn for it. |
| Mode with no pick | works in tests | A Cloud send that picked no mode starts in the mode the Mode chip showed: Cloud's start mode for the agent (`harnessModes.ts` `cloudStartMode`: Claude Code's Bypass permissions under full access since cmux#73194 (`https://github.com/manaflow-ai/cmux/pull/73194`), its asking mode when new chats ask), set right after `session/new`. The bridge lists Claude Code's `auto` before any machine reports Claude's modes. Before, acpmux started the chat in its highest mode (`bypassPermissions`). |

## Needs from v2

Needs 1, 2, 5 and 6 are connected (the harness work provides them, in its own shapes; `test/cmux-bridge.test.ts`
covers each against the fake adapters in `test/`). The others are open.

1. **Options.** Done: `GET /v1/harnesses` → `{ harnesses: HarnessInfo[] }` (per harness: installed, `options` with
   models, efforts, modes and other settings, commands, capabilities), `POST /v1/harnesses/:id/probe` for one no
   machine has started. There is no list of sizes on a route; the bridge offers the protocol's `SIZES`.
2. **Change a running thread's picks.** Done: `POST /v1/threads/:id/config` with any of `{ model, effort, mode, config }`;
   the machine answers with a `config` event (and `error` events for what the harness refused).
3. **Thread by client reference.** `CreateThreadRequest.clientRef?: string` (the bridge's chat id), kept on
   `ThreadInfo`, and `GET /v1/threads?clientRef=…`. The chat-to-thread map is a local file until then, so a chat
   opened on a second computer does not find its thread.
4. **Sign-in.** Done at the bridge: with no token it runs the command its profile names
   (`CMUX_CLOUD_V2_TOKEN_COMMAND`, `cmux --json auth token`) and sends that account JWT as `Authorization: Bearer`
   and `?token=`. `test/cmux-bridge-auth.test.ts` runs it against a control plane with a test JWKS: the thread is
   that person's, an expired token is minted again once, a signed-out cmux and an unknown account are said in
   words. Open: the socket's token rides in the URL, and a socket that reconnects after the token ran out relies on
   the bridge's refresh timer having replaced it.
5. **Fidelity of events.** Done, as typed events instead of an `acp` field: `tool` carries the full state of a call,
   `tool_output`, `plan`, `usage`, `commands`, `info`, `config`, `raw` for what has no mapping, `permission` with the
   tool call and option kinds, and `question` (`fields`, and the harness's own schema in `raw`) answered by
   `{ op: "answer", threadId, requestId, action, content }`. Still open on the cmux side: the daemon does not
   advertise form elicitation, so a question is drawn as a permission card over its first choice field. Not
   forwarded: `queue` (cmux queues before the bridge), `resolved`, `resumed`.
6. **Prompt shapes.** Done: `prompt` and `CreateThreadRequest` take `content: PromptPart[]` (images, files) beside the
   text, and `steer: true` folds a prompt into the running turn.
7. **Start progress.** Done: the `status: "starting"` event's `detail` is the stage, the bridge sends it (with the
   thread's status, machine and terminal command) as `session_info_update` `_meta["cmux.cloud"]`, and the page feeds
   its start card from it (`cloudV2.ts` `cloudV2StartPush`). acpmux drops the `_meta` of `session/new` and prompt
   results, so only the notification reaches the page.
8. **Repo, folder and start options.** Done for a repository picked with no folder on this computer
   (`cloud_repo`), `environmentId` (`cloud_environment`), a snapshot (`cloud_snapshot`: the bridge creates a
   machine from it and starts the thread there) and variables (`cloud_env`, a JSON object;
   `CreateThreadRequest.env`), and the chat's folder on this computer (`CreateThreadRequest.folder`, Folders
   below). Not done: tool servers, and a variable that names a vault secret.
9. **Moves.** Done, see Moves below.
10. **GitHub.** Done (GitHub below): every gh account, the connect page, a repo's status for the picker, and the
    device sign-in, `POST /v1/github/device` → `{ userCode, verificationUri, expiresIn, interval, pollId }`,
    `GET /v1/github/device/:pollId` → `{ state: "pending" | "done" | "expired" | "denied" }` (needs
    `CLOUD_TS_GITHUB_APP_CLIENT_ID`; the bridge relays it as `cloud_github device`).

## Moves, GitHub and start options through the bridge

The page has one request that acpmux passes on to a harness: `session/set_config_option`. So everything here is
an option of the chat named `cloud_...` (`apps/cmux-bridge/src/extras.ts`, `CLOUD`), and the answer's
`_meta["cmux.cloud"]` says where things stand. acpmux refuses an option it does not know from a script on its
socket (only the person's page may set one), so scripts and the app use the bridge's own commands, which talk to
acpmux's socket themselves. No Rust changed.

| Option | Values | Meaning |
| --- | --- | --- |
| `cloud_move_from` | a local chat's id | Set on a new `cloud-v2` chat: move that local chat into it. |
| `cloud_move` | `cloud`, `here`, `here_force`, `here_interrupt`, `status` | Move a moved chat again, bring it back, or ask how the move stands. |
| `cloud_policy` | `here`, `auto`, `cloud` | The chat's placement policy. |
| `cloud_github` | `status`, `connect`, `carry`, `forget`, `device` | The GitHub card's calls. |
| `cloud_environment`, `cloud_snapshot`, `cloud_repo`, `cloud_env` | an id, an id, `owner/name`, a JSON object | Picks of the start, before the first prompt. |
| `cloud_machine` | `<machine id>` or `<machine id>:/folder` | A pick of the start: the chat runs on that machine of the person's (woken first if it sleeps), in that folder on it. With a folder, nothing of this computer is brought. |
| `cloud_machines` | `list`, `resume:<id>`, `pause:<id>`, `delete:<id>` | The composer's machine list and the chat menu's Resume, Pause and Delete Machine. The answer's `_meta["cmux.cloud"].machines.machines` is the list after the action: `{id, name, stage, size: {cpu, memoryMb, diskMb}, folders}` in the stages cmux's list draws. A chat started in no folder is told the list unasked, as it is told the repository picker. |

The page answers its own `cloudMachine.*` host calls from these while Cloud v2 is on
(`webviews/src/agent-session/acpmux/cloudV2Machines.ts`), so the machine list, the machine card and the chat
menu are the ones the current Cloud has. A file attached to a prompt is a link to a path on this computer; the
bridge reads it (5 MB a file, 16 MB a prompt) and sends it as a file part. A file that is not text reaches a
harness only when it takes embedded context; the machine does not yet write an attachment to its disk.

A move answers at once and runs on. `_meta["cmux.cloud"].move` is `{ state: "moving" | "returning" | "done" |
"failed", to, code, message, files, backupRef, skipped }`; `moved` is `{ chatId, local, place, policy }`.

**Move to Cloud** (`moves.ts` `toCloud`): the bridge stops the local chat's harness through acpmux
(`_acpmux/pause`; the chat stays), uploads the working tree and the harness session with `moveToCloud`
(`packages/client/src/move.ts`), and binds the thread to the `cloud-v2` chat, which replays it. If the upload
fails the local harness is started again. **Bring Back** (`comeBack`): `bringBack` writes the folder and the
session back, then `_acpmux/wake` starts the local harness, which loads its own session with what Cloud added.
A folder that changed here is refused with code `conflict` and its files; `here_force` replaces it and keeps the
old state under the backup ref the answer names. While a chat runs here its `cloud-v2` face refuses prompts.

A moved chat has two faces, the local chat and the `cloud-v2` chat. `moves.json` beside the bridge's
`sessions.json` records the pair.

**AutoCloud** (`moves.ts` `AutoCloud`): one bridge process per computer (a lock file) reports presence for chats
with policy `auto` and does what the control plane answers (`move_to_cloud`, `bring_back`, `stop_local`), and
stores a checkpoint of a working chat. It stops the local Auto chats itself after 35 s of failed presence calls.

```sh
cmux-cloud-v2 move --session CHAT --on cloud|local|auto [--force] [--interrupt] [--json]
cmux-cloud-v2 presence --state sleeping|awake     # the app's call at sleep and wake
cmux-cloud-v2 auto                                 # the presence loop, in the foreground
cmux-cloud-v2 github --session CHAT [status|connect|carry|forget|device]
```

**GitHub** (`github.ts`). When `cloud.useMyGitHubLogin` is on (the default; read from cmux's settings file), the
bridge reads every account of this computer's gh (`gh auth status --json hosts`, then `gh auth token --hostname H
--user U` each; an older gh gives the active github.com token) and sends them as `github: { token, accounts }` in
`POST /v1/threads`; `token` is the active github.com account's, which git uses. Before each later prompt it sends
them again with `PUT /v1/github/threads/:id/login` when any changed, and
`DELETE`s it when the setting was turned off. The token is never logged or stored; a fingerprint decides
"changed". `cloud_github status` is `GET /v1/github/threads/:id`; `connect` is `POST /v1/github/connect` and
answers `connectUrl`, which the page opens.

| Environment | Meaning |
| --- | --- |
| `CMUX_CLOUD_V2_GITHUB_LOGIN` | `on` or `off`: overrides the setting. |
| `CMUX_CLOUD_V2_GH` | The `gh` program to ask. |
| `CMUX_NEXT_CONFIG_FILE` | The settings file to read. |
| `CMUX_CLOUD_V2_HARNESS_HOME` | Where the local harness keeps its sessions, when not the home folder. |
| `CMUX_CLOUD_V2_LOCAL_AGENTS` | `profile=agent,...`: which Cloud v2 agent a local harness profile moves to. |
| `CMUX_CLOUD_V2_AUTO` | `off`: no presence loop. `CMUX_CLOUD_V2_AUTO_RENEW_MS`: its period. |
| `CMUX_CLOUD_V2_HOST` | `off`: do not register this computer for host calls. `CMUX_CLOUD_V2_HOST_ID`: its id. |
| `CMUX_CLOUD_V2_FOLDERS` | `off`: do not bring the chat's folder; a GitHub checkout names its repository to clone instead. |

**GitHub on the machine** (`apps/machine/src/ext/github.ts`, `server/control/src/features/github.ts`). The control
plane keeps the accounts in memory for the thread's session and sends them to its machine, which writes them to
the machine user's own gh folder (`GH_CONFIG_DIR=<home>/.config/gh`, `hosts.yml` 0600, gh's multi-account
format), so the real gh there has them; a gh login made on the machine itself is never overwritten. They are
deleted on `DELETE …/login` (`forget`), when GitHub refuses the token, and before every snapshot (`seal`, through
`features/snapshot-hooks.ts`; the snapshot fails rather than keep them, and they come back after it). git asks the
machine's credential helper: for github.com (or the control plane's `CLOUD_TS_GITHUB_WEB_URL`, passed to its
machines) the session's login when it can push, else a GitHub App installation token for that one repo
(`CLOUD_TS_GITHUB_APP_ID`, `CLOUD_TS_GITHUB_APP_PRIVATE_KEY`, `CLOUD_TS_GITHUB_APP_SLUG`), else the login when it
can read; for another host (GitHub Enterprise) the synced account. A repo picked in the composer (`cloud_repo`, a
`github:` folder, or a local checkout whose origin is on GitHub) is cloned at the start with that credential, on
its pushed branch, as the chat's folder. When nothing serves a repo, git and gh print the current Cloud's refusal
line (`cmux github credential: OWNER/REPO: policy.denied: … Next: Connect GitHub with \`cmux accounts
github-connect\` … [policy.denied owner_not_connected]`), which the page turns into the Connect GitHub card.

For the picker (the v1 paths of the 2026-11-25 GitHub setup findings): `GET /v1/github/status` says
`pendingApproval` after an organization member asked an owner (`setup_action=request`);
`GET /v1/github/repos/:owner/:name/status` answers `ready`, `not_connected`, `not_installed`, `not_granted` (with
the installation's configure page), `pending_approval` or `not_configured`; `POST /v1/github/connect {repo}`
answers the configure page when the App is on the repo's owner, else the install page.

Verified 2026-12-03, local driver: `test/github.test.ts` (33 pass) covers the App JWT and installation tokens,
every account at the start and later, a private repo cloned at the start and pushed through the helper against a
fake git host (`fakeGitHost`, `git http-backend` with Basic auth), an App token for another repo, an Enterprise
host's account, the refusal line, a snapshot with no token in it, forget, the repo status paths and the device
sign-in, against the fake GitHub. Once against real GitHub: a control plane on port 4811, a thread started with
this Mac's gh accounts and a private repo; on the machine `gh auth status` listed the Mac's account (its own
`hosts.yml`), the repo was cloned on `main`, `git ls-remote`, `git push --dry-run` and `gh repo view` worked, and
after forget the `hosts.yml` was gone.

**Page** (`webviews/src/agent-session/acpmux/cloudV2Moves.ts`). With the `cloud-v2` harness in the catalog, the
chat's Move to Cloud opens a `cloud-v2` chat in the same folder and sets `cloud_move_from`; Bring Back sets
`cloud_move here`, and a Bring Back repeated after a conflict sets `here_force`. A move that is not Cloud v2's
(Bring Back of a chat on the current Cloud) runs the app's action as before, and with the harness absent nothing
here runs.

Verified, 2026-12-02, local driver, no cmux app launched:

- `test/cmux-moves.test.ts` (5 pass): the bridge as a process with real git folders and the fake ACP agent on both
  sides: move, the same session continuing in Cloud, bring back, the conflict refusal, the forced bring back with
  its backup ref, a second move; AutoCloud at sleep and wake; the GitHub login at the start, to a running thread
  and off, against the fake GitHub; the start options; the host call and its default-deny allowlist.
- `test/cmux-daemon-moves.test.ts`: the same move both ways through a real acpmux (`CMUX_ACPMUX_BIN`), with the
  `cmux-cloud-v2 move` command.
- `e2e/claude-move.ts`, once, with a real Claude on its cheapest model: a local Claude chat was told a word and
  moved; in Cloud it recalled the word and changed a file; brought back, the local Claude recalled both words and
  the file was changed here.
- `e2e/smoke.ts`: the two `cmux bridge:` steps (a move both ways with the conflict refusal; the GitHub login).
- Page: `cloudV2Moves.test.ts` (7 pass). The call sites in `App.tsx` and `pane/useTurnActions.ts` were not run in
  an app.

## Terminal and Browser of a chat

The chat header's Terminal and Browser act on the chat's machine, as the current Cloud's do.

- **Terminal.** The bridge names the command in `_meta["cmux.cloud"].terminal`; the page runs it in a terminal tab
  (`tab.open`). It is the bridge's own executable with the `term` verb (`main.ts` hands a verb to `cli.ts`), so a
  compiled bridge needs nothing on `PATH`. Signed in by command, the line carries the URL and that command. Given a
  fixed token, the bridge writes a launcher only this user can read (`<state>/term`, mode 700) and the tab runs that
  path: the token is never typed or shown. With no machine yet the page says the chat is not connected and opens
  nothing: a shell here would be the wrong computer.
- **Browser.** A browser tab on this computer whose localhost is the machine's, the app's Cloud browser. The bridge
  runs the proxy the app's Cloud browser store already speaks to (`apps/cmux-bridge/src/browser.ts`: `CONNECT` with a
  mutual HMAC proof, loopback destinations only) and tunnels each connection to the port on the machine through the
  control plane (`net` `connect`). `_meta["cmux.cloud"].browser` names it (`machine`, `host`, `port`, `username`,
  `password`); the page hands it to the app as `tab.open {kind: "browser", machine}`, and the app binds the tab to
  that machine (`RemoteLocalhostService.setProxyMachine`): loopback pages go to the machine, every other page loads
  from this computer in the person's profile, and the tab wears the cloud mark. The app side needs a build with
  `AgentPaneOpenTabMachine`; an older app ignores `machine` and would open a plain tab, so the page sends it only
  to a `cloud-v2` chat. Unlike the current Cloud's machine browser, pages that are not loopback do not load from the
  machine's network.

## Folders

A chat started in a folder on this computer gets that folder on the machine as its working folder, as v1's
projected folders do, but as a copy: writes stay on the machine (Bring Back carries them home for a moved chat).

- **Bridge** (`apps/cmux-bridge/src/folders.ts`): at the first prompt of a chat whose `cwd` is a project folder
  (not `/`, the home folder or the temp folder, which a chat with no folder picked gets) it decides what goes
  (`packages/client/src/folder.ts` `prepareFolder`) before asking for the thread; a folder over the cap is
  projected instead (below). The thread names the folder (`CreateThreadRequest.folder`), then the bridge
  packs and streams it while the control plane places the machine. `CMUX_CLOUD_V2_FOLDERS=off` restores the old
  behavior (a GitHub checkout names its repository to clone).
- **What goes.** A repository's top: the branch's commits (all of them below 64 MB of objects, else the last one,
  shallow, with `origin` kept so `git fetch --deepen` brings more), plus the staged index and the files on disk
  as two more commits, exactly as a move takes them (`move-git.ts` `snapshot`): files `.gitignore` excludes never
  leave, untracked files that look like secrets or exceed 50 MB stay and are named in the bridge's log. A folder
  below a repository's top: that folder alone, re-rooted (its last commit's files, staged and on-disk states, by
  `git fast-import`, reading only that folder's entries). Any other folder: a tar.gz of its files minus
  dependencies, build output and caches (`node_modules`, `dist`, `target`, `.venv`, ...), secrets and what a
  `.gitignore` in it excludes; a repository inside it brings its files by its own rules, not its history.
- **Transfer.** The pack (`git pack-objects`, or `tar -cz`) is cut into 1 MiB content-addressed chunks and
  uploaded six at a time as it is written, into the move feature's chunk store; then `POST /v1/folders/:id` hands
  over the manifest (or the failure, which ends the start with the reason). The `folders` feature
  (`server/control/src/features/folders.ts`) waits for it in `beforeSessionStart` (stage `folder`), and the
  machine (`apps/machine/src/ext/folder.ts`) fetches the chunks over HTTP from the control plane with its link
  token, six ahead, streaming them into `git index-pack --stdin` or `tar -xz`; then one `update-ref`, a parallel
  checkout and the staged index. No shared disk: the same path serves a VM. The chunks are dropped once the
  folder is there.
- **Measured**, 2026-12-03, local driver on this Mac at load average 45-480 (every number is inflated by the
  load; `bench/folder-start.ts`): the `cloud-ts` folder (294 files, 5.0 MB, 3.0 MB packed), echo agent, 3 runs
  each. As its own repository with history and uncommitted work: prepare 4.7 s, pack and upload 0.8-2.8 s
  (median 2.3 s), `folder` stage 16-24 s (median 17.5 s), first reply median 24 s. As a subfolder of this
  checkout (a 120 GB object store): prepare 33 s, pack and upload median 1.0 s, `folder` stage median 13 s. With
  memory as the chunk store the restore alone took 8-11 s, mostly the checkout of 294 files (parallel workers
  halve it); the same steps are I/O on an idle Linux VM.

Not done: files over 50 MB and secrets left behind are only logged, not shown in the chat; a sha256 repository's
subfolder is refused; submodules travel as their commit, not their files; no incremental re-send (each start
sends the whole pack).

### A folder too big to copy: projected

A folder over the copy's caps (268 MB or 100,000 files: a workspace of many clones) is not refused. It is
projected, as the current Cloud's projected folders are: the machine shows the folder as it is on this computer
and reads from here as the agent goes. Nothing is sent up front, so the start takes the same few seconds whatever
the folder holds. `CMUX_CLOUD_V2_PROJECTION=off` refuses such a folder in words instead.

- **Bridge** (`packages/client/src/projection.ts`, `apps/cmux-bridge/src/folders.ts`): when `prepareFolder` says
  `too_big`, the start names the folder as `projected` and posts `{ projection }` (the folder's name and its own
  stat) in place of a manifest. From then on the bridge answers two questions on its live socket (Ext `fetch`, ns
  `folder`): `list` a directory and `read` up to 4 MiB of a file. A `list` answer brings more than the asked
  directory, up to 20,000 entries and never a directory it already sent (unless the machine says it dropped it,
  `forgot`): with no word of how the machine is being walked, the directories below the asked one, then the ones
  beside it and a few levels up, nearest first, not running ahead into `node_modules`, `.git` and the like (once
  inside one, everything below it comes). In a walk (`walk: deep` for `find`, `du` or a search; `wide` for
  `find -maxdepth N`; or three questions for dependency folders within 20 s, which is a walk of everything) the
  answer is filled in the walk's own order from the asked directory on, and ends at the first directory that
  does not fit: that one is the walk's next question, and its answer is put together at once, before it is
  asked. A directory's entries are stat'ed side by side off the bridge's thread, and an answer goes as it is
  after 1.2 s of filling, so a busy disk makes answers smaller, never a read on the machine that fails. Each answer goes back as one HTTP
  request, gzipped when that helps (listings, text). A path is plain names from the folder down; the directory that holds the
  asked name must really be inside the folder, a link is served as a link and never followed, files are opened
  with `O_NOFOLLOW`, and files whose names say they hold a credential (`.env`, keys, `.npmrc`) are left out unless
  git tracks them. Nothing is ever written here. The folders a computer serves are kept in
  `<state>/cloud-v2-projections.json`, so any bridge process of this computer answers for them, also after a
  restart; with no bridge running, the machine reads what it already holds and gets an I/O error for the rest.
- **Control plane** (`server/control/src/features/folders.ts`): a relay and nothing more. The machine asks
  `POST /v1/folders/machine/:id/fetch` with its link token; only the machine the folder's thread runs on may. The
  question goes to the newest live socket of the folder's owner that said it serves the folder (Ext `serve`); the
  computer's `POST /v1/folders/:id/answers/:req` is the answer the machine was waiting for. A question waits 15 s
  (`PROJECTION_FETCH_MS`), then fails as an I/O error. No file content is stored.
- **Machine** (`apps/machine/src/ext/projection.ts`, `projection-9p.ts`): the agent serves the tree to its own
  kernel as a read-only 9P2000.L file system on a unix socket (`mount -t 9p -o trans=unix,cache=loose,ro`), and
  a kernel overlay puts a folder of the machine's own on top: `~/chats/folders/<session>/<name>` is the chat's
  cwd, everything the agent writes lands in `~/.cloud-ts/projection/<id>/upper`. A directory is asked for once
  while the machine holds it: the agent keeps a bounded number of entries (`CLOUD_TS_PROJECTION_NODES`, by default
  a twelfth of the machine's memory at about 400 bytes each, 855,000 on a 4 GB machine), and past that
  forgets directories a walk is done with, deepest first, then ones that came unasked and were never opened (it
  tells the computer, which sends them again); never the newest answer's, and a directory the kernel was told
  of stays the same one when its parent is read again. The kernel holds on to every name it looked up (a `du`
  or `ls -l` of everything: every file): when it holds more than the cap, or its names fill a fifth of the
  machine's memory, the agent has it drop the ones nothing is using (`vm.drop_caches=2`, at most once a minute).
  The rest of the folder comes down behind the chat (`projection-hydrate.ts`): once the folder was first used and
  the file server has been quiet for two seconds, what nothing read yet is fetched into the same cache, one
  question at a time, the folder's own files first, then git's objects, then dependency and build output. So the
  folder ends up on the machine whole, and a computer that goes away takes nothing with it. It waits while the
  computer is away, walks again when something changed there, stops at `CLOUD_TS_PROJECTION_HYDRATE_BYTES`
  (8 GiB), at disk headroom (2 GiB or a tenth) and at 70% of the entry cap, goes no faster than
  `CLOUD_TS_PROJECTION_HYDRATE_RATE` bytes a second (8 MiB), and `CLOUD_TS_PROJECTION_HYDRATE=0` turns it off.
  Its progress is `hydrate` in `~/.cloud-ts/projection/<id>/stats.json`.
  Messages between the kernel and the file server are 128 KiB at most (`msize`): the kernel needs one unbroken
  piece of memory that big per call, and at 1 MiB a `du` of ten million files ended in "Cannot allocate memory". The order in which the file server sees directories opened tells
  it how the folder is being walked, and each question says so (`walk`). `stats.json` beside the mounts says what
  the projection did (questions, time in them, entries held and forgotten, the agent's longest stall and memory).
  A file's bytes are asked for once, in 256 KiB blocks kept in sparse files on the machine's disk (a file read through gets
  more ahead of it each time, a read in the middle of a pack only its own blocks; the second file read in a
  directory brings that directory's other small files); the kernel keeps the names, stats and pages it has seen.
  On a computer whose disk ignores case, a name is also found by another spelling of its case. The machine sets git's `core.checkStat=minimal` and `core.trustctime=false`, so a
  repository inside the folder compares size and modified time with its index (which carry over) and `git status`
  reads no file, and turns git's automatic repack off (it would read every pack through the computer). 9p because the client is built into the machine's kernel and talks to a plain socket: no package
  in the image, no helper binary, and a read-only tree needs a dozen messages.
- **Not as the current Cloud's.** There is no way back: writes stay on the machine (the copy's rule too). A change
  made on this computer after the machine listed a directory or read a file is not seen there. Nothing is
  uploaded to a store, so the folder reads only while a bridge of this computer runs. Each read the machine does not hold yet is a round
  trip through the control plane, at the speed of the link (a first `git status` in a large clone takes tens of
  seconds, a commit there longer). A walk of every file goes at the speed this computer's disk lists them (a
  folder of two million files takes minutes), and the machine's kernel keeps every name it saw. A linked git worktree (the folder
  itself, or any worktree inside it) is shown a `.git` directory made of its own git directory over its repository's, so git
  works in it on the machine even when the repository is outside the folder; what git writes there stays on the machine.

## At merge

- **Setting and env switch.** Written (see [Turn it on](#the-setting-and-the-env-switch)), not compiled: run
  `ACPMUX_TEST_SHARD=rest cargo test -p acpmux --lib cloud_v2` in CI, and check in a build that a change of
  `cloud.backend` reloads the catalog without a daemon restart (discovery runs at config load and on a harness
  rediscover; whether a settings-file write triggers one was not checked).
- **Shipping the bridge.** A shipped app needs the bridge compiled
  (`bun build --compile apps/cmux-bridge/src/main.ts --outfile cmux-cloud-v2-bridge`) and bundled beside the daemon
  binary, where the built-in looks for it. The terminal command the bridge names runs `cli.ts` with Bun; a compiled
  bridge needs `CMUX_CLOUD_V2_TERM_COMMAND` or a `term` subcommand of its own.
- **Settings page.** `cloud.backend` is in the schema and so in the palette, CLI and MCP; the row is kept off the
  Settings page (`page_hidden` with `palette_shown`) while Cloud v2 is experimental.
- **The tab and its hover card.** The app draws a chat's tab cloud marker only for a chat a Cloud machine runs or a
  `cloud.startChat` send opened (`CloudChatTabMark`), and the hover card's folder and model from acpmux's summary
  (`TabItemMapping+Hover.swift`): a v2 chat (a session of the bridge on this Mac) gets no cloud marker, and its card
  shows the Mac folder and `claude/<model>`. The app needs to treat harness `cloud-v2` as a Cloud chat there (marker
  on, no folder, the model named without its agent prefix).
- **Modes and the daemon's rules.** acpmux lets only the person set a mode it has not reviewed for a harness, and
  refuses such a harness to web-origin (paired device) connections. The app's own page is not such a connection.
  If v2 chats should be reachable from a phone, the harness needs a reviewed asking mode in acpmux.
- **Sleep and wake.** The app should run `cmux-cloud-v2 presence --state sleeping` before the computer sleeps and
  `--state awake` after it wakes; until then AutoCloud acts on the bridge's own presence loop and on a lapsed
  lease. `cmux chat move --on` still runs the current Cloud's transfer; `cmux-cloud-v2 move` is its v2 form.
- **GitHub card trigger.** Done without a page change: a v2 machine's refusal prints the current Cloud's line.
  The card's Connect for a v2 chat already goes through `cloud_github connect` (`cloudV2Moves.ts`
  `cloudV2GitHubConnect`). Not run in an app.
