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

The request asked for a setting (`cloud.backend = "v2"`) and an env switch (`CMUX_CLOUD_V2=1`). Neither exists yet:
both need app or daemon code, and this work changed neither (see [At merge](#at-merge)). The profile is the switch
because every part that has to know (the daemon that starts the bridge, the page that routes the send) already reads
the harness catalog.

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
its own tool servers; the bridge leaves those out. The chat's folder on this computer is not sent as a working
folder: when it is a GitHub checkout, the bridge names its repository and pushed branch as the thread's `repo`.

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

Not verified: the route inside the running app. The harness switch, gesture tickets, and the start card around a
v2 chat were read, not run; a separate step launches a build for that.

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
| Startup clock | partial | The start card and its clock show and carry into the chat. Its checklist steps do not advance: nothing feeds it v2's start marks (need 7). |
| History load on reopen | works | acpmux keeps the chat's journal; the bridge reloads the thread when its process is new. Events of a turn that ran while no bridge was attached show after the next load. |
| Follow-up after the machine paused | works | The control plane resumes on prompt. No "waking" line is drawn. |
| Cloud terminals | partial | `cmux-cloud-v2 term --session CHAT` opens the machine's shell in any terminal. The chat's terminal button is not wired to it (At merge). |
| Auto (AutoCloud) placement at Send | untested | Auto's Cloud answer goes through the same start call, so it reaches v2. |
| Move to Cloud, Bring Back | works at the bridge and daemon; page route untested in the app | The bridge moves the chat (Moves, below). The same conversation goes on: the harness's own session travels with the folder. |
| AutoCloud moves at sleep and wake | partial | The bridge reports presence and acts on the answer; `cmux-cloud-v2 presence --state sleeping` is the app's call at sleep. The app does not make it yet (At merge). |
| Use my GitHub login | works | Rides in the start and to a running thread, by `cloud.useMyGitHubLogin`. |
| GitHub login card | partial | Its Connect opens Cloud v2's connect page for a v2 chat. The card does not appear by itself: a v2 machine's refusal does not read like the one the page looks for. No device sign-in (need 10). |
| Folder on the machine | partial | A GitHub checkout is named as `repo`, and so is a repository picked with no folder here. A move carries uncommitted work; a start does not. |
| Environments, snapshots, variables of the Cloud options | works at the bridge; page route untested in the app | Sent as the bridge's `cloud_environment`, `cloud_snapshot`, `cloud_env` options (need 8). A variable that names a vault secret is left out. |
| Hosted tool servers of the Cloud options | not yet | Not passed on. |
| Host calls | one operation | `chat.read`, read-only (move-and-host-calls.md). |
| Attachments (images, pasted files) | works | Images and embedded files ride in the prompt; a harness that takes no images says so in the chat. A link to a file on this computer stays a mention. |
| Chat shown as a Cloud chat (machine chip, wake card, Cloud badge) | not yet | The chat is a local acpmux session on the `cloud-v2` harness, so the page draws it as one. |

Also: while on, "Cloud v2" shows as an agent in the model picker, which starts the same kind of chat without the
Cloud pick.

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
4. **Sign-in.** The bridge sends `Authorization: Bearer <token>` on HTTP and `?token=` on the socket. The accounts
   feature should accept the cmux account token there. How the token reaches the profile is open: the secret store
   reference works today (`--token-keychain`); the app handing its own session token to the bridge needs app code.
5. **Fidelity of events.** Done, as typed events instead of an `acp` field: `tool` carries the full state of a call,
   `tool_output`, `plan`, `usage`, `commands`, `info`, `config`, `raw` for what has no mapping, `permission` with the
   tool call and option kinds, and `question` (`fields`, and the harness's own schema in `raw`) answered by
   `{ op: "answer", threadId, requestId, action, content }`. Still open on the cmux side: the daemon does not
   advertise form elicitation, so a question is drawn as a permission card over its first choice field. Not
   forwarded: `queue` (cmux queues before the bridge), `resolved`, `resumed`.
6. **Prompt shapes.** Done: `prompt` and `CreateThreadRequest` take `content: PromptPart[]` (images, files) beside the
   text, and `steer: true` folds a prompt into the running turn.
7. **Start progress.** Thread `marks` exist; add a stage to the `status: "starting"` event
   (`detail: "machine" | "clone" | "setup" | "harness"`). The page needs a small addition to feed its start card from
   the session's `_meta["cmux.cloud"]` (the bridge already puts `threadId`, `machineId` and `marks` there).
8. **Repo, folder and start options.** Done for a repository picked with no folder on this computer
   (`cloud_repo`), `environmentId` (`cloud_environment`), a snapshot (`cloud_snapshot`: the bridge creates a
   machine from it and starts the thread there) and variables (`cloud_env`, a JSON object;
   `CreateThreadRequest.env`). Not done: tool servers, and a variable that names a vault secret.
9. **Moves.** Done, see Moves below.
10. **GitHub.** Done for the carried login and the connect page (GitHub below). Still open: a device sign-in the
    bridge can relay: `POST /v1/github/device` → `{ userCode, verificationUri, expiresIn, pollId }`,
    `GET /v1/github/device/:pollId` → `{ state: "pending" | "done" | "expired" }`.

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
| `cloud_github` | `status`, `connect`, `carry`, `forget` | The GitHub card's calls. |
| `cloud_environment`, `cloud_snapshot`, `cloud_repo`, `cloud_env` | an id, an id, `owner/name`, a JSON object | Picks of the start, before the first prompt. |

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
cmux-cloud-v2 github --session CHAT [status|connect|carry|forget]
```

**GitHub** (`github.ts`). When `cloud.useMyGitHubLogin` is on (the default; read from cmux's settings file), the
bridge reads this computer's `gh auth token` and sends it as `github: { token }` in `POST /v1/threads`. Before
each later prompt it sends the token again with `PUT /v1/github/threads/:id/login` when it changed, and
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

## At merge

- **Setting and env switch.** A `cloud.backend` choice in `schemas/settings/source/machines.json` and
  `CMUX_CLOUD_V2=1` both need acpmux to offer the harness without a profile file: a built-in beside the other
  discovered harnesses (`cmux-tui/crates/acpmux/src/config/discover.rs`, as `add_uniichat` does) that appears when
  the setting or variable is on and runs the bridge with `CMUX_CLOUD_V2_URL` and the token from the environment.
  The page needs no change for either: it reads the catalog.
- **Shipping the bridge.** The profile runs `bun <checkout>/apps/cmux-bridge/src/main.ts`. A shipped app needs the
  bridge compiled (`bun build --compile apps/cmux-bridge/src/main.ts`) and bundled, and the built-in above pointing
  at it.
- **Sleep and wake.** The app should run `cmux-cloud-v2 presence --state sleeping` before the computer sleeps and
  `--state awake` after it wakes; until then AutoCloud acts on the bridge's own presence loop and on a lapsed
  lease. `cmux chat move --on` still runs the current Cloud's transfer; `cmux-cloud-v2 move` is its v2 form.
- **GitHub card trigger.** The page shows the card when a tool call's output reads like the current Cloud's
  refusal. A v2 machine's refusal needs to be recognised too, or the bridge should say `github.needs` in the
  chat's meta and the page read it.
- **Terminal button.** An app action that opens a terminal tab running `cmux-cloud-v2 term --session <chat id>`
  for a chat whose harness is `cloud-v2`.
- **Modes and the daemon's rules.** acpmux lets only the person set a mode it has not reviewed for a harness, and
  refuses such a harness to web-origin (paired device) connections. The app's own page is not such a connection.
  If v2 chats should be reachable from a phone, the harness needs a reviewed asking mode in acpmux.
