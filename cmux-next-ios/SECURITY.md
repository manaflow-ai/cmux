# mobile phone link: relay authorization

This is the analysis that the repository's "Remote CLI relay" rule asks for
(`skills/cmux-socket-policy/references/remote-relay-authorization.md`). It
covers every path by which a phone reaches this Mac through `cmux-mobile-host`. Each
path goes through one link service: `daemon`, `chief`, `acpmux`, `cloud-directory`,
`cloud-acpmux`, `file`, `upload`, or `echo`, and, when the app supervises hostd, only after the
`auth` pairing service (below) accepted the phone.
Any other service is refused with `unknown_service`.

The daemon allowlist lives in one place:
`cmux-next-ios/rust/crates/cmux-mobile-host/src/policy.rs`. It mirrors
`Packages/macOS/CmuxNext/Sources/CmuxNextMobile/DaemonLane/DaemonLanePolicy.swift`,
and the test `mirrors_the_swift_allowlist` fails when the two lists drift.
Additions go into both lists together with a section here. Chief's
conversation commands are not on this list: they have their own service and
policy (see `chief` below).

## A paired phone has the Mac app's own powers (2026-12-05)

Aziz, with Lawrence and Leo, 2026-12-05: a paired iPhone must not be restricted beyond the
Mac's initial pairing approval. Pairing (the `auth` service below: the person allows the
phone on the Mac, or the Mac's own dev auto-approve for its own tag) is the phone's only gate.
This supersedes every "a phone may not" rule further down that the Mac app's own pane may do;
where a section below says otherwise, this section wins.

- **acpmux:** a phone's own credential (`Role::Phone`) is served as the Mac app's own pane
  (`Origin::LocalApp` with `ConnAuth::Device`, `server/pairing.rs` `origin_of`), not as a Web
  client. So no Web folder roots (any folder of the Mac, home included), no forced asking modes
  or asking policy (auto and bypass modes, as on the Mac), lasting grants ("Always allow",
  "switch to auto mode"), `acp.trust.set`, opencode and the codex-acp adapter, and every chat
  setting the Mac's pane can set. The phone's prompt through the local relay
  (`via: cloud-mobile`) is held to the same rules as the Mac's own.
- **The phone app** offers what the Mac offers: every folder for New Agent Chat and New Task,
  every mode and harness, every permission option, a Trust button for an untrusted folder
  (daemon `agent-session-trust`), and Browse Folders… with no second question.
- **What stays the Mac app's own limit:** what the app's pane itself cannot send (MCP servers,
  spawn env and routes in `session/new`, token rotation, peer add and remove, the GitHub broker)
  stays unix-socket only, for the phone as for the app. The person's per-chat phone visibility
  (Settings > Mobile, `SessionExposure`) is their own choice and stays.
- **Taking it back:** removing the phone on the Mac (Settings > Mobile > Remove) revokes its
  credential, as before.

## Who the peer is

- **Admission.** A link starts only from a dial whose `fromUserId` is the Mac's
  own Stack user, and only the backend sets that field (PROTOCOL.md
  "Admission"). The peer is therefore one of the account owner's own phones.
  It is never another user, and never an arbitrary remote host that holds a
  copied credential.
- **The phone acts for the person, but is not the app.** It cannot send
  `client-hello` or `origin.confirmation.issue` (both are refused by the
  policy). So the daemon gives the phone lane origin `agent`, and Gate A2's
  user-only operations (`apps.*`, the agent folder, history purges and
  imports) refuse it. The phone never proves the app's install key and never
  gets `user_origin_allowed`. This is deliberate: the phone is a scoped remote
  client, not the local owner.
- **The Mac is pinned.** The phone pins each paired Mac's identity key on
  first use (the Mac app's Keychain key, proved in every `auth` over the
  phone's own nonce; PROTOCOL.md "Mac identity"). A host registered with a
  stolen token under that Mac's device id cannot prove the key, so the phone
  refuses it before it signs or sends anything, and says the Mac's identity
  changed. A host under a new device id is a new Mac to the phone: it shows in
  the list as one more Mac, and the person pairs it only by choice.
- **Revoking.**
  - Turning off Settings > Mobile > Allow iPhone Connections stops hostd, so
    no link can start.
  - Remove in Settings > Mobile forgets the phone on the service
    (`DELETE /v1/devices/:id`, which closes its signaling socket). It also
    tells hostd (`drop_phone`), which closes that phone's live links at once.
  - Remove also forgets the phone's paired keys on this Mac; its next link
    asks the person again ("Allow … to connect to this Mac?").
  - A phone that is still signed in registers again. To keep a lost phone out,
    sign that session out of the account.

## `daemon`: a splice to the app's cmux-tui session socket

The phone writes v12 JSON lines, and every line is judged by
`DaemonPolicy::evaluate` before it reaches the daemon. Anything not on the
allowlist gets a local `forbidden` error line and never reaches the daemon.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | Yes, by design, and only in these bounded forms. `send` and `send-key` type into a terminal the person already sees in their own workspaces: the phone is a remote keyboard for the owner. `create-terminal`, `new-tab`, `new-pane`, `split`, `new-screen` and `new-workspace` start the person's default shell. Their parameters are limited to size and placement fields (`creation_fields`), so `argv`, `command`, `cwd`, `env` and any other field are refused. The browser commands (`new-browser-tab`, `browser-navigate`, `browser-key`, `browser-insert-text`, `browser-mouse`, ...) drive the Mac's cmux browser tabs. A URL the phone opens must be `http(s)://` or `about:blank` (test `browser_tabs_open_web_pages_only`), so `file:`, `javascript:` and app schemes are refused. This narrowing is in the Rust policy only; the Swift mirror keeps the same command list. There is no `run`, `respawn-*` or `eval` command. |
| Mutates or destroys objects the session does not own? | The phone's session is the owner's whole daemon, the same set of workspaces the person sees on the Mac, so close, rename, move and select act on the person's own objects. There is no per-object scoping beyond that, and none is needed while admission is same-user only. Frontend projections are the exception: reads and writes are limited to `scope: personal`, `subject_key: ios-device:<phone deviceId>`, so a phone cannot overwrite the Mac's own projection or another phone's. |
| Reads local state the remote should not see? | It reads what the owner's Mac shows: terminal screens and scrollback, process info, listening ports, machine usage. All of that is the owner's own data on the owner's own device. `terminal-find` searches the same scrollback `read-scrollback` returns, so it reads nothing more; its regex is linear-time with a 2 MiB compiled-size cap, and it holds the terminal for one 512-row chunk at a time, so a phone's query cannot stall the terminal. Settings, credentials, keychain, the control socket and other users' sessions cannot be reached. When the app supervises hostd, a phone that names a session gets only the app's own one (`forbidden` otherwise), so it never reaches another channel's or tag's daemon in the same socket folder. |

- **Rule 3 (command-bearing parameters):** refused on every creation command
  through the per-command field allowlist (test
  `refuses_unlisted_and_command_bearing_requests`).
- **Rule 4 (spawning terminals):** these terminals are meant to run on this
  Mac, where the person's shell lives. That is the product, not a fallback.
  No variant runs a program the phone picks.
- **Rule 5 (ID scoping):** IDs are the owner daemon's own. The only
  phone-specific object, the projection subject, is checked.
- **Rule 6 (tests):**
  - `allows_listed_commands` and `allows_the_phone_terminal_session` (the exact
    lines the iOS terminal tab sends) cover the allowed cases.
  - `refuses_unlisted_and_command_bearing_requests`,
    `projections_are_scoped_to_the_phone` and
    `the_phone_cannot_claim_the_app_identity` cover the refusals.

## `acpmux`: a splice to the app's acpmux WebSocket

- **How it connects.** The phone's frames go to the app's acpmux on loopback,
  with acpmux's dashboard bearer token. A listener that is not on loopback is
  refused.
  - acpmux treats the connection as remote-origin (`Web`). It never gets the
    LocalApp token, so the pane-only methods stay closed.
  - The endpoint comes from the app over hostd's stdin and is never written to
    disk.
  - **A phone's own credential.** When the app gives a paired phone its own
    acpmux credential (`phone_credentials` on stdin; acpmux pairing role `phone`,
    which only the person issues), that phone's channel presents it instead of
    the dashboard token. acpmux still serves it as `Web`, with every Web rule,
    but knows which phone it is. What hostd's phone filter refuses (a mode that
    does not ask, a chat in one) then goes on marked
    `_meta.acpmux.requireFullAccess`, and acpmux runs it only when that phone's
    Full-access setting is on (Settings > Devices on the Mac; on by default for
    a phone the person paired, since 2026-11-13; off at once when it is
    turned off or the phone is removed, and an off stays off). Without a
    credential, or when acpmux refuses it, the dashboard token and hostd's own
    refusal apply as before.
- **Executing commands.** The phone can prompt agents, and agents run commands
  on the Mac. This is the product, and it runs under acpmux's permission
  policy: tool approvals reach the phone as questions, and the agent waits for
  the answer.
- **Unowned objects.** The phone sees only the owner's acpmux sessions.
- **Local state.** Transcripts belong to the owner.

## `cloud-directory` and `cloud-acpmux`: authenticated Cloud chat

`cloud-directory` asks the signed-in Mac app for a fresh snapshot of its
authenticated owner CloudLinkSession objects. It returns only machine id, team
id and display name. Socket paths, ownership markers and link tickets never
reach the phone. Duplicate machine/team entries are omitted so a stale or
conflicting link cannot be selected.

`cloud-acpmux` accepts a machine id and team id from that directory and asks
the app for another fresh snapshot. Hostd requires exactly one matching owner
link and an absolute socket path supplied by the app. It performs the normal
native client handshake on that machine's existing daemon carrier (the Cloud
app server has already dialed it). Rust hostd maps the supported ACP calls to
`list-workspaces` and typed `agent-session-attach/events/prompt/cancel/detach`
commands. Surface ids come only from the daemon's stored agent tabs, never
from phone arguments. Prompt ids are preserved, and pages/live records are
forwarded without synthesizing transcript entries or sequence numbers. Native
request ids are distinct from phone ids, with a bounded pending map and expiry;
stream routing is indexed by surface rather than scanning the session list.

Hostd first requires `identify` to advertise `cloud-mobile-chat-v1`; accepting
`set-client-info` alone does not establish that an older VM enforces this policy.
Before every prompt, including on an attached chat, the adapter reads a fresh
session summary and refuses missing or unknown modes, non-asking modes, and an
acpmux enforcement policy other than `ask`. Its preflight accepts Claude
`default`/`plan` and Codex `ask` only. History remains readable in other modes.

This preflight is not atomic VM authorization. The VM enforces the
authenticated owner, actual harness profile and asking-mode floor itself, and
its daemon advertises `cloud-mobile-chat-v1` only because it does
(hq#8003):

- The carrier reaches the VM daemon as a `mux-control` stream. The session
  host writes the verified carrier grant's role (`vmk`) on it before any of
  the phone's bytes (`carrier-role`), and the daemon binds it once. A
  teammate's or role-less stream can't start a chat on the caller's `owner`
  word.
- A connection that declared `cloud-mobile-chat-v1` may send only the
  adapter's commands (`phone_carrier.rs`): `identify`, `set-client-info`,
  `list-workspaces`, `create-workspace`, an agent `new-conversation-tab` of
  the machine's own store, `close-surface` of an agent tab no chat is bound
  to, and `agent-session-{of,start,attach,events,prompt,cancel,detach,context}`.
  It may not send command-bearing params. The declaration lasts for the
  connection's life.
- Its start needs an acpmux that reports the Cloud mobile floor. It must be a
  family the floor has a mode for, and the new session must end up in a mode
  acpmux's floor accepts for the profile it actually runs. Otherwise the
  session is ended.
- Every one of its prompts is stamped `via: cloud-mobile`. acpmux holds it to
  that floor at dispatch, through the queue and for the active turn.
 The adapter cannot establish a Codex bridge profile from its
mode name, or prevent a concurrent mode change by itself. No Mac approval
signature or Full-access setting is transplanted to the VM. Approval answers, mode changes, file operations and other native
commands are unsupported on this service.

Starting a chat (`session/new`) uses the rules a phone's Mac chat start already has
(the `acpmux` lane's `session/new` under acpmux's remote guard), narrowed further.
The phone names nothing but the request: hostd creates the tab in the machine's
own store (`registry:` host, from the machine's `list-workspaces`) and starts
Claude only, with no folder, model, MCP server, mode or policy from the phone.
The machine's daemon starts every remote chat with policy `ask` and makes the
chat's own folder. `vm_kind: "owner"` is sent because hostd opened this channel
only on the app's single owner link for the machine. A Claude chat starts in
its asking `default` mode, so the prompt preflight above still applies. A start
the machine refuses closes the empty tab. Hostd never opens a phone-supplied
path, accepts an arbitrary service, or treats the carrier as a local-owner
connection. Sign-out stops the supervised hostd and its channels; each new
channel needs a fresh app snapshot.

## `file`: read-only previews

- **Path checks.** Only absolute paths inside `CMUX_MOBILE_FILE_ROOTS` or one of the
  Mac's workspace folders are served.
  - `CMUX_MOBILE_FILE_ROOTS` are the chat roots from Settings; there are none by default.
  - The workspace folders are the folders of the tabs the Mac's daemon lists
    at the time of the read (`list-workspaces`, canonicalized): the same
    folders the app already shares with phones for agent chats
    (`_acpmux/workspace_roots_set`, the agentcwd decision). As acpmux does, a
    folder that is `/`, the home folder or any ancestor of it is dropped, so a
    tab in `~` never opens `~/.ssh` or `~/Library`. They are read only when a
    path is outside `CMUX_MOBILE_FILE_ROOTS`; with no daemon answer the read is refused
    (full verify D9, 2026-10-19: the Files and Artifacts list showed files the
    phone's own chat edited in its workspace folder, and every preview was
    refused). This does not widen what a phone can reach: an agent chat the
    phone starts there can already read those folders.
  - A tab's folder is its shell's last reported cwd (OSC 7), which any
    terminal output can set. So a folder inside a credential or settings tree
    of home (`.ssh`, `.gnupg`, `.aws`, `.azure`, `.kube`, `.docker`,
    `.config`, `.password-store`, `Library`; `SENSITIVE_HOME_TREES` in
    `services.rs`) is never a workspace-folder root for previews (PR #22555
    review).
  - The path is canonicalized (symlinks resolved) before the open.
  - After the open, the descriptor's real path (`F_GETPATH`) is checked again,
    so a component swapped for a symlink in between cannot escape.
  - **A phone the person allowed to see this Mac's folders** (`folders`
    below, 2026-12-04): a path outside those roots is served when this Mac
    holds that phone's folder grant and its switch is on, under the `folders`
    scope: never a credential or settings tree, never a path with a hidden
    (dot) component (`~/.netrc`, a project's `.env` or `.git`), a protected
    folder only with Full Disk Access, and the same re-check of the opened
    descriptor (`folders::confine_file`, `confirm_opened`). A machine peer
    never gets this (`file-preview` checks it is a phone). The scope word in
    PROTOCOL.md is `folders-grant` (`folders-switch-v1`).
- **What it serves.** Regular files only (opened non-blocking, so a FIFO
  cannot hold the open), of any size: the host reads one 64 KiB buffer at a
  time and waits for room in the channel's bounded send queue, so a large file
  costs neither side memory, and it stops at the size the file had when it was
  opened. The phone writes the bytes to a file in its temporary folder as they
  arrive and previews from there. It never writes, lists directories, or
  executes anything. Test: `a_file_past_the_old_64_mib_cap_streams_whole_in_bounded_chunks`
  (`tests/host.rs`).

## `chief`: a splice to the Mac's Chief conversation owner

Chief does not go through `daemon`. The Chief's conversations live in their
own cmux-tui session: the Chief home's owner, `cmux-chief-<FNV-1a of
~/.cmux/chief/<account>>`, which every cmux-next build on the Mac shares
(`ChiefHome`, plans/cmux-next/home-state-ownership.md). The `chief` service
splices to that socket, and nothing else can reach it: `daemon` refuses any
`cmux-chief-*` session name. The app passes the session in
`CMUX_MOBILE_CHIEF_SESSION` (`MobileHostLaunch.chiefSession`); without it hostd derives
`~/.cmux/chief/default`.

hostd connects over the Unix socket, so the owner treats every line as the
Mac owner's trusted connection (principal `user_local`). The filter,
`ChiefPolicy` in `cmux-next-ios/rust/crates/cmux-mobile-host/src/chief_policy.rs`, is the
only narrowing. It applies the rules of the daemon's own remote relay gate
(`cmux-tui-core/src/server/remote_relay/gate.rs`) in both directions:

- **Phone to owner.** Default deny. A v12 command passes only by exact name,
  with exactly the parameters listed for it. Command-bearing parameters
  (`command`, `initial_command`, `tmux_start_command`, `pane_start_command`)
  are refused at every level. `conversation`, `message_id`, `thread_root`,
  `reply_to.message_id` and `root` must be plain owner-made ids (`conv_…`,
  `msg_…`). Op kinds and message parts are allowlisted.
- **Owner to phone.** Every event except `conversation-changed` and
  `conversation-typing` for an in-scope conversation is dropped (terminal,
  workspace and `cloud-*` events from the owner never reach the phone).
  `conversation-list` and `conversation-search` replies are narrowed to the
  scope.

**Scope (rule 5).** A conversation is in scope when its participants are the
owner (`user_local`, kind `human`) and agents only (`agent_*`, kind `agent`).
The phone learns ids only from the owner's narrowed list or an announcement
(`change.kind:"conversation"`) that passes the same test. A conversation that
gains another participant (a paired install `remote_*`, another human) leaves
the scope at once. Every request that names a conversation must name one in
scope. In practice: the Chief conversation (`user_local` and `agent_mux`) and
the owner's other agent conversations in Home.

| Allowed | Why |
| --- | --- |
| `identify`, `ping`, `subscribe` | Session. Events are filtered on the way back. |
| `conversation-list`, `-snapshot`, `-history`, `-thread`, `-search` | Read the owner's own agent conversations (narrowed). |
| `conversation-op`: `message.send` (`client_msg_id, parts, reply_to, thread_root`), `message.edit`, `message.retract`, `reaction.add/remove`, `read_cursor.set` | What the Mac's Home does in a conversation. |
| `conversation-op`: `title.set` | Rename, as the Mac's Chief settings. |
| `conversation-op`: `question.answer` with `approval` | Answer Chief's questions. Supervised, it counts only with the phone's approval-key signature over this Mac, conversation, question and answer (one use, at most 300 s; `chief_answers.rs`); hostd strips `approval`, and the owner stamps the respondent. An unsigned or forged answer is refused `forbidden`. |
| `conversation-typing` (`conversation, on`) | Typing as the owner. |
| `conversation-attachment-upload` (`begin` names an in-scope conversation; `chunk`, `commit`, `cancel` name the upload this connection began) and `-read` | Photos and files, under the owner's own limits (type allow list, 100 MB, hash checks). |
| `cmux.protocol/2` `chief.engine.get`, `chief.engine.set` (`harness, model, effort, speed, compactor_speed`, strings), `chief.stop` (`name`) with `machine`/`session` only `current`, and no `origin` | The Mac Chief settings' model, harness and effort pickers and Stop (`ChiefControlClient`). |

Parts: `text` (`type, text, runs` with `start, length, mention, link`) and
`attachment` (`type, hash, name, mime_type, byte_count, width, height,
duration_ms, poster, preview`). Refused by name: `work`, `question` and
`link_preview` parts, and the agent-only `answers`/`answers_pending` fields.

Refused (with a test each): `conversation-create` (the Mac creates Chief with
its own idempotent request), `conversation-import`, `conversation-bind` and
`conversation-agent-token` (either would let the phone speak as Chief or an
agent), `conversation-draft`, `chief-inspect` (the memory inspector stays on
the Mac), every `cloud-*` command, every terminal or workspace command,
`participants.add` (it would widen a conversation and the scope), an `actor`
parameter, and any v2 operation other than the three above.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | Indirectly, by design: a message to Chief asks the owner's Chief to act, and Chief runs agents on the Mac under its own permission policy, exactly as a message typed in the Mac's Home. The phone cannot run anything itself: no terminal or workspace command reaches this socket, command-bearing parameters are refused, and the phone cannot bind as an agent. `chief.stop` only stops a running turn; `chief.engine.set` only picks among the brain's harnesses, models and efforts (the brain validates them). |
| Mutates or destroys objects the session does not own? | Only in-scope conversations, which are the owner's own, and only through owner-level ops the owner's reducer validates (author-only edits and retractions, own read cursor). It cannot add participants, import history, or write as Chief. |
| Reads local state the remote should not see? | Only the owner's own agent conversations and their attachments. Conversations shared with a paired install or another person, the Chief's memory and traces, and all terminal and workspace state of the owner daemon are out of reach. |

Rule 6 tests: `chief_policy::tests` (`the_ios_chief_session_passes`, the exact
lines the iOS app sends; `conversations_outside_the_scope_are_refused`;
`unlisted_commands_ops_parts_and_command_params_are_refused`;
`events_reach_the_phone_only_in_scope`; `search_hits_are_narrowed`;
`scope_rule`), the end-to-end channel test in `tests/host.rs`
(`exercise_services`: list narrowed, out-of-scope snapshot refused, token mint
refused, only in-scope events delivered, and `daemon` refusing the owner
session), and `config::tests::chief_session_matches_the_mac_app`.

Why a separate service rather than entries in the `daemon` allowlist: the
`daemon` lane reaches the app's tagged daemon, where `conversation-*` would
also expose conversation tabs and anything else stored there, and its policy
is stateless. Chief needs a stateful, both-ways filter over a different socket.
The Swift lane (`DaemonLanePolicy`) offers no Chief, so its list stays
identical to `ALLOWED_COMMANDS`.

Production note: Release and RC builds of cmux-next do not start the Chief
brain (`HomeBrainHost.bundledChiefAllowed`); the owner keeps the conversation
and answers the phone, but Chief replies only while a brain runs in that home
(a DEV or NIGHTLY build that opened Home, `cmux chief`, or
`CMUX_NEXT_MUX_HOST`). The phone says so instead of pretending.

## `browser`: streamed browser tabs (the remote browser host)

A phone browser tab streams from a CEF remote browser host the Mac app runs,
`Contents/Helpers/cmux-remote-browser-host.app`. Release builds bundle it too
(arm64 only; on an Intel Mac the app never starts it and hostd advertises no
`browser-stream-v1`, so the phone hides New Browser Tab).

- **Who reaches it.** Only cmux-mobile-host, for a paired phone (`auth` passes first;
  the `browser` service is behind the same gate as every other). The app starts
  one host per phone tab when hostd asks (`need_browser`), with
  `--listen 127.0.0.1:0`: a loopback port, never another interface
  (`RemoteBrowserHostListening` refuses a non-loopback address). Each host has
  its own random secret (32 bytes, `SecRandomCopyBytes`), passed to hostd on
  stdin and never logged; the host admits only a hello that carries it. The
  host's stdin is its lifeline: it exits when the app quits or stops it.
- **What it loads** (`browser_policy.rs`, PROTOCOL.md `browser` "Addresses",
  2026-10-21). hostd checks the first page, every `rb.navigate` and every page
  the host reports (`rb.page`) against one policy, the same trust boundary as
  the `file` previews (#22555, full verify D9):
  - A page one of the Mac's own browser tabs shows, as the daemon lists it,
    loads whatever its scheme, `file:` anywhere included: the phone sees what
    is already on the owner's Mac screen. The check reads the daemon; the
    phone's claim alone is not enough. This rule is only as strong as what
    the phone can make the Mac's own browser show: the daemon's
    `new-browser-tab` and `browser-navigate` take only `http(s)` and
    `about:blank` from a phone, but `browser-key`, `browser-insert-text` and
    `browser-mouse` drive the Mac's page as the owner's remote keyboard and
    mouse, so a page there that links to a file can be followed from the phone.
  - Anything else must be `http(s)`, `about:blank`, `data:`, `blob:`,
    `view-source:` of `http(s)`, or a `file:` URL whose resolved path (symlinks
    followed) is inside the folders the `file` service shares: the Chat Folders
    and the open workspace folders, never home, its parents, or `~/.ssh`,
    `~/.gnupg`, `~/.aws`, `~/.azure`, `~/.kube`, `~/.docker`, `~/.config`,
    `~/.password-store`, `~/Library` (`SENSITIVE_HOME_TREES`). A missing file is
    reported as missing only inside a shared folder, so the answer is no
    existence oracle for the rest of the disk.
  - `javascript:` and app schemes (anything that would hand the address to
    another Mac app) never load, even when the daemon lists one. `chrome:`,
    `devtools:`, `chrome-extension:` and other internal pages load only when the
    Mac shows them.
  - A shared file loads at its resolved path, which narrows the window for
    a symlink swapped into a shared folder after the check: the final
    component and the path as checked are fixed, but a directory component
    swapped before Chromium opens the file can still redirect the load. The
    host's next `rb.page` is checked again and taken back, after frames may
    have reached the phone (the same gap as links, below).
  - A link clicked inside the page follows the phone's rules: hostd does not
    forward an `rb.page` the rules refuse and sends the host back. Chromium
    already refuses a web page's navigation to `file:`, so this matters for a
    `file:` page linking to another file. Limit: the host has committed the
    page when hostd sees it, so frames painted before the host goes back can
    reach the phone; a navigation check inside the host (CEF `OnBeforeBrowse`)
    would close that gap and needs a new pinned host binary.
  - **Subresources and the load itself** (closed 2026-10-22). The host checks
    every `file:` load before Chromium opens the file (`rb.file_policy`,
    `file_policy.rs`; `OnBeforeBrowse` and `OnBeforeResourceLoad` in
    `rb_shim.mm`): a `file:` page that the rules allow can no longer embed a
    file outside the shared folders and the pages the Mac showed (iframe,
    image, fetch), a link to a refused file never loads (no frames reach the
    phone), and the path is resolved at load time, so a symlink swapped in
    after hostd's check is refused too. Needs the pinned host built from this
    source (`remote-browser-host.pin.json`); an older host ignores the policy
    and the earlier after-the-fact take-back still applies.
  - The other `rb.*` messages are an allowlist (`browser.rs`). The daemon's
    `new-browser-tab` and `browser-navigate` (which drive the person's own Mac
    browser, with its profile) still take only `http(s)` and `about:blank`.
- **What it can touch.** Its CEF cache lives in a fresh work folder that is
  removed when it exits (`<state>/browser`), separate from the person's own
  cmux browser profiles. It runs as the person, like the app's own CEF.
  It never reads the login Keychain (`--use-mock-keychain`): its cookies in
  that fresh folder are not encrypted with the person's "Chromium Safe
  Storage" key, and it can neither use that key nor raise a Keychain prompt.
  Without the switch every http(s) load waited on that key and no page
  painted (2026-10-14, `feat-cnx-ios-rbfix`).
- **Signing.** The host app and its five helper apps are signed with the
  hardened runtime and a secure timestamp (`scripts/sign-cmux-bundle.sh`,
  `rbh_sign`); the GPU and Renderer helpers get `com.apple.security.cs.allow-jit`,
  the same entitlement the app's own CEF helpers get. Its CEF framework is a
  symlink to the app's own (`../../../../Frameworks/...`): `codesign --verify
  --deep --strict` passes on the app, but a strict verify of the host app alone
  rejects the symlink. Whether Apple's notarization accepts it is unproven
  (tracker cx-0y2y); if not, the host must load CEF from an explicit path.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It renders pages in an isolated host, as the Mac's own browser would: web pages, and local files only inside the folders the Mac shares with the phone or a page the Mac's own browser already shows. No script URL or app scheme is opened. |
| Mutates or destroys objects the session does not own? | No: a fresh cache per host, removed on exit; the person's browser profiles are not used. |
| Reads local state the remote should not see? | Only what a web page sees in a fresh profile (no cookies, history or saved logins of the person), files in the shared folders (the same files the `file` previews read), and pages the Mac already shows. Never home itself, `~/.ssh`, `~/Library` or the other credential trees unless the Mac's own browser has that page open (that page, not its folder's other files); the host checks every file load, subresources included. |

## `localhost`: a native browser tab reaches the Mac's loopback (2026-10-30)

A browser tab the person opened on the iPhone ("Open on iPhone", a WKWebView
on the phone) at `http(s)://localhost:<port>` loads the Mac's page: the phone
listens on its own `127.0.0.1:<port>` and `[::1]:<port>` and opens one
`localhost` channel per connection, which hostd connects to that port on the
Mac's loopback (`localhost.rs`, PROTOCOL.md `localhost`). Proposed in
manaflow-ai/cmux#13742 (comment 6534420678).

- **What the phone names.** A port only. hostd connects to `127.0.0.1`, then
  `[::1]`; never a host, an interface or a path the phone chooses.
- **Who may.** A paired phone (the pairing gate, like `browser`), which is
  one of the account owner's own phones (above). The person on that phone
  already reaches every loopback port: the `browser` service loads any
  `http(s)` address on the Mac, `localhost` included, and `daemon` types into
  the Mac's terminals.
- **What is new: web content on the phone.** Pages in the phone's own web view
  could otherwise use a forwarded port. On the Mac, Chromium's Private Network
  Access stops an internet page from reaching loopback; iOS WebKit has no such
  check, so the phone applies its own (`LoopbackRequestGate`). A request's
  bytes go to the Mac only after its whole head passed:
  - the `Host` must be `localhost`, `127.0.0.1` or `[::1]` with that port (a
    DNS-rebinding page names its own host and is refused);
  - a request from another site (`Sec-Fetch-Site: cross-site`, or an `Origin`
    that is not a loopback origin, `null` included) is refused, except a
    top-level page load (`GET` with `Sec-Fetch-Mode: navigate` and
    `Sec-Fetch-Dest: document`), as desktop browsers and SameSite=Lax allow:
    a sign-in callback loads, an internet page's script can't send requests;
  - only HTTP/1.x request heads pass: TLS (`https://localhost`, whose Mac
    certificate this iPhone doesn't trust anyway) and other protocols are
    refused, and so is a chunked request body (WebKit sends none);
  - a WebSocket passes unchecked only after the Mac answered `101`; before
    that reply nothing more is sent, and after another reply the connection
    is checked as requests again.
  A port is opened only for a navigation the person started (the address bar,
  Open on iPhone, a restored tab, a tapped link, Back/Forward), a same-origin
  one, or one to a port already open; a page's script or form can't make the
  phone listen on a new port. A redirect to another loopback port that isn't
  open yet is refused (the person can type it). One port forwards to one Mac:
  while it forwards to one Mac and that Mac's tab shows it, another Mac's tab
  gets the mirror instead.
- **On the phone.** The listeners are bound to `127.0.0.1` and `[::1]`, so
  other devices on the phone's network can't reach them.
  They run while a native tab shows the port and the app is active and linked
  (they stop in the background and come back after). A first bind never asks
  for address reuse, so no other app can share the port, and an app already on
  it makes the phone keep the tab mirrored ("Another app on this iPhone uses
  port N"). A rebind of a port the app listened on in the last minute (after the
  background, or Open on iPhone again) asks for reuse so its own closed
  connections don't block it for half a minute; another app that bound the
  port with reuse in between could then share it. A tab keeps every port it
  opened until it mirrors or closes, so a sign-in round trip through another
  site comes back to an open port.
  Another app on the phone could connect to a running listener and forge the
  `Host` and `Origin` headers the checks read, so for other apps the checks
  are no barrier: such an app reaches the Mac port that the person on this
  phone already reaches through `browser` and the terminals.
- **App Transport Security.** The app adds `NSAllowsLocalNetworking`, so iOS
  lets the web view load `http://localhost` (also `.local` and unqualified
  hosts). Other plain `http://` sites stay refused.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No command or path: HTTP requests to a loopback port the person could already load through `browser`, each checked as above. |
| Mutates or destroys objects the session does not own? | Only what the server on that port does with a request, as the same request through `browser` would. |
| Reads local state the remote should not see? | What the loopback server serves, which `browser` already shows the phone. |

## `site-data`: a Mac's sign-in for a page on the iPhone (consent per Mac, 2026-12-04)

A Mac's browser page that opens in the phone's own browser (Open New Pages: On
iPhone, the default since 2026-12-04, or Open on iPhone) can bring the Mac
browser tab's cookies and local storage for that page's site, so it loads
signed in as it is on the Mac (`site_data.rs`, PROTOCOL.md `site-data`; hq RFD
0089). This hands the phone the person's own session cookies for one site, so
it is gated twice: on the Mac and by the person on the phone.

- **The Mac's gate.** Settings > Mobile > Share Cookies and Site Data on iPhone
  (`mobile.siteDataHandoff`), off by default. While it is off hostd refuses
  every ask (`off`) and lists only `site-data-switch-v1`, so the phone never
  asks the person and says once, in one line, that the switch is off on that
  Mac. Whether to turn the Mac's default on is Leo's decision (the TBD list);
  this change does not flip it.
- **The person's consent on the phone, per Mac.** Before a page's first load
  the phone asks "Use your sign-in from <Mac>?" naming the Mac and the site:
  Allow (this page), Always Allow (every page from this Mac), Don't Allow
  (Never Allow for this Mac). Settings > Browser > Sign-ins from Macs lists
  each Mac with its own Ask, Always Allow or Never Allow, keyed by the Mac's
  device id (Aziz, 2026-12-04: per machine, not per site). Nothing is asked
  of the Mac before that consent (`MacSignInConsentTests`). A page whose
  consent was refused, whose Mac refused, or whose site ignores the cookies
  loads signed out on the phone and stays there: no fall back to the stream.
  No Face ID gate and no Mac-side notice (Aziz, 2026-12-04).
- **What comes, what hostd refuses.** Only the tab's registrable domain:
  cookies whose Domain is that site or below it and storage of its origins;
  expiry capped at 24 hours from the hand-off, session cookies stay session
  cookies, HttpOnly, Secure and SameSite kept; at most 300 cookies, 1,000
  storage items and 2 MiB. hostd refuses a trigger other than the person's
  two (`open_on_iphone`, `allowed_on_iphone`), a tab it does not list now (as
  a remote client, so incognito workspaces are hidden), an incognito store,
  the Agents profile, and every machine peer (a Mac or Cloud VM:
  `not_offered`, whatever it was granted). It travels only over the paired
  end-to-end link, like every other channel.
- **On the phone.** The phone checks the same bounds again
  (`SiteDataHandOff.bounded`) and sets what is left in that Mac's own data
  store (`WKWebsiteDataStore(forIdentifier:)`, an id derived from the Mac's
  device id): one Mac's sign-ins are never seen by another Mac's pages or by
  pages the person opened on the phone alone. Values are never logged: the
  logs say counts and refusal codes, the Mac id hashed, and the frame's
  descriptions and mirror carry counts only (`SiteDataHandOffTests`).
- **Taken away.** Never Allow for a Mac (the alert's Don't Allow, or
  Settings) empties that Mac's store; Remove Sign-ins (per Mac) and Remove All
  Sign-ins from Macs too. The Mac removed from the account, this iPhone
  removed from every Mac (unpair) and signing out also delete the stores and
  forget the choices (`MacSignIns.forget`, `forgetAll`).
- **Nothing flows back.** The phone never sends cookies or storage to the
  Mac; v1 is one frame from the Mac, then `eof`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. hostd reads one browser tab's cookies and storage through the app, for that tab's own site, only after the person's consent on the phone and with the Mac's switch on. |
| Mutates or destroys objects the session does not own? | No. The Mac's store is read, never written; the phone writes only its own per-Mac data store. |
| Reads local state the remote should not see? | Only the person's own sign-in for the site of a page they chose to open on their own paired phone, never incognito or the Agents profile, never for a machine peer, capped at 24 hours on the phone. |

## `folders`: the Mac's folders on the iPhone (consent per Mac, 2026-12-04)

Aziz, 2026-12-04: "make it so that the ios app can access all folders the mac
can access but we should ask them for permission with a native alert the first
time the folder information is needed". A paired iPhone can list any folder
the Mac's cmux app can read, and open a workspace (a terminal, `cd`) in one.
Before this, a phone reached only the folders of the Mac's open workspaces, its
recent folders and a typed path (Open Folder…), and `file` read only inside
those. Code: `folders.rs` (hostd), `MacFolderAccess.swift` and
`MacFolderBrowsing.swift` (phone), PROTOCOL.md `folders`.

- **No second question (2026-12-05).** Browse Folders… opens at once on a paired phone; the
  first-use alert below is gone (pairing is the only gate, see the top of this file). The
  per-Mac Don't Allow in Settings > Folders on Macs still closes it. Before 2026-12-05: the
  first time a flow needed a Mac's folders, the phone asked with a
  system alert, "Allow “cmux” to see folders on “<Mac>”?", Allow or Don't
  Allow. The answer is kept per Mac by its device id and shown and changed in
  Settings > Folders on Macs (Ask, Allow, Don't Allow). Allow All Macs there (and
  the onboarding page's "Access all folders on your Macs", behind a developer
  switch, off) allows every Mac without its own choice. Don't Allow keeps today's
  menu: Browse Folders… is not offered. Nothing is asked of the Mac before the
  person's Allow (`MacFolderBrowsingTests`).
- **The Mac's gate: a switch.** Settings > Mobile > Let iPhones Browse Folders
  (`mobile.phoneFolderAccess`, on by default, decided below). hostd
  serves `folders` only after the app reported it on
  (`{"type":"folder_access","enabled":bool}` on stdin); off, every op is refused
  `off` and `version` lists only `folders-switch-v1`, so the phone says which
  setting to turn on. Turning it off forgets every phone's grant: a kill switch
  for every phone at once.
- **The Mac's gate: a grant per phone.** `list` needs a grant this Mac holds
  for the asking phone's device id and identity key (`folder-grants.json` in
  hostd's state folder, mode 0600: device id, a SHA-256 of the identity key,
  the phone's name, the trigger, the time; a file that does not parse grants
  nothing). The phone sends `grant` only after the person's Allow, with the
  trigger saying which one (`allowed_on_iphone`, or `allowed_up_front` for
  Allow All Macs); any other trigger is refused. A phone that never sent one, a
  phone this Mac removed (`drop_phone` forgets its grant) and a phone whose
  identity key changed are refused `not_granted`. The phone's Don't Allow (in
  the alert or Settings), or Allow All Macs turned off, sends `revoke`. A
  machine peer (a Mac, a Linux host) is never offered the service.
- **Never more than the Mac app can read.** hostd is the app's child (same
  user; the app is its macOS responsible process), so the system's own checks
  apply, and a read the system refuses is `unreadable`.
- **No macOS privacy prompt from a phone** (LAUNCH-NO-TCC-PROMPTS). The
  folders macOS guards (the shared list `cmux-tui/crates/acpmux/data/protected-folders.json`:
  Desktop, Documents, Downloads, Pictures, Music, Movies, iCloud Drive, cloud
  storage, app containers, Mail, Messages, Safari, Calendars, `/Volumes`,
  `/Network`, `/net`) are entered only while the app has Full Disk Access,
  which hostd checks by opening the TCC database (refused, never asked), cached
  30 s. Without it they list locked (`privacy`) and are never touched: each
  path is checked a component at a time, before any stat, case-folded as APFS
  compares names, and the data-volume spelling (`/System/Volumes/Data/…`) is
  folded to the same path.
- **Credential and settings trees never.** `.ssh`, `.gnupg`, `.aws`, `.azure`,
  `.kube`, `.docker`, `.config`, `.password-store` and `Library` under home
  (`SENSITIVE_HOME_TREES`) list locked (`private`) and are never entered,
  whatever the switch, the grant or Full Disk Access say.
- **No escape.** A requested path is absolute or `~`, has no `..` and no NUL,
  and is at most 4 KiB. It resolves one component at a time; each prefix and
  each symlink's target is checked before it is followed, at most 40 links. The
  folder is opened `O_NOFOLLOW | O_DIRECTORY | O_NONBLOCK`, its real path
  (`F_GETPATH`) checked again, and read from that descriptor, so a component
  swapped for a symlink in between cannot escape (`folders_tests.rs`: symlinks
  into `.ssh` and Documents, a loop, `..`, the data-volume spelling, case
  spellings).
- **Names, not contents.** `list` returns one folder's names, kinds, sizes,
  dates and locks, at most 2,000 entries (20,000 scanned), hidden items only on
  request. File bytes come only through `file` (above), which still refuses any
  path with a hidden component. Paths and names are never logged: only ops,
  counts and refusal codes.
- **Forgotten.** On the phone, removing a Mac forgets its choice; removing this
  iPhone from every Mac and signing out forget every choice and Allow All Macs.
  On the Mac, the switch off forgets every grant and `drop_phone` forgets that
  phone's.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It lists folders, only for a phone the person allowed on the phone with this Mac's switch on. Opening a workspace there is the same `create-workspace {directory}` a typed path already sends. |
| Mutates or destroys objects the session does not own? | No. Read-only: `opendir`/`fstatat` on a descriptor; the only write is hostd's own grant record. |
| Reads local state the remote should not see? | Folder names the Mac app can read, never credential or settings trees, never a protected folder without Full Disk Access, never a prompt; contents only through `file`'s existing rules. |

## `surface`: streamed simulator tabs (2026-10-22)

A phone streams a Mac phone tab's iOS simulator (PROTOCOL.md `surface`,
verify/simulator-surface.md). This reuses the `browser` trust model; it adds
no new path for a peer and no new trust decision.

- **Who.** Only a paired phone of this Mac's owner opens the channel (the
  same gate as every service). It reaches only a tab the app's own daemon
  lists now as a phone page tab of an open workspace: hostd checks the
  `list-workspaces` answer, and the app checks its own store again before it
  starts a source (`PhoneSurfaceHosts`). No answer from the daemon streams
  nothing.
- **What it sees.** Only the simulator's own framebuffer: SimulatorKit's
  IOSurface of that device, the one the Mac's phone tab draws. No screen,
  window or other app is captured.
- **What it can do.** Touch the simulator, type text, press a short list of
  keys and Home or Lock: what a person at the Mac's phone tab can do. No
  install, launch, open-URL, location, appearance or recording reaches a
  phone; hostd drops any other input, and the source takes only those lines.
  One indirect effect: text a US keyboard cannot type (accents, emoji) is put
  on the simulator's pasteboard with `simctl pbcopy` and pasted, as the Mac's
  own phone tab does, so it also lands on that simulator's pasteboard (which
  Simulator.app may sync to the Mac's while it is open). The source applies
  input one event at a time from a bounded queue (256), so a flood cannot
  start more than one `simctl` at once.
- **Lifetime.** The source stops when its tab closes or shows another phone
  (checked at the start, on every input, frame and encode), and hostd hears
  `surface_gone`.
- **Loopback.** The app's source listens on `127.0.0.1` (accept local only),
  with a per-launch secret it gives hostd over stdin, compared in constant
  time. hostd's own host for each tab is on loopback with its own secret, as
  for a browser host.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No command or content: touches, text, keys and Home / Lock on the simulator the person already shows in a phone tab. |
| Mutates or destroys objects the session does not own? | Only the simulator's UI state, as the owner at the Mac's phone tab could change it. Nothing else on the Mac. |
| Reads local state the remote should not see? | The pictures of that simulator's screen, which the Mac shows in its phone tab. Nothing else. |

## Link transport: TURN over TLS, and no backend relay (`feat-cnx-ios-turntls`)

The WireGuard link's paths are plain UDP, TURN over UDP and, where UDP is
blocked, TURN over TLS on 443 (PROTOCOL.md "WireGuard paths"). The backend's
WebSocket relay of WireGuard datagrams is retired. None of this adds a way
into the Mac: every path carries the same WireGuard tunnel, whose keys came
from the admitted `wg-init` / `wg-resp` exchange.

- **Confidentiality and integrity stay end to end.** WireGuard authenticates
  and encrypts every datagram between the phone and the Mac. TLS to the TURN
  server only hides from the local network that the datagrams are WireGuard;
  the TURN operator sees the same ciphertext it sees over UDP. The TLS server
  name is the `turns:` URL's host, verified against the OS trust store
  (`rustls-platform-verifier`, ring), as are the signaling WebSocket and the
  HTTP API; a certificate the OS does not trust fails the allocation, and the
  dial goes on without that path. The OS store includes any root an MDM
  profile or the person installed, so a company network that inspects TLS
  (PROTOCOL.md "Corporate networks") can read and change this TLS. That gives
  it nothing on the link: WireGuard's keys come from the admitted `wg-init` /
  `wg-resp` exchange and the phone pins the Mac's identity key, so the proxy
  sees the ciphertext, addresses and short-lived TURN credentials it would see
  on the wire anyway, plus the bearer token it already sees in the app's
  URLSession API calls through the same proxy.
- **The system's proxy** carries the link's TCP connections where the
  settings name one (`CONNECT` or SOCKS5), with the user name and password the
  settings hold for it (HTTP Basic, SOCKS5). Those credentials go only to that
  proxy, never to the destination, and are never logged; a proxy that wants
  NTLM or Kerberos fails the dial with a sentence, nothing is retried with
  other credentials.
- **TURN credentials** come only from `/v1/ice` (short-lived Cloudflare TURN
  credentials, 1 h), never stored, and are the same ones WebRTC uses.
- **The TeamHub carries no data** (the session's WebSocket relay, below, is a
  separate object). It drops every binary frame and answers
  `relay_retired` at most once per socket and session every 5 s, naming the
  session. It still admits and forwards signals only between the two
  devices of a session (or to a Mac of the sender's own user), now including
  `wg-endpoints` (a roaming side's new addresses). An endpoint the peer
  learns this way is only a place to send ciphertext to: the tunnel accepts
  a datagram only if it authenticates under the session's keys.
- **Route confirmation** (`reach`) travels inside the tunnel, so only the
  peer can confirm a route; the retired relay marker was authenticated only
  by the backend. An older peer that never sends `reach` makes this side
  trust its authenticated datagrams instead, as before the marker existed.
- **A Mac takes a TURN allocation** only when its STUN servers never answer
  (its network drops UDP) or a debug option asks for one. The allocation
  relays only to the addresses the Mac sends to (TURN permissions), and the
  Mac's tunnel accepts nothing that does not authenticate.
- **Debug "Block UDP", "Proxy only" and "Drop WireGuard"** (`block_udp`,
  `proxy_only`, `drop_wireguard`; simulator `CMUX_MOBILE_DEV_BLOCK_UDP`,
  `CMUX_MOBILE_DEV_PROXY_ONLY`, `CMUX_MOBILE_DEV_DROP_WIREGUARD`, and
  `CMUX_MOBILE_DEV_PROXY` for the proxy itself) only narrow the phone's own
  paths (hostd reads the same variables for its own). A Release build ignores the setting; the
  environment variable is read by the shared Rust core, so it is a test
  hook for whoever launches the app with it, never a way to reach a Mac.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the tunnel's ciphertext travels, not what the link may do. |
| Mutates or destroys objects the session does not own? | No. A `wg-endpoints` signal is admitted only within its session and changes only that session's candidate addresses. |
| Reads local state the remote should not see? | No. The TURN server and the backend see ciphertext and addresses, as with TURN over UDP and the retired relay. |

## Link transport: the WebSocket relay on cmux's host (API 0.17.0, `cnx-link-https-relay`)

The last way a WireGuard link reaches the Mac (PROTOCOL.md "WebSocket
relay"): WireGuard datagrams in WebSocket messages on the mobile Worker's own
host, for networks that block UDP and every TURN host, or let only real HTTPS
through. Like TURN it adds a way for ciphertext to travel, not a way into the
Mac. Design and history: [docs/cmux-next/phone-link-https-relay.md](../docs/cmux-next/phone-link-https-relay.md).

- **Confidentiality and integrity stay end to end.** The relay forwards
  WireGuard datagrams it cannot decrypt or forge: the tunnel accepts only
  what authenticates under the session's keys from the admitted `wg-init` /
  `wg-resp` exchange. The Worker sees what a TURN operator sees: ciphertext,
  sizes, timing, plus the two device ids it already knows from signaling.
- **Who can join.** Only a device that the caller's own hub (one per user and
  build space) bound to that session at its first admitted signal, with that
  user's Stack token and that device's own relay ticket: a random value the
  hub made for each device of the session and stamped only on the signals it
  forwarded to that device's own signaling socket. Another user, a session id
  no signal opened, and a third device of the same user that names a party's
  device id get `403`, since none of them holds that device's ticket. The
  boundary is as strong as signaling's device identity, not stronger: the
  service has no per-device key, so a client holding the user's token could
  take over a device's signaling socket (closing the real one with 4000) and
  receive its ticket from the next signal. Each device gets one relay socket
  (a newer join replaces it). The object is named by the verified owner key,
  space and session id, so two users or two dev builds never share one.
- **Live sockets end with their session.** The hub closes a session's relay
  sockets when the session ends (`bye`, even to an offline peer, and its 24 h
  TTL, 4001), when one of its devices or the account is removed (4002), and
  the kill switch closes every live socket at its next frame (4003), not only
  new joins.
- **No impersonation.** The relay overwrites the frame's peer field with the
  sender's authenticated device id; a receiving side drops frames that name
  anyone but its session's peer. Frames go only to the other party's socket.
- **Route confirmation stays in the tunnel.** `reach` still travels inside
  WireGuard, so the relay can never confirm a route (the retired relay's
  marker was authenticated only by the backend, which is why it went).
- **Bounded.** Frames are 16 KiB at most, `datagrams` only, rate limited per
  socket (1500 frames, 8 MiB a second) and per user: what a socket relays is
  granted by the user's hub (64 KiB, doubling to 1 MiB per grant) from one
  budget across all of that user's sessions (480 MiB a minute by default),
  so opening more sessions buys no more bandwidth. The budget fails closed: a
  refusal holds for the hub's retry-after and a hub error grants nothing for
  1 s, so neither an over-budget sender nor an overloaded hub gets frames
  through or one hub call per frame, and the budget survives a hub wake. The
  relay object keeps no storage. `LINK_RELAY_MODE=off` refuses every join (`503 relay_off`) and
  closes live sockets; clients then fall back to their other paths and report
  the relay as off.
- **Debug "Relay via cmux (HTTPS) only"** (`force_relay`, simulator
  `CMUX_MOBILE_DEV_FORCE_RELAY`) only narrows the phone's own paths, like
  Block UDP.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the tunnel's ciphertext travels, not what the link may do. |
| Mutates or destroys objects the session does not own? | No. A join admits only the session's two devices, and a `wg-relay` signal is admitted only within its session. |
| Reads local state the remote should not see? | No. The Worker sees ciphertext, sizes and the two device ids, as TURN sees ciphertext and addresses. |

## Link transport: Tailscale only (`feat-cnx-ios-tailscale-only`)

Settings → Transport → **Tailscale only** carries the link over the person's own
tailnet (PROTOCOL.md "Tailscale-only links"): one plain TCP connection from the
phone's tailnet address to a one-session listener on the Mac's, through the
Tailscale app's VPN. cmux's own WireGuard, STUN, TURN and ICE never run. Neither
cmux mode installs a VPN configuration (the built-in WireGuard is userspace); this
mode only keeps cmux's own tunnel off.

- **Who may connect.** The dial is still admitted by the hub and hostd like any
  other (`fromUserId` is the Mac's own user, else `bye not_admitted`). The Mac
  opens the listener only for that admitted session, on its tailnet addresses
  only (100.64.0.0/10, fd7a:115c:a1e0::/48), with an OS-chosen port, for at most
  30 s, and closes it once the link and its input lane are taken. A connection
  must come from a tailnet address and present the session's 32-byte random
  token (sent phone → Mac through the hub, never shown) within 5 s; a wrong one
  is closed, and 16 bad ones close the listener. A token is good for one session.
- **What the link may do is unchanged.** The first channel is still `auth`
  (pairing, Mac identity pin): a connection that passes the token but is not a
  paired phone gets `unpaired` on every channel, exactly as on WireGuard.
- **Confidentiality and integrity come from Tailscale.** The TCP bytes are not
  encrypted by cmux; Tailscale's WireGuard encrypts them between the two
  devices' nodes. Anyone the person lets onto their tailnet can reach the
  listener's port during those 30 s, but not without the token, and not past
  `auth`. The hub sees the token (as it sees `wg-init` keys today): a hub that
  also sat on the person's tailnet could connect, and still not pass `auth`.
- **Fall back to WireGuard** (off by default) dials the built-in transport when
  Tailscale is off on either side; it is the same WireGuard path as the default,
  nothing new.
- **Debug `CMUX_MOBILE_DEV_TAILSCALE=on|off`** only changes what the phone
  believes about its own Tailscale state (Settings row, dial refusal); it is
  compiled out of Release.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It changes how the link's bytes travel, not what the link may do; `auth` still gates every channel. |
| Mutates or destroys objects the session does not own? | No. The listener serves one admitted session and closes. |
| Reads local state the remote should not see? | No. The hub sees a random token and `ip:port` tailnet addresses, which reveal no more than `wg-init` endpoints do. |

Decision for the person (Leo, `tbd-leo`): whether a link may rely on Tailscale's
encryption instead of cmux's own. Recommendation: yes, as an opt-in mode the
person picks, since Tailscale's WireGuard gives the same guarantees between the
two nodes and pairing still authenticates the phone.

## Media lane: browser video as RTP (WebRTC track or WireGuard UDP)

The media lane (PROTOCOL.md "Media lane") adds a way for bytes to travel, not
a way into the Mac. It is not a service and it opens nothing on the Mac.

- **Who reaches it.** Only the link's own peer. On WebRTC the lane is a track
  on the link's peer connection (the same DTLS keys). On WireGuard it is
  overlay UDP port 7422 inside the session's tunnel: the tunnel's keys came
  from the same admitted signaling exchange as the link (`wg-init` /
  `wg-resp`), the tunnel routes only the peer's overlay address, and the
  carrier also drops any datagram from another address or SSRC. No SRTP is
  added there because WireGuard already authenticates and encrypts each
  datagram; nothing listens on a real network interface.
- **What it sends.** Nothing until a `browser` channel claims it, and that
  channel is behind pairing like every other service (`auth` first). The
  lane carries only the claimed tab's encoded frames: the pictures the same
  channel would carry without the lane.
- **What the phone can send on it.** RTCP only: NACK, PLI, FIR, TWCC and
  receiver reports. A NACK makes the Mac resend a packet it sent to that same
  phone (at most 3 times); PLI and FIR make the claimed tab's encoder produce
  a keyframe (at most every 250 ms); TWCC lowers or raises that tab's bitrate.
  RTP from the phone is dropped. None of it reaches the browser host as input,
  and none of it names a tab, a file or a command.
- **Roaming** reuses the tunnel; the lane is never negotiated again, so a
  network change cannot attach it to anyone else.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It moves the encoded frames of a tab the paired phone already opened; its RTCP only paces and repairs that stream. |
| Mutates or destroys objects the session does not own? | No. A keyframe request or a bitrate change affects only the claiming tab's encoder. |
| Reads local state the remote should not see? | No. Only frames of the phone's own tab, which the `browser` channel would carry anyway. |

## `daemon`: agent tabs and tab create, close and select

Added by `feat-cnx-ios-dataflow` so tabs made on the phone are real tabs of
the Mac.

- **Terminal and browser tabs** use commands already on the allowlist:
  `new-tab {pane, cols, rows}` (size and placement only, as above),
  `new-browser-tab {url, pane}`, and `close-surface {surface}`. The phone still
  never names a folder: hostd adds the Mac's own choice to a phone's `new-tab`,
  the folder of that pane's active tab (else another tab of the pane, else of
  its workspace), from the daemon's own `list-workspaces`, canonicalized, never
  `/`, the home folder or above (`pane_folder`). The terminal opens where the
  person's other terminals in that workspace already are, as one made on the
  Mac does; it gains no folder the phone's terminals in that pane lack. Selecting a
  tab stays on the phone (it remembers the last tab per workspace). The phone
  never sends `select-tab` or `report-focus` for its own navigation, because
  both move the Mac's view for the person sitting at it.
- **Close Tab in one round trip** (trace-ios; Leo, 2026-11-25: "are we also doing more work on
  perf while we're here? for the app especially?"): `close-tabs {surfaces, end_terminals}` is on
  the allowlist (hostd's `ALLOWED_COMMANDS` and the Swift mirror, its fields generated from the
  daemon schema). It is the same authority as `close-surface` followed by `close-terminal` of each
  terminal whose views all close, which the phone already had, done in one daemon commit
  (`batch-close-v1`). It names no program, folder or environment; `end_terminals` ends only
  terminals no other view keeps. A Mac that refuses it gets the old two commands.
- **Trace id (`_meta`)**: any line command may carry `_meta: {"traceId": ID}`, the W3C trace id
  that ties the phone's spans to the Mac's (cmux#55505's format). The ID is 1 to 128 ASCII letters,
  digits or `-`; any other `_meta` member or shape is refused (`trace_meta_refusal` in hostd,
  `traceMetaRefusal` in the Swift mirror). The daemon ignores it. It grants and reads nothing.
  Tests: `close_tabs_takes_a_trace_id_only` (policy), `DaemonLanePolicyCloseTabsTests`.
- **Agent chat tabs:** `new-conversation-tab` is new on the allowlist, and
  `DaemonPolicy::agent_tab_verdict` narrows it to one shape. Rule 2 answers:

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It creates one tab that shows an acpmux session of this Mac. The tab itself runs nothing. The session behind it is created over the phone's `acpmux` lane with `session/new`, under acpmux's remote guard: an existing folder, an asking policy, no MCP servers, and folder trust held for the person to answer. opencode and the codex-acp adapter are refused families there; Codex on the `codex app-server` bridge starts in its asking mode (round 2, below). The phone may set only `pane`, `workspace`, `cols`, `rows`, `origin`, `mutation_id`, `transaction` and `agent_session {harness, session, host_name}`. `harness` and `session` must be short identifiers (`[A-Za-z0-9._:-]`, at most 64 and 128 bytes). `host_name` is a display name of at most 256 bytes with no control characters. `conversation`/`owner` (another conversation owner), `page`/`route` (the app's own pages) and any other field are refused. |
| Mutates or destroys objects the session does not own? | `agent_session.host` is never the phone's choice. hostd sets it to this Mac's own `install:<id>` (`CMUX_MOBILE_AGENT_TAB_HOST`, supplied by the app's `AgentTabStore.localHost`). A phone that names any other host, such as a `registry:` host or another Mac's install, is refused. The tab therefore always belongs to this Mac's acpmux and shows in the Mac app as its own chat. Without `CMUX_MOBILE_AGENT_TAB_HOST` (an older app), every `new-conversation-tab` is refused with `unavailable`. The Swift mirror refuses it always, because the irx lane has no such host. |
| Reads local state the remote should not see? | No new read. A session id the phone names is one it can already attach to over `acpmux`. |

- **Rule 3:** no field carries a command, argv, environment or folder. The
  agent's folder is the `session/new` cwd, which acpmux checks.
- **Rule 6 (tests):** `agent_tabs_get_this_macs_host` and
  `agent_tabs_refuse_other_sources_and_hosts` (policy), and the
  `new-conversation-tab` rewrite in `tests/host.rs`.
- **Starting an unbound agent tab's chat** (ask-76b8e41001; Leo, 2026-11-18: "you should be able
  to just start the chat right there"): a New Agent Chat tab the Mac made that nobody wrote in has
  no session. Its first send on the phone starts the session over `acpmux` (`session/new`, the same
  start and guard as the phone's New Agent Chat above), then binds the tab to it with
  `bind-conversation-tab-session`, which is new on the allowlist. The phone starts only a tab
  recorded for this Mac (`install:` host, or none); a tab whose chat another machine starts is
  refused on the phone. `unbound_bind_refusal` narrows the command:

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It records which acpmux session an existing agent tab shows. The phone may send only `surface` (a number), `session` (a short identifier, as above) and `expected_session`, which must be `null`. Any other field is refused, `harness` included: the daemon changes a bound tab's harness when the named session is the tab's own, whatever `expected_session` says, so a phone could relabel a live chat. Without it, binding a tab's own session changes nothing, and the tab keeps the agent the Mac recorded. |
| Mutates or destroys objects the session does not own? | Only a tab with no chat yet. `expected_session: null` is the daemon's compare-and-swap, so a tab that has a session (the Mac or another phone started one first) refuses with `conversation_tab.session_conflict`, and a phone never takes a chat away from a tab. The daemon also refuses a tab whose chat another machine starts (`machine:` host). |
| Reads local state the remote should not see? | No new read. The tab then shows a session the phone can already attach to over `acpmux`, the same reach as `new-conversation-tab`'s `agent_session.session`. |

  Tests: `a_phone_binds_only_an_unbound_agent_tab` (policy).

  Since 2026-11-28 the phone app no longer sends this command: the unbound tab shows its "hasn't
  started in this tab" notice again and the chat starts from the Mac (#47551's phone start was
  undone). The policy stays as written so hostd keeps matching the Mac lane's list
  (`mirrors_the_swift_allowlist`).

## `daemon`: terminal agents in the Feed

The Feed shows events of agents that run in terminal tabs (Codex, Claude Code)
from the daemon's notification ledger, as the Mac's notifications panel does.
It uses only commands that were already on the allowlist, and adds none:
`subscribe` (the `notification` event), `list-notifications {limit}` (read
the ledger) and `ack-tab-notifications {surface}` (mark a tab's notifications
read when the person reads them on the phone). Rule 2 answers:

- Executes commands or opens content: no. An ask from a terminal agent (an
  approval or a question in its TUI) is not answered from the Feed; the item
  opens the terminal tab. (A finished turn takes a typed reply: below.)
- Mutates objects the session does not own: the read mark is the person's
  own, on their own tab, the same mark the Mac's panel sets.
- Reads local state: the notification titles and bodies the Mac already shows
  for the person's own tabs. Agent hooks redact prompt text before the
  journal accepts it, so the body is at most the tool an approval waits on.
- Rule 6: `allows_the_terminal_feed` (policy) covers these exact lines and
  refuses the activity stream, the session journal and replies into a terminal.

### Terminal agents' texts and the Feed reply to a terminal agent (`feat-cmux-next-terminal-agent-feed`)

A terminal agent's Feed card now shows what a GUI chat's shows. Its prompt,
its whole last answer, or a failed tool's error text ride on the daemon's
live `notification` event (`id`, `prompt`, `message`). They are kept in the
daemon's memory only, as the banner's `preview` already was: not in the
ledger, the journal, a log or any daemon file. The behavior test
`a_finished_turn_notification_carries_the_whole_prompt_and_answer_for_the_feed`
checks the daemon's folders after a checkpoint. The texts are up to 4000
characters each. The phone keeps them in its own Feed archive, as it keeps a
GUI chat's preview. That includes a failed tool's error text, which, like the
Mac's own banner, is not redacted: error output can name a path or a value
the agent printed. They never go into a push. The phone reads the texts
through the `subscribe` it already had. No command was added.

**Feed reply to a terminal agent.** A finished turn's card or an error's card
takes a typed reply. The phone types it into that terminal's agent and
submits it, as the Mac's `notify --reply` banner does (paste, then Return as
its own key). It uses only lines the phone's terminal keyboard already sends:
`identify` (for the daemon's capabilities), `process-info {surface}`, then
one `send {surface, text, paste: true, submit: true, expect_foreground,
expect_agent: {session}}`. `notification-reply` stays refused. Policy test:
`allows_the_terminal_feed_reply`.

Who may reply:
- **Owner only.** The paired owner's phone can reply, over its own approved
  link (device key, owner-only admission, "Who the peer is"). The reply goes
  to the item's own Mac, never another linked Mac
  (`LiveCoordinator.terminalFeed(macID:)`), over that Mac's current daemon
  connection. A write is refused if the connection changed while the reply
  was on its way (`connectionSerial`). After a reconnect, the phone reads the
  ledger again before it allows a reply.

When a reply goes in: the phone checks first (`TerminalFeed.reply`), then
the daemon checks again right before the write. The phone's view can be a
moment old, so the daemon checks are the guarantee.
- **The daemon.** `send-expect-agent-v1` (`cmd_terminal_io.rs`), checked
  just before the write, in one command with no gap between the text and
  Return (`submit`):
  - **Foreground program.** It must still be the foreground program
    (`expect_foreground`, its full path). So text never lands in a shell
    that took the terminal back, or in another program.
  - **At its prompt.** The terminal's agent must be `idle` or `done`
    (`expect_agent`). Typed text, or the Return, would otherwise answer
    something else: refused while it works, or while it is blocked on an
    approval or a question. Those are answered in the terminal.
  - **Same session.** The agent must be in the harness session that
    posted the event (`expect_agent.session`, the event's `session`). A
    new session in the same terminal, after a restart or `/clear`, is
    refused.
  - **Older Macs.** A Mac whose daemon lacks `send-expect-agent-v1` takes
    no reply from the Feed. The phone asks `identify` first.
- **The phone**, before it sends:
  - The event must still be its terminal's newest. A later event means the
    agent moved on.
  - The terminal must still run an agent of the same harness.
  - The foreground program must not be a shell.
  - The reply's control characters are dropped, except line breaks and
    tabs. An escape inside a paste would end the paste early and send the
    rest as keys.
  - One reply at a time per card.
  - A link that drops after the send went out says the reply may have
    arrived, so it is not typed twice.

Rule 2 answers:
- **Executes commands?** It types text into a program's input, which the
  phone's terminal view already allows on any of the person's terminals. The
  reply narrows that: one terminal, one waiting agent, a program that is not a
  shell.
- **Mutates objects the session does not own?** No. The terminal is the
  person's own.
- **Reads local state?** The agent's own prompt and answer, which the person
  sees on the Mac's screen and in its banner.

This is not a trust-policy change. A paired phone could already type into
these terminals. The lock-screen notification reply (`cmux.terminal.reply`,
`notification-reply`) is a different path. It stays held behind #13742 in
the push-fallback branch, and this branch adds no notification action.

### Answering a terminal agent's question from the phone (`rich-push-termq`)

A terminal-hosted Claude Code AskUserQuestion is answered from the Feed card or
its notification by typing the answer into that terminal. No command is added
to the allowlist: the phone uses `read-screen {surface}` and `send {surface,
bytes}`, which its own keyboard already uses on the person's terminals.

- Where the question comes from: the agent hook reads the tool input before
  redaction and sends it beside the journal event (`live_question`); the daemon
  keeps it in memory only while the agent waits (never the journal, the ledger,
  the database or a log; `an_agent_question_reaches_the_notification_and_its_row_in_memory_only`
  checks the state folder). A program's OSC notification never carries a
  question; a program that runs the agent hook helper itself can post one, which still
  only lets the person's chosen option numbers and printable text reach that terminal (`a_terminal_agent_question_pushes_as_a_question`).
- What is typed: only keys that select the person's chosen options
  (`TerminalQuestionKeys`): option numbers, Tab, arrow-down, Return, Escape,
  and "Other" text limited to printable characters, so a free-text answer can
  never press Return, an arrow or Escape it was not meant to.
- Where it is typed: only while `read-screen` shows this question with each of
  its options at its own number. A terminal that moved on (a shell, another
  prompt, another question) gets nothing, and the card says so.
- Which question: a notification answers only the question it was sent for (its push is
  named by a hash of the question and its options; the phone types only while that question is pending), never a
  newer one on the same tab.
- When: a notification's answer is a foreground action (the app is open and
  unlocked); nothing is typed from the lock screen. Lock-screen terminal input
  is PR B's held policy (`verify/notifications-trust.md`).
- Residual: the screen check reads text, so an agent that draws a lookalike
  question screen in the same terminal could receive the keys; they are still
  only the person's chosen option numbers and printable text, into a terminal
  the person already types into from the phone.

### Answering a terminal agent's approval from the phone (`feat-cmux-next-terminal-feed-content`)

A terminal-hosted Claude Code permission prompt ("Do you want to proceed?") is
answered from its Feed card with **Allow once** or **Deny**, the same way a
question is: by typing on that terminal's approval screen. No command is added
to the allowlist: the phone uses `read-screen {surface}` and `send {surface,
bytes}`, which its own keyboard already uses on the person's terminals.

- Where the approval comes from: the agent hook reads Claude Code's
  `PermissionRequest` tool input before redaction and sends `{harness, tool,
  command?, target?, description?}` beside the journal event
  (`live_approval`); the daemon keeps it in memory only, on the
  notification's `list-notifications` row, while the agent is blocked on it
  (never the journal, the ledger, the database or a log). While the daemon
  cannot be reached, the hook's private per-agent queue (`hook-spool/`,
  owner-only, deleted once the daemon answers) holds the request line with it,
  as it already does for `live_prompt`, `live_reply` and `live_question`. It leaves when the
  agent works, idles or ends (`an_approval_leaves_the_ledger_row_once_the_agent_moves_on`).
  Only Claude Code's (`claude`, `claude-code`) and never for AskUserQuestion
  (its own card) or ExitPlanMode (a plan review keeps "Answer in Terminal").
- What is typed: one key. Allow once is `1` (Claude Code's "1. Yes"); Deny is
  Escape (its "No" / "Esc to cancel"). A lasting grant ("Yes, and don't ask
  again", "switch to auto mode") is never offered from a phone, as for agent
  chats (`ACPPermissionRequest.phoneOptions`).
- Which approval: right before typing, the phone makes its own
  `list-notifications` request for this answer (never its last read, nor a
  coalesced read that may not run) and goes on only while this very row still
  carries this very approval (the agent still blocked on it). A failed read
  types nothing.
- Where it is typed: only while `read-screen` shows Claude Code's approval
  dialog at the bottom of the screen: from the last horizontal rule above
  "Do you want to" down to "Esc to cancel" as the last line, with "1. Yes" as
  the row under the question. A command must show in full above the question
  (spaces and line breaks ignored, so a wrapped command still matches; the
  first 400 characters of a longer one); a file's name must be in the question
  ("Do you want to create todo.txt?"). The transcript above the dialog never
  counts, so a stale card can never answer a newer approval, even one whose
  command starts the same way. An approval the dialog cannot be told by (no
  command and no file: an MCP tool, a URL) gets no buttons and keeps "Answer
  in Terminal". A terminal that moved on gets nothing, and the card says so.
- Who: the paired owner's phone only, over its approved link (the same
  admission as the terminal keyboard and the Feed reply).
- Residual: as for questions, the screen check reads text, so an agent that
  draws a lookalike approval screen in the same terminal could receive the
  `1`; it is still one key into a terminal the person already types into
  from the phone.

## `acpmux`: agent chats in the person's workspaces (`feat-cnx-ios-agentcwd`, in `feat-cnx-ios-parity`)

Implemented on `feat-cnx-ios-parity` (2026-10-14) after the person asked that
the phone do everything the Mac app does; the trust call is recorded for
review in `verify/13742-recommendation.md` ("Agent chats in workspace folders")
and stays listed under "Decisions for the person" until they confirm it. A
phone's New Claude Chat in a workspace failed with "cwd is refused:
a remote WebSocket connection may use only a known project or a configured
webRoots folder". acpmux's remote guard (`acpmux/src/server/remote_guard.rs`,
`web_roots`) lets a `Web` connection start a session only below `webRoots`
(config.json) or a known project, which is the folder of a session acpmux
already has. A new workspace folder is neither.

The change: the Mac app also hands acpmux, on its person connection, the
folders of the tabs its daemon lists now (`_acpmux/workspace_roots_set`, kept in
memory only, the same connection and person proof as the phone approvers). It
sends none while iPhone connections are off or nobody is signed in, and an
empty list when they turn off. acpmux adds them to the Web roots under the
existing guards: `/`, the home folder and every folder above it are dropped,
and paths are canonicalized (symlinks, `..`) before the check. This is the
same set of folders as `file`'s tab-folder rule (`feat-cnx-ios-fileroots`).

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | The phone could already prompt agents in known projects. This lets it start one in a folder where the person already has a tab open. The agent still runs under the Web rules: asking policy only, no MCP servers from the phone, an asking mode, each tool approval answered by the person (on the Mac, or with the phone's approval-key signature). |
| Mutates or destroys objects the session does not own? | No new methods. Only the folder a session may start in widens, to folders the person has open in their own daemon. |
| Reads local state the remote should not see? | An agent in that folder reads what its approved tools read there, as today in known projects. Folders with no open tab, `/` and `~` (and above) stay refused, and so does a folder that is only reachable through a symlink. The folder list itself never reaches the phone. |
| Whose objects? | The Mac owner's own daemon session (the app's), set only by a connection that proved the app's person key; neither an agent, a page nor the phone can set it (`person_required`). |

- **Tests:** acpmux `tests/workspace_roots.rs` (refused before; only the
  person sets the list; `/` and home dropped; the folder and a folder below it
  pass; elsewhere, a symlink out and `..` out are refused; cleared refuses
  again). acpmux `person_allow`, `remote_guard` and the lib tests still pass.
- **Who steers the list:** it is the folders of the tabs open now, and a phone
  can change a tab's folder by typing `cd` in its terminal, so in practice a
  phone can start a chat in any folder below home that it can `cd` to (never
  home itself, `/` or above). That adds no new reach: the same phone can already
  type any command in that terminal, and every agent tool still asks. The list is
  held by acpmux for every Web connection with the listener token (cmux-mobile-host's
  splice is the only one the app opens), not per phone.
- **Turning it off:** the Mac app sends an empty list when iPhone connections
  turn off or the account signs out, reconnecting once to deliver it
  (`MobileHostApproverSync.rootsClearPending`); the list is memory only and goes with
  acpmux.
- **What stayed refused until 2026-12-05** (lifted by "A paired phone has the Mac app's own
  powers" at the top): the phone sent no `cwd` to the daemon, no
  command, argv, env, mode or permission policy other than `ask`; opencode and the
  codex-acp adapter were refused families (`web_modes.rs`; Codex on the app-server
  bridge starts in its asking mode, round 2); MCP servers stay empty. On a Mac
  older than the app tab start, the phone's own guard says why before it asks: a
  workspace whose folder is the home folder (or above) gets "Agent chats start in
  a project folder" instead of acpmux's refusal (`LiveWorkspaceCreationBackend.isHomeOrAbove`).
- **New Agent Chat in any folder (2026-12-05):** on a Mac with the app tab start
  (`agent-session-start-app-tab-v1`) the phone refuses no folder. It makes the
  workspace and its unbound chat tab, and the chat's first send names the folder
  (absolute; `~` is spelled out from the Mac's own workspace folders) to the Mac's
  daemon, `agent-session-start {surface, cwd, home_confirmed?}`. The daemon judges it
  exactly as for the Mac's own pane (`agent_session_start_app_tab.rs` `app_tab_folder`):
  a folder that exists starts there, the home folder only after the person answers
  the Mac's "Start in your home folder?" in the chat, `/` and the folders above home
  never, and the folder's trust question still comes first. No acpmux Web root is
  widened: the start runs on the daemon's own connection, as the Mac's does. This
  gives the phone nothing new: it can already open a terminal workspace in any folder
  (Browse Folders…, after the person's Allow) and run the agent's CLI there.

### A workspace with no folder: its own private folder (I17, 2026-12-03)

A workspace with no terminal tab (or only one in the home folder) gave the phone no folder, and
the phone told the person to open a terminal tab first. The Mac's own New Agent Chat starts such
a chat in the workspace's private agent-home folder, `<data folder>/cmux-next/agent-home/<workspace
key>`, which it makes (owner-only, marked made by cmux). The phone now does what the Mac does:

- It asks the Mac's daemon where the chat starts: `workspace.agent_start.get {workspace}`, the
  one rule the Mac reads (`state/agent_start.rs`: the chosen folder, a terminal's project folder,
  else the agent-home folder; never home). Both phone lanes allow it as a read with only a
  workspace id (cmux-mobile-host `policy.rs`, `DaemonLanePolicy`). Never a `cwd` seed: the daemon
  checks a seed on disk, so a phone's would tell it which folders exist on the Mac.
- acpmux's remote guard admits a Web `session/new` whose `cwd` is exactly such a folder (a direct
  child of the agent-home base named by a workspace key, `[A-Za-z0-9_-]`, 1 to 128) and makes it
  as the app does: every folder at or under the base a real folder, never a symlink; the missing
  ones made 0700; the folder this user's; the made-by-cmux marker written
  (`server/remote_guard/agent_home_folder.rs`). It is admitted outside the Web roots.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | An agent starts in an empty private folder cmux made for that workspace's chats, under every Web rule above (asking policy, no MCP servers, an asking mode, each tool approval answered by the person). |
| Mutates or destroys objects the session does not own? | It can make an empty owner-only folder under the agent-home base, named by a workspace key. It replaces or follows nothing (a symlink anywhere refuses it). |
| Reads local state the remote should not see? | The folder holds only what that workspace's chats wrote there. The answer names a folder the phone's own tree already shows, or the agent-home path. The base, a folder deeper in it and every other folder outside the roots stay refused. |
| Whose objects? | The person's own workspaces. A phone that names another workspace key gets that workspace's folder, which the same phone could already chat in. |

- **Tests:** acpmux `tests/remote_guard_agent_home.rs` and `agent_home_folder.rs`'s unit tests;
  cmux-mobile-host `a_phone_reads_where_a_workspaces_new_chat_starts_and_names_no_folder`;
  `DaemonLanePolicyResourceTests`; CmuxMobileLive `NoFolderAgentStartTests`.

## Parity with the Mac app's tab and workspace actions (`feat-cnx-ios-parity`)

`verify/parity-mac.md` lists every Mac action and the phone's state. The
actions added there use only commands already on the daemon allowlist; none
were added to `policy.rs` or `DaemonLanePolicy.swift`:

| Phone action | Line it sends | Rule 2 notes |
| --- | --- | --- |
| New Agent Chat, New Agent Chat With… | acpmux `_acpmux/harnesses`, `_acpmux/models` (reads), `session/new` (harness, `policy: ask`, workspace folder), `session/set_model` on the phone's own new session; daemon `new-conversation-tab` (host set by hostd) | The catalog read is the one the handoff sheet already made. A model choice is a free config (`FREE_CONFIG_IDS`), never a mode. A Claude chat the Mac started takes the owner's own paired phone's prompts, stops, answers, model and mode, as the Mac's do (acpmux D13: a live `phone` credential; in a mode that does not ask, only while the phone's Full-access setting is on, the one the Mac app issues for a phone its host admits under the Mac owner's account; removing the phone revokes it). With the phone's Full-access setting off, the owner's phone still passes the D13 refusal, so the user's own Claude permission rules run in a turn it sends; every other Web rule (an asking mode, an asking policy, no lasting grant, the sandbox) still holds it, as Leo asked on 2026-11-14 ("chat writable in both directions"). Any other client is refused with `remote.local_claude_session` and `action: new_chat`. |
| Rename Tab… | `rename-surface {surface, name}` | The person's own tab; the name is text the daemon shows. |
| Duplicate Tab | `new-tab {pane}` (folder chosen by hostd, `with_pane_folder`), `new-browser-tab {url, pane}` (http/https only) | Same as New Terminal and New Browser Tab. Agent chats have no duplicate. |
| Drag to reorder tabs | `move-tab {surface, pane, index}` | Position only, within the person's workspaces. |
| New Workspace in a recent folder | `new-workspace {name}`, then `send {surface, text: "cd '<folder>' && clear\n"}` into the new terminal | The same input the person can type into any phone terminal; no `cwd` reaches the daemon. The folder is single-quoted, and a folder with any control or format character (DEL, ^U, ESC, line separators), a backslash or `!` is never typed, since a shell's line editor acts on those inside quotes (`foldersThatCouldEditTheLineAreNeverTyped`). |

Tests: CmuxMobileKit `WorkspaceTabsSourceTests` (`agentChatsAreOneModelAgnosticEntry`,
`newAgentChatWithOpensTheChooser`, `aKindTheMacCantOpenStaysWithItsReason`,
`renameDuplicateAndMoveTabs`), `AgentCatalogTests`, `WorkspaceFolderTests`,
`TabNoticeTests`; hostd `policy::tests` (unchanged allowlist, `mirrors_the_swift_allowlist`).

## Workspace pins, order and Clear All Notifications (`feat-cnx-ios-parity2`)

Parity round 2 added the Mac's workspace pin, color, order, bulk close, read
marks and Clear All Notifications to the phone. Color, the legacy pin flag,
read marks and closing use commands that were already allowed
(`set-workspace-metadata {color | pinned | marked_unread}`,
`ack-tab-notifications`, `close-workspace`, `move-workspace`). Four entries are
new, in both `policy.rs` and `DaemonLanePolicy.swift` (deny by default; the
mirror test checks the commands, the resource operations and their params):

| New entry | What the phone sends | Why |
| --- | --- | --- |
| `list-personal` (command, read) | `{"cmd":"list-personal"}` | The person's own sidebar order, so the phone lists workspaces in the Mac's order. |
| `set-personal-workspace` (command) | `{session_id, workspace_key, index}` only, and hostd forwards it only when the Mac's own `list-workspaces` (read on a separate connection) has that `registry_id` and that workspace `key` | Move Workspace Up / Down on a Mac with personal order (the Mac's `movePersonalWorkspace`). |
| `notification.clear` (resource op) | `params {machine: current, session: current}`, an idempotency key | Clear All Notifications (the Mac's `clearAllNotifications`). |
| `sidebar_layout.get` (resource op, read) | `params {machine: current, session: current}` | Which workspaces the person pinned (tiles in the Mac's pinned section). |
| `sidebar.get` (resource op, read) | `params {machine: current, session: current}` | The sidebar document (`sidebar-doc-v1`): which workspaces the person pinned, on a Mac whose sidebar draws from it (its old `sidebar_layout` is frozen then). |
| `sidebar.pin` / `sidebar.unpin` (resource ops) | `params.items` = exactly one workspace item id (`itm_w_<session uuid>_ws_<hex>`), an idempotency key, and hostd forwards it only when the Mac's own `list-workspaces` has that session as `registry_id` and lists that workspace | Pin / Unpin Workspace on a Mac with the sidebar document, as the Mac's own sidebar: moves the item between Pinned and its own machine section. |
| `sidebar_layout.update` (resource op) | `params.op = {"kind":"item.remove","id":"itm_<16 base32>"}`, an idempotency key, and hostd forwards it only when a fresh `sidebar_layout.get` it reads itself has that item in `sec_pinned` with a `workspace` ref | Unpin Workspace: removes the pinned tile, as the Mac's `unpinOp`. |

A `cmux.protocol/2` line was refused outright before (no `cmd`). Now hostd
checks it member by member and sends on the object it checked, serialized
again (`Verdict::Rewrite`), so a duplicate key cannot mean one thing to the
filter and another to the daemon. Envelope members other than `protocol`,
`type`, `id`, `operation`, `params` and `idempotency_key` are refused, so a
phone never sends an `origin` claim or a launch `credential`. A refusal is a
v2 failure response (`origin.forbidden`, reason `phone_policy`).

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. None of the five carries a program, a path, a URL, an environment or text that is run. `set-personal-workspace` refuses every field but the three above (never `group`, `browser_profile_id`, `theme`, or `remote_localhost`, which would open the Mac's loopback to a remote workspace's browser). |
| Mutates or destroys objects the session does not own? | Only the person's own state, and only objects the Mac itself confirms (`services::owned_check`, on a separate daemon connection, before the line is sent; a Mac that cannot answer refuses): `set-personal-workspace` only for a live workspace of this session, so a phone cannot create personal rows for made-up sessions or keys; `item.remove` only of a pinned workspace tile, never a custom section's item or an app or link tile. Personal order and the sidebar layout are the signed-in person's own (`profiles-v1`, `sidebar-layout-v1`, home session). `notification.clear` takes no `terminal_id` and only `machine`/`session` = `current`, so it clears this session's ledger exactly as the Mac's Clear All Notifications does; it deletes no terminal, tab or file. `sidebar_layout.update` is limited to removing an item whose id the Mac app minted (`itm_` + 16 characters of `a-z2-7`), so the built-in items (`itm_home`, `itm_account`) and sections can never be removed, and no item, section or reset can be added. A removed pin is the same as Unpin on the Mac and can be pinned again. |
| Reads local state the remote should not see? | `list-personal` and `sidebar_layout.get` return the person's own sidebar organization (order, groups, pins, room names, per-workspace themes). The phone already reads every workspace, group and tab name through `list-workspaces` and `list-workspace-groups`; no secret, path outside the workspaces, or credential is in them. |
| Origin | The daemon gives the phone's lane origin `agent` (it cannot prove the install key). None of these operations is user-only (`USER_ONLY_OPERATIONS`), and a phone's line can carry no origin claim. |

- **Swift lane:** `DaemonLanePolicy` has no ownership check, so it refuses
  `set-personal-workspace` and `sidebar_layout.update` (its allowlist text
  still mirrors hostd's). Its `index` must be a non-negative integer, as
  Rust's `is_u64` (never 3.0, a Bool, or past `Int.max`).
- **Rule 6 (tests):** hostd `policy::tests::ownership_is_checked_against_the_macs_state`
  (another session's row, an unknown key, another section's item, a link
  tile, an unknown item refused), `duplicate_keys_are_sent_as_checked`,
  `allows_the_workspace_resource_ops`,
  `refuses_other_resource_ops_and_params` (other operations, another
  machine or session, `terminal_id`, no idempotency key, a reset, a built-in
  item, an extra op member, an add, an origin claim, a credential,
  protocol/1), `personal_order_is_a_place_only` (allowed with an owned
  workspace; `remote_localhost`, `group`, `theme`, browser profile, a
  negative index, a missing session refused), `mirrors_the_swift_allowlist`;
  Swift `DaemonLanePolicyResourceTests` (`ownershipLinesAreRefusedOnThisLane`,
  `duplicateKeysAreSentAsChecked`, `indexIsAnIntegerPlace`).
- **Pin from the phone** sends the legacy flag (`set-workspace-metadata
  {pinned: true}`), already allowed. A Mac whose sidebar has pinned tiles
  turns a flagged workspace into its tile and clears the flag
  (`SidebarLayoutService.migrateLegacyPins`), so the phone never adds layout
  items itself.

## Workspace groups (`feat-cnx-ios-parity3`)

Parity round 3 shows the Mac's workspace groups in the phone's Workspaces list
and adds the Mac's group actions that fit a phone. On a Mac with personal order
the Mac's sidebar keeps groups as the person's own rows in the home session and
changes them with `cmux.protocol/2` state operations
(`StateResourceClient+Groups.swift`); the phone sends the same ones. The legacy
commands (`create-personal-group`, `set-personal-workspace {group}`) are not
used, and `set-personal-workspace` still refuses `group`. The shared-group
commands already on the list (`create-workspace-group` …
`move-workspace-to-group`) are for a Mac without personal order; the phone does
not send them. Four resource operations are new, in both `policy.rs` and
`DaemonLanePolicy.swift` (deny by default; the mirror test checks them and their
params):

| New entry | What the phone sends | Why |
| --- | --- | --- |
| `workspace_group.create` | `params {machine: current, session: current, name, color, room}`, an idempotency key. `name`: 1-256 characters, not blank, no control characters. `color`: one of the Mac's nine group colors. `room`: 1-64 of `[A-Za-z0-9_.:-]` | Move Workspace to New Group (the Mac's `workspace.moveToNewGroup`), in the room of the Mac window that shows the workspace. |
| `workspace_group.update` | `params {…, workspace_group, name?, color?, collapsed?}` (at least one), and hostd forwards it only when the Mac's own `list-personal` has that group and every row in it is a workspace of this session (`registry_id` from `list-workspaces`) | Rename Group…, Set Workspace Group Color…, and `collapsed: true` for Close Workspaces in Group on a pinned group (the Mac's `closeGroup` keeps it, folded and empty). Collapse / Expand Workspace Group on the phone is the phone's own view since 2026-12-04 and sends nothing. |
| `workspace_group.delete` | `params {…, workspace_group}`, same ownership check | Ungroup Workspaces and Delete Group (both keep the workspaces open; the Mac records the group in its closed history, so Reopen Closed brings it back). |
| `workspace.place` | `params {…, workspace: "ws_…", group: "<id>" or null}`, and hostd forwards it only when `list-workspaces` lists that `resource_id`, and, for a group, that group passes the same check | Move Workspace to Group… and Remove Workspace from Group (and the second step of Move Workspace to New Group). |

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. None of the four carries a program, a path, a URL, an environment or text that is run. Only the params above pass; `command`, `argv`, `cwd`, `env`, `index`, `icon`, `pinned`, `top_index` and anything else are refused. A group name is stored and drawn as text in the Mac's sidebar (the same field the Mac's own rename writes). |
| Mutates or destroys objects the session does not own? | Only the person's own sidebar organization, and only objects the Mac itself confirms (`services::owned_check`, on a separate daemon connection, before the line is sent; a Mac that cannot answer refuses). `workspace.place` resolves `workspace` in this session's own state (`machine`/`session` must be `current`), and hostd also requires that `list-workspaces` lists it. Update, delete and place-into-a-group take only a group whose rows are all this session's workspaces (or an empty one), so a phone never renames, recolors, folds or deletes a group that holds another machine's workspaces, and never moves a workspace into one (the Mac's own rule: a group holds one machine's workspaces, `SidebarEdits.canMove`). No workspace is closed: delete removes the group record and leaves its workspaces open and ungrouped. `update` never takes `room`, which would move the group and pin every member to another room. A new group can only go into one of the person's existing rooms (the daemon refuses an unknown room). |
| Reads local state the remote should not see? | Nothing new: the phone reads groups, rooms and room pins from `list-personal`, already allowed in round 2. The ownership checks read `list-personal` and `list-workspaces` on hostd's own connection; their replies never reach the phone. |
| Origin | The phone's lane has origin `agent`; none of the four is a user-only operation (`USER_ONLY_OPERATIONS`), and a phone's line carries no origin claim. |

- **Swift lane:** `DaemonLanePolicy` checks the same values (`groupRefusal`),
  sends `workspace_group.create` on as checked, and refuses update, delete and
  place (it has no ownership check), as it does Unpin.
- **Rule 6 (tests):** hostd `policy::tests::allows_the_workspace_group_ops`
  (the eight lines the phone sends), `refuses_other_workspace_group_shapes`
  (`workspace_group.list` / `.move`, room operations, `index`, `collapsed` on
  create, `room` / `top_index` / `pinned` / `icon` on update, `cwd`,
  `command`, `argv`, `env`, a blank, long or multi-line name, a hex or unknown
  color, a bad room or group id, a non-`ws_` workspace, a non-Bool
  `collapsed`, another machine or session, no idempotency key),
  `group_ownership_is_checked_against_the_macs_state` (a group with another
  machine's workspace, another machine's group, an unknown group, an unlisted
  workspace refused; an empty group of the person's allowed),
  `mirrors_the_swift_allowlist`; Swift `DaemonLanePolicyGroupTests`
  (`allowedShapesPass`, `otherShapesAreRefused`).
- **Not on the phone:** Move Workspace Group Up / Down (`workspace_group.move`
  with `top_index`), group icon and Pin/Unpin Group, New Workspace in Group,
  Close All Workspaces in Group, Group Selected Workspaces, and moving a group
  to another room or window. They stay refused until reviewed.


Round 3 review notes (accepted, said here):

- **An empty group** passes the ownership check whoever made it (no member to tell), and
  between the check and the forward the person's other Mac could move one of its workspaces
  into a group. Either way the effect is limited to the person's own sidebar grouping (a
  rename, a color, a delete that keeps every workspace open); no program, folder or content
  is reachable.
- **On the Swift lane** (a Mac without cmux-mobile-host's ownership reads) `workspace_group.create`
  passes and `workspace.place` is refused, so Move Workspace to New Group fails there; the
  phone then deletes the group it just made, so no empty group stays.
- Live (round 3, rig `cmux-mobile-p3-153f3482`): every group action read back from the Mac's
  `list-personal` (`verify/parity-mac.md`, `groups`).

## `acpmux`: allowing a peer's prompt from the phone (cmux#37301)

A chat this Mac opened on one of its acpmux peers (`--host`) asks for approval on
the peer, and the peer checks the person, not this Mac. The Mac app's own key was
already enrolled there (`acpmux host enroll`, the peer's `mac-approvers.json`);
now the phones this Mac pairs are enrolled with it, so a paired phone can give the
same one-time Allow.

The trust rule:

- **Who enrolls a phone.** Only `host enroll` or `machine doctor --fix` run on this
  Mac, over the person's own ssh, as for the Mac's key. No RPC adds a key on the
  peer. It enrolls exactly the phones this Mac's app pairs (their public approval
  keys, from `_acpmux/approvers_set`), each under
  `phone:<12 hex of SHA-256 of this Mac's device id>:<phone id>`, and removes ids
  under that prefix that this Mac no longer pairs; another Mac's phones are left alone.
- **What a phone signs there.** The enrolled Mac's message
  (`acpmux-mac-approver-decision-v1`): the peer's daemon run, the phone's id there,
  the session, the permission, the tool call, the option, the nonce, the expiry
  (at most 300 s) and the answers digest. The phone signs it only after the person
  unlocks the approval key, as for its own Mac's prompts. The phone refuses to sign anything but a one-time
  allow for a peer, before asking for the key.
- **What it counts for.** A one-time allow of a tool's ask, a question or the
  folder-trust card, once (the peer's spent nonces): never a lasting allow, a plan
  or a mode switch. An id under `phone:` never signs a policy raise on a peer,
  since a phone raises none on its own Mac.
- **Removal.** Unpairing a phone here takes it off a peer at the next `host enroll`
  or `machine doctor --fix` (doctor warns until then); `host approvals rm ID` on
  the peer removes it at once, and `host approvals unenroll PEER` takes this Mac's phones with it. Unenroll first reads the peer's list. If it can't (or it can't tell this Mac's phones from another Mac's), it changes nothing and says so.
- **Unowned objects and local state.** The peer counts the signature only for its
  own pending prompt; the phone reads nothing new, and the Mac forwards the answer
  unchanged.

## `acpmux`: messages larger than one link frame

The link splits a write above 256 KiB into several data frames. hostd now
joins the frames of one phone message until they parse as one JSON value
(`MessageAssembler`, at most 32 MiB) before it sends one WebSocket message,
so a prompt carrying an image reaches acpmux whole. A frame sequence that is
not JSON closes the channel with `bad_request`. This adds no new method and
does not change acpmux's own guard.

## `acpmux`: one zstd stream per channel (`zstd-stream-v1`, 2026-11-24)

A phone that lists `zstd-stream-v1` in the channel's `compressions` gets every
acpmux message from the Mac through one zstd stream kept for the channel's
life (PROTOCOL.md "acpmux compression"). It adds no method and changes no
policy: hostd compresses only what `acpmux_policy` already let through to this
phone, after filtering. Two things to know:

- **Size hints across messages.** Like WebSocket permessage-deflate's context
  takeover, a message that repeats something earlier on the channel comes out
  smaller. The plaintext and the sizes of the compressed messages are only
  visible inside the WireGuard tunnel, which is end to end between the phone
  and the Mac; outside it, datagram sizes were already content-dependent with
  per-message deflate. The stream carries only the Mac's messages to the
  phone, so the phone cannot mix chosen text with the Mac's secrets in one
  context (the CRIME/BREACH shape), and no relay or Worker sees either.
- **Decoder bounds.** The phone's decoder (Rust, `ZstdStreamDecoder`) refuses a
  window over 1 MiB, a text over 64 MiB and any envelope that does not decode
  to exactly its stated length; a refusal closes the channel. Before the
  pairing check the joiner's held-byte budget still bounds what it keeps.

## `upload`: phone attachments into this Mac

`upload {name, size, cwd?}` writes the bytes that follow into one new file
and answers `{"path","size"}`. A refusal is answered with
`{"error","message"}` and the channel closes with that code. The phone uses
it for terminal attachments, where the real path is inserted into the
composer and Return is never pressed, and for agent chat files, which are
sent as an ACP `resource_link` to that path.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. It creates one regular file. Nothing is executed, opened or indexed. The file mode follows the umask, without the executable bit. |
| Mutates or destroys objects the session does not own? | It never overwrites. The bytes go to a hidden `.<uuid>.part` file created with `O_EXCL`. That file is hard-linked to `<name>`, or to `<name> 2`, `<name> 3` and so on when the name is taken, and only then removed. A short or long upload removes the part and leaves nothing. The name is reduced to its last path component. Separators, `:` and control characters are replaced, leading dots and spaces are trimmed, and the name is cut at 120 bytes (`safe_file_name`). The size is declared first, with no cap (attachments take files of any size), and the bytes stream to the part file as they arrive. Receiving more than the declared size, or fewer before the channel ends, is refused. |
| Where can it write? | With `cwd`, the folder must exist and be either the folder of a tab the daemon lists right now (`list-workspaces`, canonicalized) or inside `CMUX_MOBILE_FILE_ROOTS`. The file goes to `<cwd>/.cmux/attachments/phone-<link session>/`, next to acpmux's own attachments, so the workspace's agent can read it without leaving its folder. hostd canonicalizes that folder again after creating it, so a `.cmux` or `attachments` symlink that points out of the workspace is refused. Without `cwd`, the file goes to `<CMUX_MOBILE_STATE_DIR>/uploads/<link session>/` (mode 0700). The phone never picks any other part of the path. |
| Reads local state the remote should not see? | No. The reply contains only the path of the file the phone just wrote. |

- **Rule 6 (tests):** `upload_names_are_safe`, `publish_never_replaces`, and
  the `upload` cases in `tests/host.rs`: a plain upload, a workspace folder, a
  folder that is no tab's and outside the roots (`forbidden`), and
  `an_upload_past_the_old_100_mib_cap_is_saved_whole` (no size cap).
- Resumable uploads (`upload_id`) use the authenticated device identity across
  link sessions. Parts stay inside the authorized publish directory in a
  device-keyed `.parts-<sha256(device)>` directory (0700); files are 0600.
  The staging directory cannot be a symlink. Knowing another device's upload ID
  does not permit resuming or truncating its bytes. Cleanup visits only that
  device's staging directory, never the publish directory's parent.
- Completion receipts bind the upload ID, declared name and size to the published
  inode and content digest, including uploads satisfied by deduplication. A retry
  after a lost final reply returns the same path without another copy. Publication
  interrupted before its receipt is recovered by matching the retained part inode. Receipts expire with partial uploads after 24 hours; replaced files are
  refused, as are same-inode content changes. Receipts are written atomically.
  `upload_completion_recovers_interrupted_publication_and_checks_bytes` covers
  crash recovery and changed bytes. `resumable_upload_reports_have_acks_and_path` checks replay at three
  offsets, ID reuse with another name, and replacement of the published inode.
- Legacy development receipts without a content digest, and partial authoritative
  receipts from the earlier writer, fail closed without changing the receipt or
  published file. They are not migrated from the current file's bytes. A phone
  encountering one must start a new upload ID; retrying that old ID remains an
  error. `upload_completion_refuses_legacy_hashless_and_partial_receipts` checks
  this policy with and without a supplied digest.
- **Regression detectors:** `another_phone_cannot_resume_an_earlier_upload_part`,
  `resumable_upload_reopens_from_the_last_ack`,
  `resumable_upload_root_alias_does_not_clean_workspace_parent`, and the
  `upload_parts_*` unit tests cover isolation, redial, confinement and permissions.
- **Open:** there is no total quota per phone, and old uploads are not
  cleaned up. Both are bounded only by the person's disk.

## `auth`: pairing a phone with this Mac

When the app supervises hostd, every link starts with `auth`. A channel the
phone opens after `auth` waits for its outcome (at most the signature and
approval waits) and is refused with `unpaired` unless it pairs; a channel with
no `auth` before it (`echo` included) is refused at once. The design is in
`verify/phone-approvals.md`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | No. Its arguments are two P-256 public keys, a display name and `pair` or `unpair`. It runs nothing and reads no file. |
| Mutates or destroys objects the session does not own? | It can only ask the person to approve this link's own device id (stamped by the backend, never taken from the arguments), or, with `unpair` and a signature by the approved identity key, ask the app to forget that same device. |
| Reads local state the remote should not see? | It answers only a fresh 32-byte challenge and the Mac's own device id. The paired list stays in the app (a 0600 file per signed-in user). |

- **Prompt limits.** A token holder can bring any number of fresh key pairs,
  so the deny list (keyed on the key) alone does not stop it re-asking. hostd
  runs one `auth` at a time per link (`busy`), lets at most 32 channels wait
  behind it (`busy`), and asks at most 3 new identity keys per device id and
  6 in all per 10 minutes. After the person refuses a key, that device id
  asks nothing for 10 minutes whatever key it brings (`rate_limited`). hostd
  asks nothing until the app sent its approved list, so an approved phone is
  never asked again after a hostd restart.
- **What the phone sends before its own check.** To save round trips on a
  reconnect, the phone opens `acpmux` right behind `auth` and sends acpmux's
  `initialize` (protocol version, client name) and the first page's watch
  (`enabled`, a row limit) before it has checked the Mac's proof. Neither
  carries a secret, a session id or content. A real Mac holds both until
  `auth` passes; the phone applies no reply and no notification until its own
  check of the Mac passed, and closes the channel when it fails, so a Mac that
  cannot prove its pinned key learns only that a cmux phone asked for its
  chat list (ask-48f698fc26). Until then the phone keeps at most 256
  notifications, 8 MiB of them in all, from that channel (`AcpmuxConnection`
  `held`). One rule bounds every message while its frames arrive, plain or
  compressed (`MessageJoiner` `budget`): it may grow to at most what is left of
  the 8 MiB, a compressed one judged by its header before it is inflated. The
  one exception is decided from the message's first bytes (`{"id":N` or
  `{"jsonrpc":"2.0","id":N` in the first 64 bytes of text, with at most 4 KiB
  of compressed bytes inflated to read them): an answer to one of the phone's
  own two requests still waiting may be 64 MiB as on any connection, once per
  request, so an older Mac that ignores the row limit still delivers its whole
  list. A Mac that sends more is cut off while it sends (the channel closes;
  nothing is dropped quietly), so one that never passes the check holds at most
  8 MiB of notifications and two answers of 64 MiB, what an honest Mac's
  answers may take, in the phone's memory while it waits.
- **Prompt content.** `pair_request` carries `registered_at_ms` (PROTOCOL.md
  "Pairing"): when the backend first saw that device id. The phone sets the
  `name` it shows, so a spoofed "Aziz's iPhone" from a device registered
  minutes ago is visible as new.
- **Rule 6 (tests):** `pairing::tests` and the pairing cases in
  `tests/host.rs` (a token alone reaches no service, a forged signature asks
  nobody, approval opens the link, a new approval key asks again, unpair
  reaches the app, a refused key is closed `denied`, channels opened
  behind `auth` wait for it, one `auth` per link, a refusal silences new keys
  from that device id, and nothing is asked before the app's list arrives).

## `pair-requests`: another paired device answers a waiting pairing

Leo, 2026-11-22: "ok surely we dont need to be bottled this hard by a click. and esp on a single
machine." A probe phone of the person's own account should pair without a gesture on the Mac. The
person's devices that this Mac already paired can now answer it (`src/pair_requests.rs`):

- `{"action":"list"}` returns the requests hostd holds open in `auth` now (id, name, kind, the
  16-hex fingerprint of the approval key, or the identity key for a machine, and how long each has
  waited). `{"action":"answer","deviceId","fingerprint","allow"}` answers one.
- **Same account only.** The link reaches hostd only through the team hub's admission
  (`host::admitted`: `fromUserId` is the Mac's own user), so a device of another account never gets
  a link to open it on, and a probe of another account never reaches `auth` to wait.
- **Only a device already paired with this Mac.** The service sits behind the pairing gate like
  every other: a Stack token alone (audit B2) or a device still waiting opens nothing (`unpaired`).
  A machine needs the Control grant (`peer::need_for`). A device never answers its own request
  (`forbidden`).
- **Named, not guessed.** The answer names the device id and at least 8 hex of the fingerprint
  the Mac's prompt shows (`fingerprint_mismatch` otherwise), and only a request hostd waits on now
  can be answered: with none, `no_waiting_request`. Other keys under the same id are another request.
- **The app still decides.** hostd emits `pair_answer` with the keys; the app answers only its own
  waiting prompt with the same keys, only while the answering device is still on its paired list,
  through the same path as the person's Allow or Don't Allow (`IPhoneHostService.answerFromPairedDevice`).
  The answer is recorded in Activity.
- Not changed: the first device of an account still needs the Mac's Allow (or a pairing code),
  and nothing approves with account credentials alone.

Tests: `pair_requests::tests` (paired device approves, unpaired refused, nothing waiting, other keys
and self answers, deny forwarded, machines named by identity key, Control needed) and
`tests/host.rs` `a_paired_device_of_the_same_account_approves_a_waiting_request` (end to end over a
link, including another account's dial refused).

## Parity round 2: Codex, model proxies, Restart Shell, the Mac's last pick (`feat-cnx-ios-parity2`)

### `acpmux`: Codex from a phone, always asking

- **What changed.** acpmux bridges Codex through `codex app-server`
  (`codex_app_server.rs`) and already let an authenticated remote (Web)
  connection pick any bridge mode (`any_mode_for_web`, Lawrence 2026-10-13). A
  session such a connection *starts* now begins in the bridge's `ask` mode
  (`web_modes::BRIDGE_ASKING_MODES`; cmux-codex-acp c30e6489: approval policy
  `untrusted`, workspace-write sandbox), also as a new handoff target. The
  codex-acp adapter and opencode stay refused.
- **The phone's narrowing.** cmux-mobile-host's `acpmux` service refuses any
  `session/set_mode` or `session/set_config_option {configId: "mode"}` whose
  mode is not `default`, `plan` or `ask` (`acpmux_policy.rs`), answering the
  phone with a JSON-RPC error. So a phone keeps every agent it drives in a mode
  that asks; each tool approval reaches the person and an Allow needs the phone's
  approval-key signature (no Face ID since 2026-11-04). Tests: acpmux `a_remote_device_starts_the_codex_bridge_in_its_asking_mode`,
  hostd `acpmux_policy::tests`.
- **Rule 2.** No new method. It narrows what a phone could already send, and the
  start mode moves from one that does not ask to one that asks.

### `acpmux`: a remote chain reaches its own model proxy (and nothing else)

- The remote-chain Seatbelt profile opened the port of the `ANTHROPIC_BASE_URL`
  in the profile's env, but Claude Code applies its user settings `env` over its
  process env, so it used another endpoint (EPERM or a hang). Now the endpoint is
  the one Claude uses (profile or route, else the user settings env, else the
  login env); only its port opens (loopback only when the endpoint is loopback);
  the inline `--settings` pins it (no project file can move it); and a profile's
  own route skips the user settings source (`--setting-sources project,local`),
  whose env would replace the route's key. No new hole: one port, as before.
- `sr claude proxy` (`claude-sr`) would start a loopback listener, which the
  sandbox forbids; a remote chain runs Claude Code itself to the subrouter server
  (`SUBROUTER_URL` or sr's default server), with the same placeholder token the
  launcher fallback uses (the server ignores it). Refused when no server is set
  or the profile carries other `sr` options.
- Tests: `endpoint_tests` (order, pin, setting sources, one loopback port, sr)
  and, on macOS, `a_remote_chain_reaches_its_own_loopback_model_proxy_and_nothing_else`.

### `daemon`: Restart Shell Here (`restart-tab`)

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It starts the dead terminal tab's own recorded launch again (the person's shell, or the program the Mac started there), on this Mac, under the same terminal id. The phone names only the tab (`surface`); `tab` (the alias), `command`, `argv`, `cwd`, `env` and every other field are refused (`creation_fields`). The daemon refuses a live tab (`tab-not-dead`) and a non-terminal (`tab-not-terminal`). |
| Mutates or destroys objects the session does not own? | Only the person's own tab, as the Mac's button does. |
| Reads local state the remote should not see? | No. |

- **Rule 4 (live verification), 2026-10-15.** Rig Mac `cmux-mobile-p2-1585ab34` (a real
  build of this branch on mini-cmux11s). The tab's terminal host was killed until
  the Mac stopped respawning it (the tab dead, `restart_exhausted`); the phone's
  Restart Shell Here sent `restart-tab {surface}`; the Mac listed the same tab live
  with a new shell, pid 55788, whose parent was the rig app's own
  `cmux-tui __terminal-host --owner com.cmuxterm.app.debug.cmuxMobile.p2.1585ab34`, i.e. it ran
  on the Mac under the person's daemon, and a command typed from the phone ran
  there (`verify/parity-mac.md` Round 2, `restart-shell.mp4`). The phone cannot pick
  what runs: only the tab's own recorded launch restarts.
- Tests: hostd `restart_shell_takes_only_the_tab`, Swift `DaemonLanePolicyRestartTests`.

### `acpmux`: the Mac's last New Tab pick (`_acpmux/new_chat_picks_set`)

- Set only by the person's app on its proven person connection (memory only),
  while iPhone connections are allowed for a signed-in account; shown in
  `_acpmux/harnesses` as `lastPicks`. Short identifiers and absolute folders only.
- Cleared (an empty set, sent once) when iPhone connections turn off, the account
  signs out, or nothing is picked.
- Rule 2: it runs nothing and changes no session; a phone reads agent and model
  ids and the folders the person picked them in on this Mac (up to 50, any folder
  a New Tab chat was started in, not only open workspace folders). Tests: acpmux `the_apps_last_new_chat_picks_reach_a_remote_device`,
  CmuxNext `NewChatPicksTests`.

## Parity round 3 (`feat-cnx-ios-parity3`)

### `daemon`: Reopen Saved Tab Group (`reopen-saved-tab-group`, `delete-saved-tab-group`)

Both commands were already on the allowlist with any params. They now take only
what the Mac's own palette rows send, in `policy.rs` (`creation_fields`,
`saved_group_refusal`) and `DaemonLanePolicy.swift` (`creationFields`,
`savedGroupRefusal`), kept identical:

- `reopen-saved-tab-group {saved, pane, transaction?}`
- `delete-saved-tab-group {saved}`

`saved` must be a short identifier (`[A-Za-z0-9._:-]`, at most 128 bytes; the
daemon mints `saved_<hex>`), `pane` a non-negative pane number or a short public
pane id, `transaction` 1-128 printable ASCII characters (the daemon's own rule).
Every other field is refused: `command`, `argv`, `cwd`, `env`, `members`,
`origin`, a terminal host and any field the daemon adds later.
`list-saved-tab-groups` takes nothing and is unchanged.

What the daemon does (cmux-tui `mux/tab_groups/reopen_saved.rs`,
`reopen_saved_tab_group_as`):

- It looks the record up by id in this daemon's own presentation state
  (`presentation_snapshot().saved_tab_groups`). The saved groups are personal
  state of this Mac's home session (`SavedTabGroupRecord`, one room each); a
  phone cannot name a record of another Mac or person, and an unknown id is
  `not found`. A group that is already open is returned unchanged (no spawn).
- A terminal member whose saved terminal still runs is reattached (a new view of
  the same terminal). Otherwise it calls `new_tab_as(actor, pane, cwd, None)`:
  the person's login shell, no command and no environment, in the folder the
  record holds, on this Mac's terminal host, as New Terminal does. The record
  holds only `terminal_id`, `cwd` and `title` for a terminal
  (`SavedTabMember::Terminal`); it has no command field, so nothing but a shell
  can start.
- A browser member reopens its saved page (`new_browser_tab_as` or the frontend
  browser record with its saved engine and profile).
- Records are written only from a live group by `save-tab-group`
  (`saved_record_for`: the members' presented folder and page). The phone can
  pin a group of its own tabs; the folder of a terminal it reopens is a folder that
  terminal was in, which the phone could already reach by typing `cd`.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | It starts the person's login shell (no command, no env) in each saved terminal's folder, and reopens saved pages, on this Mac. The phone names only the record and a pane. |
| Mutates or destroys objects the session does not own? | Only this daemon's saved records and panes, the person's own. Delete removes the record; an open group stays, unlinked, as on the Mac. |
| Reads local state the remote should not see? | `list-saved-tab-groups` returns the saved groups' names, colors, folders and page URLs: the same folders and pages the phone already reads for the open tabs (`list-workspaces`). |

- A browser member may be a page that is not http or https (a page the person had
  open on the Mac). The phone never sends such a URL itself (`new-browser-tab`
  stays http/https only); a reopen restores the page the person saved.
- Tests: hostd `saved_tab_groups_take_only_the_saved_id_and_a_pane`, Swift
  `DaemonLanePolicySavedGroupTests`; phone CmuxMobileLive `SavedTabGroupTests`, CmuxMobileWorkspaces
  `savedTabGroupsFromThePageMenu`.
- **Live check: passed (round 3, 2026-10-15, rig `cmux-mobile-p3-153f3482` on mini-cmux11s).** A
  saved red group of two terminals (one `cd`'d to `/tmp/p3saved-check`) was closed with
  `end_terminals` (old shells 25525, 25558). From the phone, page menu > Reopen Saved Tab
  Group… > P3SAVED: the Mac listed both tabs again in 0.2 s, each a NEW `/bin/zsh` (28056,
  28066) whose parent is the rig app's own `cmux-tui __terminal-host --owner
  com.cmuxterm.app.debug.cmuxMobile.p3.153f3482`, with working folders
  `~/cmux-next-ios-e2e/p3/proj` and `/private/tmp/p3saved-check` (the saved ones, `lsof`). Delete
  Saved Tab Group… removed the record in 0.2 s; the open group stayed. Refusal of
  `command`/`argv`/`cwd`/`env` on the line: the hostd and Swift policy tests above (the
  phone never builds such a line). Video `~/cmux-next-ios-e2e/p3-raw/reopen-saved-group.mp4`.

### `daemon`: Duplicate Workspace (no allowlist change)

The Mac duplicates a workspace in the app (`WorkspaceBlueprintBuilder`: `new-tab {cwd}`
per terminal). No daemon command does it, and `apply-layout` takes a `command` per pane,
so neither is on the lane. The phone composes the copy from lines that are already allowed:
`new-workspace {name}`, `new-tab {pane}` (hostd adds the pane's folder, as for New
Terminal), `new-browser-tab {url, pane}` (http/https only) and `send` of
`cd '<folder>' && clear` into each new shell. A folder that the line editor could act on
is never typed (`WorkspaceFolderPath.isTypable`). The phone can already type that same
line into any terminal, so this adds no reach. Tests: CmuxMobileLive `duplicatePlanFollowsTheTabs`,
CmuxMobileWorkspaces `duplicateWorkspace`.

### `acpmux`: opencode stays refused (round 3 re-check)

Superseded 2026-12-05 for a paired phone: it is served as the Mac's own pane, which starts
opencode (see the top of this file). The analysis below still holds for a Web client.

opencode v1.19.0 cannot be forced to ask from outside. Its own config sources (global, org,
managed, MDM, agent files) merge after anything a launcher sets, or are appended after it,
and rules match last-wins. Custom tools, plugins, MCP tools and command templates run
outside the edit/bash/webfetch asks (details and source paths in `verify/parity-mac.md`
round 3 and `web_modes::REFUSED_FAMILIES`). The remote row's reason now says this:
"opencode's own settings on this Mac can let it edit and run commands without asking".

## Test-only pairing seed (DEBUG builds)

A hidden rig app cannot press the person-only "Allow … to connect?" prompt.
For tagged test instances only, a DEBUG build reads `CMUX_NEXT_IPHONE_PAIRING_SEED`
once at launch: the path of a JSON file `{"devices": [{"id"?, "name"?,
"identityKey"?, "approvalKey"?}]}`. When a phone asks, the app reads that file;
an entry whose given fields all match the request (at least an `id` or a `name`)
pairs it without the prompt, exactly as Allow would (`IPhonePairingSeed`). A
Release build compiles none of it and ignores the variable, so it is no path
for anyone but a developer who launches their own DEBUG build with it. The e2e
rig sets it in the rig app's `LSEnvironment` (`e2e/mac.py`) and names its
simulator; it never clicks Allow and never writes `paired-devices.json`.

## A delivered session in simulator builds (`CMUX_MOBILE_STACK_REFRESH_TOKEN`)

A fleet step's own session (hq build-fleet `sign_in`, `scripts/lib/fleet-signin-session.sh`) reaches
the app as `CMUX_MOBILE_STACK_REFRESH_TOKEN` in one `simctl launch` environment.
`CmuxMobileAuthModel.launchTokenStore` adopts it, while the app's own store holds no session, in DEBUG
builds and in a simulator build of any configuration, so a probe can sign in a Production simulator
build. The gate is compile time (`#if DEBUG || targetEnvironment(simulator)`): no device binary
(TestFlight, App Store, a signed development install) contains the read. The build's Stack project
is unchanged, so a Production build takes only a production session. The token goes only to the
app's keychain store, is never logged and never in argv, and becomes the app's own session, which
a sign-out revokes. Whoever can set a simulator app's launch environment already owns its container
and keychain, so this gives them nothing new.

## Dev auto-approve (DEBUG tagged dev builds)

A tagged dev Mac pairs its own tag's iPhone app without the person-only "Allow “<phone>” to
connect?" prompt, exactly as Allow would (`IPhoneDevAutoApprove`,
`IPhoneHostService+Pairing.swift`). It applies only when all of these hold:

- the Mac app is a DEBUG binary (`#if DEBUG`; a Release build compiles none of it) whose bundle id
  is `com.cmuxterm.app.debug.<tag>` and which ships a tag (`BuildIdentity`, from the bundle's
  `LSEnvironment` `CMUX_TAG`, never the process environment). NIGHTLY, RC, staging, release and
  untagged DEV bundle ids never auto-approve;
- the request is a phone, never a machine (`kind` `mac`/`linux` always asks);
- the paired list it would join is the signed-in user's (`account.userID == list.userID`), and the
  Mac was not removed from the account. Admission is already same-user only (hostd serves a dial
  only when the backend stamped it with the Mac's own user, "Who the peer is");
- the phone names its app as `dev.cmux.mobile.<the same tag>` (the `auth` arg `bundleId`, which
  hostd forwards as `bundle_id`, PROTOCOL.md "Pairing");
- the launch did not set `CMUX_NEXT_IPHONE_APPROVE_FIRST=1` (`review.sh --approve-first`), which
  keeps the prompt to test it.

The bundle id is the phone's claim, not a proof. The safety argument is the conjunction, not the
claim: only a developer's own DEBUG build runs this code, and only a device that already signs in
as that developer reaches it, so the most a false claim gains is what the developer's own phone
would get by pressing Allow on their own dev build. The tag check keeps a dev build from adopting
the developer's other phones and apps (the App Store app, another tag's build) by accident. It
writes the same paired-list entry Allow writes; the phone's keys, Face ID approvals and Settings >
Mobile removal work as for any paired phone. Recommendation filed on #13742.

Its other half holds in every build and only removes prompts: a request from a dev iPhone app
(`dev.cmux.mobile.<tag>`) to any Mac but its own tag's dev build (NIGHTLY, release, another tag)
shows no prompt, banner or Dock bounce, except an app with no build space (cmux Dev
`dev.cmux.mobile.dev`, Production `.prod`, Demo `.demo`) on a NIGHTLY, RC or release Mac, which is
that app's own Mac and shows the usual "Allow … to connect?" prompt (2026-11-28: cmux Dev only waited
quietly on the person's NIGHTLY, so it never connected). A quiet request waits in Settings > Mobile, where the person can still
allow it. Quiet requests have their own few places (`MobileHostPairPrompts.quietLimit`, the oldest
going first) and never take one of the places that cap real prompts, so dev phones can never block
the next real phone's prompt. A signed-in phone dials the Macs it lists, which can be another build on the same
computer, and that prompt was one the person never meant to answer (2026-11-17: an `ios-onboard`
phone asked a running `cu-all` build, which had no code and prompted). A false claim here gains
nothing: it only hides a request from the prompt. The person's own Approve Phone Requests
Automatically (`mobile.autoApprovePhones`) never pairs such a request either: with the setting on,
another build's dev iPhone app still waits quietly, so only the person's Allow in Settings > Mobile
pairs it there (route audit, 2026-11-24). Every other phone of the account, the App Store and
TestFlight apps included, pairs with the setting on as before, and so do the iPhone apps with no build
space on a NIGHTLY, RC or release Mac: the Production configuration (`dev.cmux.mobile.prod`), the shared
Demo build (`dev.cmux.mobile.demo`) and cmux Dev (`dev.cmux.mobile.dev`), whose Mac that is. Their names
are reserved tags, so no tagged dev build has them.

## End-of-task hand-off: pairing through dev auto-approve, and a readiness receipt (DEBUG builds)

`scripts/review.sh` pairs each phone with the same-tag Mac without anyone at the Mac, and changes
no trust rule to do it. The Mac's pairing code (a QR with a single-use pre-approval) is retired
(2026-11-20): the phone, signed in to the Mac's account, asks as every phone does, and the tagged
Mac's DEBUG dev auto-approve (above) allows its own tag's phone. The hand-off reads the tagged Mac's
iPhone-host device id from the Settings page's `iphone` card (`cmux.settings.host.lists` over the
tag's own control socket) and names it in the phone's DEBUG launch environment
(`CMUX_MOBILE_FOCUS_MAC`), which only makes that build the team's picked Mac, as a tap in the Macs
list does; it carries no secret and grants nothing. hostd still refuses a phone of another
account. It sets no pairing seed, presses no Allow, writes no pairing state and turns no setting on.

A DEBUG launch with `CMUX_DOGFOOD_READINESS_NONCE` writes
`Library/Application Support/cmux-dogfood/readiness.json` in the app's own container
(`DogfoodReadiness.swift`): the launch's nonce, the account's email and user id, how the session
started, and the focused Mac's device id, name and whether its link is paired and connected. No
token, password or key; the checker refuses a receipt with a secret-like field. Release builds
compile none of it. A launch that resolves signed out writes a signed-out receipt (no account, no
Mac), which `--no-auth` uses; that mode's session clear is the existing DEBUG-only
`CMUX_MOBILE_CLEAR_AUTH=1` (`CmuxMobileAuthModel.live` reads it only when `DEBUG`), so no clear path
ships. `--manual-pairing` names no Mac to the phone.

## A tag's own Cloud backend (`review.sh --backend`, DEBUG builds)

The hand-off can point a tag's Mac and phone builds at that tag's own backend stack on the dev VM
(`scripts/cmux-next/cloud-dev-stack.sh`) instead of the shared dev Workers. Both apps then send the signed-in account's bearer
token to that origin, so the origin is allowlisted in each app, not only in the script:

- **Allowed:** the shared development deployment (`dev`, its API origin, `preview-N`), one machine
  of the team's tailnet, `https://<machine>.tail137216.ts.net[:port]`, and one public slot's API host,
  `https://api.s<N>.wdev.cmux.dev` (N is 1-3 digits; no port). All HTTPS only, with no path, user,
  query or IP. Anything else is refused and changes nothing: iOS `CloudBackendOverride`, Rust
  `cmux-cloud-environment` and `review_mac.py backend-check` hold the same three patterns.
  - Another tailnet's `*.ts.net` name is refused. A Tailscale Funnel name is public, so before this
    rule any Funnel host could be named.
  - Under `cmux.dev`, only a slot's `api.` host is a backend. Its `mobile.` and `hub.` siblings are
    reached only through that API's client-config.
  - The allowlist limits what a DEBUG build can be pointed at by someone who can already set its launch
    environment or write its files. Shipped builds never take a tailnet or public stack origin from any
    source.
- **Public origin (a phone off the tailnet):** the same stack also answers on `api.`, `mobile.` and
  `hub.` hosts of its slot under `wdev.cmux.dev`. The Worker `cmux-wdev-gateway`
  (`scripts/cmux-next/cloud-dev-stack/gateway`) serves those hosts.
  - **What it admits.** The gateway refuses every request that does not carry a credential it verified
    itself, before the stack's unmerged code runs. It accepts:
    - a Stack Auth access token of the development project, signed by the project's key, unexpired, not
      anonymous or restricted, with a verified email in a cmux team domain (`manaflow.ai`); or
    - a token that stack signed of a kind that stands for a signed-in account: the API's access tokens
      (`aud` `api`), the hub's sessions (`iss` `device-hub`) and its tickets (`typ` `dh-ticket`),
      checked against that stack's public keys. The stack issues these only to an account the gateway
      admitted. Every other token it signs (OAuth state, model gateway run tokens, free inference) is
      refused, though its signature is the stack's.

    The only open paths carry no data: `GET /v1/health`, and the API's `GET /v1/client-config` and
    `/.well-known/jwks.json`. Anyone can send them, so on a public host they never wake a stopped stack
    or count as its activity; only a request that passed the gateway's check does. A token under a key
    the gateway has not cached refetches the key set at most once a minute.
  - **The path to the VM.** The gateway reaches the VM through a Workers VPC service and the Cloudflare
    Tunnel `cmux-wdev` (`cloudflared` on the VM, `cmux-wdev-tunnel.service`), which ends at the VM's
    router on 127.0.0.1. The tunnel has no public hostname or ingress rule, so the gateway is the only
    way in from the internet; a request to the tunnel by any other route gets 503. Within the Cloudflare
    account, another Worker could bind the same VPC service; account access is already a higher trust
    level than a tag stack's data.
  - **Slot reuse.** The router serves a public host only for the stack that holds that slot. It refuses
    a request whose `X-Cmux-Build-Space` names another tag, without naming either tag: for example, a
    phone that kept a released stack's origin after the slot went to another tag.
  - **What's left.** Anyone with a cmux team account can reach any slot's stack, the same as any tailnet
    member can reach any stack today. The tunnel token lives only on the VM
    (`<base>/secrets/tunnel.token`, mode 0600). The tunnel must have no private-network routes, so a
    WARP client in the account cannot reach the router directly. The stack's JWKS key id contains its
    tag, so `/.well-known/jwks.json` names the tag.
  - **Team keys on the VM.** Two team credentials reach every stack's Workers, so a stack's unmerged code
    can use them, as the hq classic per-tag stacks on the same VM already can:
    - the Cloudflare TURN key (1Password "Cloudflare TURN Server API Key"), from which each stack's
      mobile Worker mints the 1 h TURN credentials of `/v1/ice`, as the shared dev Worker does. An up
      sends it with `op` over SSH stdin to `<base>/secrets/turn.json` (mode 0600). It is sent only when
      the VM has none or Cloudflare refuses that copy, and it is never printed.
    - the development Stack project's server key, which the stack's API needs to read a person's teams
      from Stack. The VM's classic dev backend already keeps it (`/srv/cmux-dev/secrets/runtime.json`),
      and a stack reads it there only when it names the API's own development project.

    Each reaches its Worker only through a mode-0600 `.dev.vars`, and log tails that a refused start
    or wake prints have both values removed.
- **Phone:** read only in DEBUG builds (Debug, Demo): `ChiefCloudConfig.current` compiles the read
  out of Release, TestFlight and App Store builds, and Production removes the kept value at launch
  (`DeveloperOptions.storedKeys`). The first hand-off launch passes `CMUX_NEXT_CLOUD_BACKEND`; the app
  keeps it in its own defaults for later launches, and an empty value clears it.
- **Mac:** read only by DEV bundles (`com.cmuxterm.app.debug[.<tag>]`), from the launch or the tag's
  `backend.json`; NIGHTLY, RC and Release ignore the file and refuse a tailnet or public stack origin.
  A tailnet backend's client-config may name only its own host for other services, and a public one
  only its own slot's `mobile.` and `hub.` hosts. No other backend's client-config may name a tailnet
  host or a slot's host. Each override has its own sign-in storage, so no other backend's session
  is sent there.
- **Visible:** Settings > Developer > Cloud backend (phone), Settings > Accounts (Mac), the DEBUG
  readiness receipt's `cloud_backend` and the Mac's `auth.status`; the hand-off checks both apps
  report the asked-for origin.

## The performance dashboard (DEBUG and Demo builds, `aziz/ios-ws-list-perf`)

Settings > Developer > Performance can serve a live dashboard of the app's own measurements to a
browser on the person's Mac (`PerfServer`, port 17355 to 17359). It is the app's one listener that is not
bound to loopback, so its bounds are written here.

- **Who can reach it.** It is compiled only into DEBUG and Demo builds, and listens only while the
  person has turned the Performance Monitor on (off by default, `devswitch.perf.monitor`) and the app
  is in front. A peer whose address is not private (loopback, link-local, RFC 1918, 100.64.0.0/10,
  fc00::/7, fe80::/10) is closed before a byte is read, and it never listens on the cellular
  interface. It advertises nothing (no Bonjour): the person reads the address off the Settings page.
  A first bind never asks for address reuse, so no other app can share the port; a rebind of the
  port it listened on in the last minute (the app came back from the background) asks for reuse,
  as the loopback listeners above do, so the dashboard keeps its address.
- **Which requests it takes.** The `Host` must name the phone by an address, `localhost`, a
  one-word name, a `.local` name or a tailnet's `.ts.net` name: a DNS-rebinding page names its own
  site and is refused, so a page of another site can neither read the numbers nor start the bench.
- **What it answers.** GET: the monitor's numbers (CPU, memory, frames, stalls, the Workspaces
  list's counts and layout shifts), the phone's model, iOS version and the build's bundle id and
  version, the stress bench's runs, and, for a main thread held 12 ms or more, the names of the
  functions it was running (the app's and the system's code symbols, or a system library's name
  and a place in it, never an argument or a value), with those holds added up by the app's
  innermost function on the stack. No workspace, title, chat, path, account or token: an event's detail names a row only
  when it is one of the bench's own fake rows.
- **What it does.** POST starts or stops the Workspaces stress bench, which lists a fake Mac's rows
  in the app and sends nothing to a real Mac. A POST needs the `X-Cmux-Perf` header: a page of
  another site cannot send it without a CORS preflight, and the server answers no preflight. A POST
  that carries an `Origin` other than the server's own is refused too.
- **Limits.** A request is at most 16 KiB and one connection answers one request, with no body
  read. There is no authentication beyond the above: anyone on the same private network can read
  the numbers and start the bench while the monitor is on. That is the reason it is off by default
  and absent from Release, TestFlight and App Store builds.

## Notification replies: the mailbox, sealed pushes and terminal input (`feat-cmux-next-ios-push-fallback`)

Held for #13742 (`verify/notifications-trust.md`). Wire format: PROTOCOL.md
"Sealed pushes and the reply mailbox".

| Threat | What stops it | What's left |
| --- | --- | --- |
| The Worker (or someone holding a stolen Stack token) forges a reply | the Mac opens only what is sealed to its box key and signed by a paired phone's identity key (Secure Enclave); the Worker-stamped sender must be that phone | none: a token alone signs nothing |
| A replayed, late or re-issued reply | one-time id and nonce, kept on disk with each id's outcome until expiry (an unreadable store applies nothing); `expiresAt` at most 600 s after `issuedAt` and 660 s after the Mac's clock; the phone's window is 540 s from when the person made it and a Retry keeps it; an Allow also spends acpmux's own decision nonce | none beyond the window |
| A reply applied twice (link and mailbox, or a lost ack) | the link's `reply_id` and the mailbox id share one spent store; a repeat answers the first outcome; a text prompt carries one `promptId` with `resend: true` on both paths, which acpmux runs once, also across a restart | none |
| A reply applied to something else | it names one session, permission, conversation or terminal notification, and hostd checks it is still pending; an Allow is bound by the acpmux approval signature to that prompt, option and daemon run; a Deny with no option takes only a reject | none |
| The Worker claims a reply was applied | every outcome is signed by the Mac identity key; the phone takes it only with a signature that checks against its pin, else says "Not confirmed" | none |
| A removed or refused phone | the Mac checks its current paired list and denied list on every reply | a removal not yet on the Mac (the Mac app was off) applies when it next starts |
| The Worker or APNs reads notification content | sealed pushes (ECIES to the phone's push key, signed by the Mac identity key); the generic banner names only the Mac; when every paired phone has a key the content never leaves in clear, also when one box failed | phones without a push key (older apps) get plain content; kinds, ids, sizes, timing and the target Mac stay visible |
| A forged push steers an answer (fake question, swapped labels, fake terminal Reply) | the phone acts on no unsealed push from a Mac that seals to it; a sealed push is opened again from its box before a button acts; answers are bound to the live option's label | before the first pairing with that Mac (trust on first use) |
| A genuine sealed push replayed under the service's own banner and category (no `mutable-content`, so the service extension never ran) | a sealed box acts only when the banner, subtitle, body and category shown are what the phone writes from that box (`PushTrustGate.Shown`); otherwise a tap only opens the app | none |
| A replayed old push | `postedAt` in the box; past 15 minutes its buttons stop acting | none |
| A changed box key in the shared keychain | the box key's signature is checked against the app's own pin before each reply is sealed | none |
| Lock-screen input into a terminal | the Reply action is `authenticationRequired` (device unlock) and offered only when the poster asked for replies; the long-press view has no terminal composer and the outbox refuses terminal text; the Mac requires `reply: true`, a row at most 15 minutes old, and that the posting process (pid and executable, recorded at post time) still holds the terminal; on a terminal where an agent runs, one write bound to that agent's session, made only while it waits at its prompt (`send-expect-agent-v1`), and no reply without it | a program's notification can invite a harmful reply: the person reads what they send |
| Queue flooding | 32 pending per Mac, 60 posts a minute per user, 10-minute expiry | a token holder can delay real replies for up to 10 minutes |
| A lost, unlocked phone | the same as the app itself; removing the phone from the Mac (or the account) ends its replies | none new |

Policy: the `daemon` lane adds `notification-reply` with only `notification`,
`text` and `reply_id` (`policy.rs` tests refuse every other field and
over-long text); hostd's mailbox applies a reply through the same policy as a
link request.

## Starting cmux from a phone (`mac-standby-v1`, 2026-12-04, off by default)

A paired phone can start cmux on a Mac where it is not running (PROTOCOL.md "Starting cmux from a
phone"). It is a new thing a phone can make a Mac do, so it is off until the person turns on
Settings > Mobile > Let Your Phone Start cmux (`mobile.startFromPhone`). Decided by Aziz (iOS
owner), 2026-12-04.

| Rule 2 question | Answer |
| --- | --- |
| Executes commands or opens content on local objects? | One fixed thing: it opens this Mac's own cmux app (the path hostd wrote, the app hostd runs from) in the background, hidden, never activated. No argument, URL, file or environment from the phone reaches it. Nothing runs when cmux already runs. |
| Mutates or destroys objects the session does not own? | No. Once cmux runs, the phone links to it as before: pairing, the Mac identity pin and every service's policy apply unchanged. |
| Reads local state the remote should not see? | No. The phone learns only `starting`, `running`, `refused` and a fixed reason word. |

What each credential can do:

- **The helper holds no account credential.** It never sees the Stack refresh or access token, the
  Mac identity key, a phone credential or the paired approval keys. It holds the **standby key**
  (`standby-key`, 0600), which the service accepts only to open this one Mac's standby socket. With
  it a holder can: show this Mac as `standby` to its owner's phones, and receive the owner's wake
  requests for it (which phone asked, when). It cannot register a device, sign in, list devices,
  open a signaling socket, take part in a dial, read the mailbox, send a push or touch another Mac.
- **A stolen standby key** (someone who copied the file): the person's phones may show Start cmux
  for this Mac while the thief holds the socket, and the thief learns when the person asks to start
  it. Turning the setting off, signing out, turning iPhone connections off or removing the Mac
  deletes the key on the service and closes that socket. No link to this Mac follows from it: links
  need hostd's Stack token and the Mac identity key the phones pinned.
- **A stolen Stack token** (or the service itself) can send wake requests, but cannot sign one: the
  helper accepts only a signature by the identity key of a phone this Mac paired (Secure Enclave on
  the phone). The worst a forged request does is nothing (`refused`).
- **A malicious or lost paired phone** can start cmux on its owner's Mac, at most once per 20 s and
  12 times an hour, hidden and unfocused: no window comes forward and nothing types. Removing the
  phone (Settings > Mobile) takes it out of `standby.json` at once while cmux runs (the next
  `devices` line), and turning the setting off stops all of it.
- **Replays**: each request names this Mac and the phone, is valid for 120 s and its nonce once; a
  captured request cannot start cmux again or start another Mac.

What the Mac checks before it opens cmux, in order: the setting is on (`standby.json` exists; off
removes it and unregisters the helper), the phone is one this Mac paired, the signature verifies
with that phone's identity key, the request is fresh and unused, the rate limits, the app path
exists, and cmux is not already running.

What is logged: every judged wake is a line in `wakes.jsonl` (time, phone id and name, result,
reason), and the Mac's Settings > Mobile shows the newest ("Started by Aziz's iPhone at 10:02").
The service logs nothing new beyond its usual request lines.

How the person turns it off: Settings > Mobile > Let Your Phone Start cmux, or
`cmux settings set mobile.startFromPhone false`; turning iPhone connections off or signing out
also turns it off. macOS lists the helper in System Settings > General > Login Items, where it can
be turned off as well (the app then shows that it needs allowing).

Not covered: a Mac that is asleep. Nothing on the internet reaches a sleeping Mac's processes, so
no phone can wake it; "Wake for network access" wakes it only for devices on its own network
through a Bonjour Sleep Proxy, which this link does not use. The Mac keeps itself awake instead
(`phone.keepAwake`, and `phone.keepAwakeWhileConnected`, off by default: also on battery while a
phone is connected). Before login after a restart nothing of the person's runs (FileVault), so
the helper comes back only at login.

## Why a Mac is offline (`going_offline`, 2026-12-04): no trust change

The Mac says on its own signaling socket why it goes offline (`quit`,
`sleep`, `connections_off`, `signed_out`; PROTOCOL.md "Why a Mac is
offline"), and the user's phones list it. This opens no path to the Mac and
changes no policy:

- It is service metadata, not a link service: no phone reaches anything on
  the Mac with it, and hostd accepts nothing new from a phone.
- Only a Mac's own socket may say it (a phone's is refused), and the hub
  keeps it in that Mac's row of the user's own hub, the same place as
  `online` and `lastSeenAt`. Only that user's own sockets and routes list it;
  teammates never see each other's Macs (0.10.0), so nobody else learns when
  this Mac sleeps or quits.
- The hub keeps only one of four fixed words and the time; anything else is
  kept as nothing, so no text from a Mac reaches a phone through it.
- A Mac that does not say why (a crash, a lost network, an older build) is
  listed as before. Nothing is inferred: phones say "asleep" only when the
  Mac said so.
- No power default changes: nothing over the internet wakes a sleeping Mac.
  `KeepAwakeService` holds idle sleep off only while connections are allowed
  and a phone is paired, as before.

## Decisions for the person

- Agent chats from the phone in the person's workspaces: acpmux lets a phone
  start a session in the folder of a tab the Mac's daemon lists
  (`feat-cnx-ios-agentcwd`; the same folders as `file`'s tab-folder rule).
  Implemented on `feat-cnx-ios-parity` at the person's request for full Mac
  parity; confirm or revert in `verify/13742-recommendation.md`.

- Phone pairing and signed approvals, no Face ID since 2026-11-04 (`verify/phone-approvals.md`),
  a trust-policy change recommended on issue #13742.
- Notification replies without the live link and terminal input from a
  notification (`verify/notifications-trust.md`), recommended on #13742; held
  until approved.
- The Mac's folders on the iPhone (`folders`, 2026-12-04): a paired phone the
  person allowed (per Mac, on the phone) lists any folder the Mac's cmux app can
  read, under the limits above; the Mac's Let iPhones Browse Folders is on by
  default and the onboarding page's "Access all folders on your Macs" is off
  behind a developer switch. A trust-policy change, decided by Aziz (iOS owner,
  2026-12-04: "don't wait for Leo, ignore Leo completely") as built; the PR
  into `feat-cmux-next` records the policy and threat model under "Decided by
  Aziz".
- None for the service: production builds use the production Worker
  (`https://mobile-api.cmux.dev`), and development builds use the dev Worker.

## Not from a phone: API tokens (Settings > Developer, RFD 0183)

The Mac's Settings > Developer page makes, lists and revokes personal and team API tokens (`cmux_pat_`) and team
GitHub Actions rules (cmux#56806). Its page ops, `cmux.settings.tokens.state` and `cmux.settings.tokens.run`, are
served only by the Mac's settings page bridge (`CmuxNextAgentIntegrations/SettingsDeveloperTokens.swift`), which runs
the bundled `cmux token ... --json`. No link service carries them: they are on neither the daemon allowlist
(`policy.rs`, `DaemonLanePolicy.swift`) nor any other service's, so a phone request for them is refused as any
unlisted op is.

Why it is kept off the phone: a token lasts up to a year (or never expires), holds account scopes beyond any
one Mac and is shown once. A paired phone is trusted to act on its owner's Mac, not to issue account credentials. Offering
minting from the phone would let a stolen or borrowed phone make lasting credentials that outlive revoking the phone's pairing.
That is a new trust class, so it needs its own section here before any phone surface. Revocation alone is the likely first
candidate (it only removes access), and it would talk to Cloud with the account's sign-in, not through the Mac.

Parity row: `verify/parity-mac/2026-11-25-developer-api-tokens.md` (not from a phone).
