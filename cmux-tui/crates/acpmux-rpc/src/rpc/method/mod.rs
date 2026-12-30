//! JSON-RPC method name constants.

mod ext;
pub use ext::*;

pub const INITIALIZE: &str = "initialize";
pub const AUTHENTICATE: &str = "authenticate";
pub const SESSION_NEW: &str = "session/new";
pub const SESSION_LOAD: &str = "session/load";
pub const SESSION_RESUME: &str = "session/resume";
pub const SESSION_LIST: &str = "session/list";
pub const SESSION_FORK: &str = "session/fork";
pub const SESSION_CLOSE: &str = "session/close";
pub const SESSION_DELETE: &str = "session/delete";
pub const SESSION_PROMPT: &str = "session/prompt";
pub const SESSION_CANCEL: &str = "session/cancel";
/// Each named session's dot glyph, a pure function of its id (`server/requests/signature.rs`):
/// `{sessionIds}` (at most 512) to `{signatures: {<id>: Glyph}}`.
pub const SESSION_SIGNATURE: &str = "session/signature";
/// Dedicated, scoped Cloud trigger chat operations. These never fall
/// through to the ordinary session/new, session/prompt or info paths.
pub const TRIGGER_CHAT_ENSURE: &str = "trigger/chat.ensure";
pub const TRIGGER_CHAT_SEND: &str = "trigger/chat.send";
pub const TRIGGER_CHAT_STATUS: &str = "trigger/chat.status";
pub const SESSION_SET_MODE: &str = "session/set_mode";
pub const SESSION_SET_MODEL: &str = "session/set_model";
pub const SESSION_SET_CONFIG_OPTION: &str = "session/set_config_option";
/// Turn one of a chat's tools on or off (`hub/tools.rs`): `{sessionId,
/// id, enabled}`.
pub const MUX_SET_TOOLS: &str = "_acpmux/set_tools";
/// Replace the folders a chat sees beside its own (`hub/additional_dirs.rs`):
/// `{sessionId, additionalDirectories}`; its agent restarts on them.
pub const MUX_SET_DIRECTORIES: &str = "_acpmux/set_directories";
/// Make a new project folder with an empty git repository for a chat to start in
/// (`server/project_new.rs`): `{name}` -> `{cwd, name, git}`.
pub const MUX_PROJECT_NEW: &str = "_acpmux/project_new";
/// Where a new chat whose Where menu says Auto runs (`server/place.rs`,
/// `placement::repo_manifest`, `cmux_host_budget::place::decide`):
/// `{where?, cwd?, targets: [{place, headroom}]}` -> `{placement, reason, why, targets}`.
pub const MUX_PLACE_CHAT: &str = "_acpmux/place_chat";
/// Merge-back of a fork's work into its parent's checkout (`server/fork_merge.rs`, RFD 0168
/// row 7): `{op: base|pack|apply, sessionId, ...}`.
pub const MUX_FORK_MERGE: &str = "_acpmux/fork_merge";
/// Reconnect one of a Claude Code chat's MCP servers (`hub/tools.rs`):
/// `{sessionId, server}`.
pub const MUX_MCP_RECONNECT: &str = "_acpmux/mcp/reconnect";
pub const SESSION_UPDATE: &str = "session/update";
pub const SESSION_REQUEST_PERMISSION: &str = "session/request_permission";
pub const CANCEL_REQUEST: &str = "$/cancel_request";
/// Which of this connection's requests the daemon still runs, and which it answered lately
/// (`server/in_flight.rs` `states`): `{}` -> `{running: [id], answered: [id]}`. A client's
/// proof, per request, that a slow answer is still being worked on (webviews `direct.ts`
/// `checkRequests`). Answered in order with the connection's requests, never queued for a slot.
pub const MUX_REQUEST_STATE: &str = "_acpmux/request_state";

// acpmux extension namespace. Everything a plain ACP client does not need.
pub const MUX_STATUS: &str = "_acpmux/status";
/// The live perf commentator (`perf_watch.rs`): `{op: on|off|status|read|snapshot|report|
/// budgets}`, and the always-on frame tally (`frame_tally.rs`): `{op: frames|tally}`; local app
/// and unix socket only.
pub const MUX_PERF: &str = "_acpmux/perf";
/// Each caller's requests and bytes over a recent window (`caller_stats.rs`):
/// `{sinceSecs?, top?}`; local app and unix socket only.
pub const MUX_CALLERS: &str = "_acpmux/callers";
/// The felt-latency histograms (`cmux-felt`, the net graph): p50/p90/p99, count and max of what
/// a person feels, over the last minute and since start. No params; numbers and names only;
/// local app and unix socket only.
pub const MUX_FELT_SNAPSHOT: &str = "_acpmux/felt_snapshot";
/// One-request v2 upgrade. The JSON-RPC reply is the last v1 message; the
/// transport hands the same stream to the framed v2 connection afterward.
pub const MUX_V2: &str = "_acpmux/v2";
/// The unix socket's first line that turns the connection into a pipe to a machine's cmux-tui
/// remote daemon over the hub carrier (`cmux_tui_service.rs`); the reply is the last line.
pub const MUX_REMOTE_PIPE: &str = "_acpmux/remote.pipe";
pub const MUX_SESSIONS: &str = "_acpmux/sessions";
/// Every listed chat's `usageStats` by its list id, and nothing else, kept by list position
/// (`hub/usage_answer.rs`): Session Info's Usage.
pub const MUX_USAGE: &str = "_acpmux/usage";
/// The asking-mode table and the remote guard's lists, for the native
/// relay; unix socket only.
pub const MUX_WEB_MODES: &str = "_acpmux/web_modes";
/// A new dashboard token, served at once (`hub/web_token.rs`); unix
/// socket only.
pub const MUX_WEB_TOKEN_ROTATE: &str = "_acpmux/web_token_rotate";
pub const MUX_HARNESSES: &str = "_acpmux/harnesses";
/// Reload catalog configuration without touching existing sessions.
pub const MUX_RELOAD_CONFIG: &str = "_acpmux/reload_config";
pub const MUX_DEFAULTS: &str = "_acpmux/defaults";
/// Client-side only: the reader puts this on the notification stream
/// when the daemon closes the socket, so stream consumers notice.
pub const MUX_DISCONNECTED: &str = "_acpmux/disconnected";
/// `{sessionId, lastSeq, peer?}`: the chat's journal on its machine now ends at `lastSeq`,
/// below records this daemon relayed before (a Cloud machine back from a hard stop lost what
/// it had not synced yet, `store/durability.rs`). A client drops its records above `lastSeq`
/// and reads the chat from there: the new records reuse those seqs (`peer.rs` `replay_chat`).
pub const MUX_REWOUND: &str = "_acpmux/rewound";
/// `{sessionId, harness, agentSessionId}`: an adopting `session/new` wrote the chat's past
/// (`hub/new_request.rs` `AdoptShown`).
pub const MUX_ADOPT_SHOWN: &str = "_acpmux/adopt_shown";
pub const MUX_PRESETS: &str = "_acpmux/presets";
/// Read or update the effective prompt context for a session.
pub const MUX_CONTEXT: &str = "_acpmux/context";
/// Persist a cmux-added context override for the user or current project.
pub const MUX_CONTEXT_OVERRIDE: &str = "_acpmux/context_override";
pub const MUX_ATTACH: &str = "_acpmux/attach";
pub const MUX_VIEW: &str = "_acpmux/view";
pub const MUX_MARK_UNREAD: &str = "_acpmux/markUnread";
/// The person marks a chat read without showing it (`hub/seen.rs`, cmux's `chat.mark_read`).
pub const MUX_MARK_READ: &str = "_acpmux/markRead";
/// The person saw a chat through a log seq (`hub/seen.rs` `read_through`): moves their seen
/// cursor forward only.
pub const MUX_SEEN: &str = "_acpmux/seen";
/// The person pins or unpins a chat (`hub/synced.rs`): one synced `pin/<id>` edit.
pub const MUX_PIN: &str = "_acpmux/pin";
/// A person in an attached chat starts or stops typing (`hub/presence.rs`).
pub const MUX_TYPING: &str = "_acpmux/typing";
/// The owner's Live on or off (`hub/presence.rs`, RFD 0141 phase 1).
pub const MUX_LIVE: &str = "_acpmux/live";
/// Everyone Live on this daemon, as `cmux-presence` records.
pub const MUX_LIVE_LIST: &str = "_acpmux/live_list";
/// Who has a chat open and who types in it, to its attached connections.
pub const MUX_PRESENCE: &str = "_acpmux/presence";
/// The rooms (chats, workspaces) a client shows now; replaces its set (`hub/presence.rs`,
/// RFD 0141 phase 2).
pub const MUX_ROOMS: &str = "_acpmux/rooms";
/// One watched room's snapshot or change, as `cmux-presence` records and deltas.
pub const MUX_ROOM: &str = "_acpmux/room";
/// Whom the caller follows, or nobody; rides its rooms' records (RFD 0141 phase 3).
pub const MUX_FOLLOW: &str = "_acpmux/follow";
/// A client's heartbeat for its person on one device (`hub/here.rs`).
pub const MUX_HERE_BEAT: &str = "_acpmux/here/beat";
/// Every person and agent on this machine now, across devices (`hub/here.rs`).
pub const MUX_HERE: &str = "_acpmux/here";
/// The chat titles, read marks, pins and drafts a replica lacks since its version vector
/// (`hub/synced.rs`).
pub const MUX_SYNC_PULL: &str = "_acpmux/sync/pull";
/// Another replica's title, read-mark, pin and draft edits, merged here (`hub/synced.rs`).
pub const MUX_SYNC_PUSH: &str = "_acpmux/sync/push";
pub const MUX_DETACH: &str = "_acpmux/detach";
pub const MUX_WATCH: &str = "_acpmux/watch";
pub const MUX_RENAME: &str = "_acpmux/rename";
/// `acpmux succeed OLD...`: a session takes over sessions that died or moved; a message to
/// one of them reaches it (`hub/successors.rs`).
pub const MUX_SUCCEED: &str = "_acpmux/succeed";
/// `acpmux role claim|release|ls`: role addresses (`goal:SLUG`, `area:NAME`, `topic:NAME`)
/// a session answers to (`hub/successors.rs`).
pub const MUX_ROLE: &str = "_acpmux/role";
/// `acpmux register NAME`: the session the caller's shell runs in takes a stable name
/// (`hub/register.rs`). Local unix socket only.
pub const MUX_REGISTER: &str = "_acpmux/register";
/// A Claude Code session's own MCP server polls for the deliveries into that session's inbox
/// and writes them itself (`claude_inbox_relay.rs`). Local unix socket only.
pub const MUX_INBOX_RELAY: &str = "_acpmux/inbox_relay";
pub const MUX_KILL: &str = "_acpmux/kill";
/// Hibernate an idle session now: its harness exits, its conversation stays resumable
/// (`hub/pause.rs`): `{sessionId}`.
pub const MUX_PAUSE: &str = "_acpmux/pause";
/// Start a hibernated session's agent now, on its conversation (`hub/pause.rs`):
/// `{sessionId}`.
pub const MUX_WAKE: &str = "_acpmux/wake";
/// Hold or release a chat (`hub/session_hold.rs`).
pub const MUX_SESSION_HOLD: &str = "_acpmux/session_hold";
/// Set or read the fleet hold (`hub/session_hold.rs`).
pub const MUX_FLEET_HOLD: &str = "_acpmux/fleet_hold";
pub const MUX_KEEP: &str = "_acpmux/keep";
pub const MUX_WATCH_TAKE_OVER: &str = "_acpmux/watch_take_over";
/// A chat hands its Claude Code or Codex conversation to a terminal: once idle, its harness
/// stops and it watches its own transcript (`hub/release_to_watch.rs`): `{sessionId}`.
pub const MUX_RELEASE_TO_WATCH: &str = "_acpmux/release_to_watch";
/// Stop one of a session's background subagents (a Claude background
/// agent or workflow): `{sessionId, subagentSessionId}`.
pub const MUX_SUBAGENT_STOP: &str = "_acpmux/subagent_stop";
/// One of a session's subagents' transcripts, a page at a time, from the
/// files Claude Code writes (a workflow agent's, a background agent's):
/// `{sessionId, runId?, agentId, before?, after?, limit?}`
/// (`claude_stdio/agent_transcript.rs`).
pub const MUX_SUBAGENT_TRANSCRIPT: &str = "_acpmux/subagent_transcript";
/// Every running subagent of a session and its latest ended ones, from the hub's subagent
/// tree, whatever a client's page of the chat holds: `{sessionId, ended?}` →
/// `{running, ended, endedOmitted, seen}` (`hub/subagent_list.rs`).
pub const MUX_SUBAGENT_LIST: &str = "_acpmux/subagents";
/// A chat's older turns, read from its Claude Code transcript a page at a time:
/// `{sessionId, before}` → `{events, before, turns, read}`, `before` a `native_history`
/// cursor (`hub/native_history.rs`).
pub const MUX_NATIVE_HISTORY: &str = "_acpmux/native_history";
/// Every Claude workflow of this daemon's chats: `{includeEnded?}` →
/// `{workflows}` (`hub/workflow_index.rs`).
pub const MUX_WORKFLOWS: &str = "_acpmux/workflows";
/// The app pane's reply in place, checked and signed (`server/app_reply.rs`).
pub const MUX_APP_REPLY: &str = "_acpmux/app_reply";
pub const MUX_QUEUE_REMOVE: &str = "_acpmux/queue_remove";
pub const MUX_QUEUE_EDIT: &str = "_acpmux/queue_edit";
/// The owner lets a person's prompt that waits for them run, `{sessionId, promptId}`
/// (`hub/queue_approve.rs`): `{sessionId, promptId, turnId, revision, approved}`.
pub const MUX_QUEUE_APPROVE: &str = "_acpmux/queue_approve";
/// The owner drops a person's prompt that waits for them, `{sessionId, promptId}`: its
/// `session/prompt` answers `queue.declined`. `{sessionId, promptId, declined}`.
pub const MUX_QUEUE_DECLINE: &str = "_acpmux/queue_decline";
/// One queued prompt's whole text and blocks, `{sessionId, promptId}` →
/// `{sessionId, promptId, turnId, text, prompt, fromAgent, fromSessionId, fromHarness}`
/// (`hub/queue_text.rs`); the queue list carries a 200-character preview only.
pub const MUX_QUEUE_TEXT: &str = "_acpmux/queue_text";
/// One page of a chat's transcript rows, folded in the daemon (`rows/`),
/// `{sessionId, afterSeq | beforeSeq, maxBytes, follow}` → `{rows, hasMore, version, count,
/// lastSeq, cut}`. `follow` (on an attached chat) sends the rows' later changes as
/// `_acpmux/rows_patch`.
pub const MUX_ROWS: &str = "_acpmux/rows";
/// The owner reads a queued prompt whole before answering it, `{sessionId, promptId}`
/// (`hub/queue_approve.rs`): `{promptId, turnId, revision, text, prompt, inlineParts, author,
/// provenance, awaitingOwner}`.
pub const MUX_QUEUE_GET: &str = "_acpmux/queue_get";
/// To the agent adapter, `{sessionId}`: stop the agent's current step so it reads the steers
/// that wait for it, and keep the turn (Send now on a steer, `hub/queue_edit.rs`). Answers
/// `{interrupted}`, false when no steer waits; an agent without it answers an error.
pub const MUX_STEP_NOW: &str = "_acpmux/step_now";
/// To the agent adapter, `{sessionId, promptId}`: take back that prompt's steer while the
/// agent has not read it (the X on a waiting steer, `hub/queue_edit.rs` `withdraw`). Answers
/// `{withdrawn}`, false once it was read; an agent without it answers an error.
pub const MUX_STEER_WITHDRAW: &str = "_acpmux/steer_withdraw";
/// An agent message's sender takes it back (`hub/withdraw.rs`).
pub const MUX_PROMPT_WITHDRAW: &str = "_acpmux/prompt_withdraw";
/// `acpmux session inbox NAME --digest`: the agent messages waiting go in as one digest
/// (`hub/inbox_digest.rs`).
pub const MUX_INBOX_DIGEST: &str = "_acpmux/inbox_digest";
/// `acpmux send --no-wait`: queue a prompt for this daemon to deliver (`hub/outbox.rs`).
pub const MUX_SEND_QUEUE: &str = "_acpmux/send_queue";
pub const MUX_SEND_STATUS: &str = "_acpmux/send_status";
/// A peer daemon's one-hop send to a host this daemon peers (`server/send_hop.rs`).
pub const MUX_SEND_HOP: &str = "_acpmux/send_hop";
/// Local socket: enqueue or read a mesh lifecycle control receipt.
pub const MUX_MESH_CONTROL: &str = "_acpmux/mesh_control";
/// Resume agent message pairs the runaway guard paused (`hub/agent_pairs.rs`).
pub const MUX_AGENT_PAIR_RESUME: &str = "_acpmux/agent_pair_resume";
/// The person takes a managed chat over, or hands it back (`hub/agent_hold.rs`).
pub const MUX_AGENT_HOLD: &str = "_acpmux/agent_hold";
/// Retry a chat's failed last turn now (`hub/auto_resume/retry_turn.rs`).
pub const MUX_RETRY: &str = "_acpmux/retry";
/// What this daemon knows of a chat's sign-in (`hub/session_auth.rs`).
pub const MUX_SESSION_AUTH: &str = "_acpmux/session/auth";
pub const MUX_CONTROLS: &str = "_acpmux/controls";
pub const MUX_CONTROL: &str = "_acpmux/control";
pub const MUX_INFO: &str = "_acpmux/info";
/// The safe machine/workspace capability snapshot for the calling agent.
pub const MUX_MACHINE_INFO: &str = "_acpmux/machine_info";
/// Sign a daemon-owned proof for the currently live turn.
pub const MUX_TURN_ATTESTATION: &str = "_acpmux/turn_attestation";
/// Metadata-only paths for a session's config and state files; local Unix socket only.
pub const MUX_SESSION_FILES: &str = "_acpmux/session_files";
pub const MUX_EVENTS: &str = "_acpmux/events";
/// A chat's newest agent replies, from its O(1) slot (`hub/reply_slot.rs`).
pub const MUX_LAST_REPLIES: &str = "_acpmux/last_replies";
/// One GitHub action for an agent on a machine the person added, run by the Mac that lends it
/// its `gh` login; never a credential (`github_broker.rs`).
pub const MUX_GITHUB_ACTION: &str = "_acpmux/github_action";
/// The app lends this daemon its cmux sign-in for GitHub App tokens, or takes it back
/// (`github_app_token.rs`); the unix socket only.
pub const MUX_GITHUB_APP_LEASE: &str = "_acpmux/github_app_lease";
/// The app's own GitHub calls (its PR page, checks, merge, re-run, chip, Create PR), with a
/// minted App token or the person's `gh` (`github_rest_op.rs`); the person over the unix
/// socket only.
pub const MUX_GITHUB_REST: &str = "_acpmux/github_rest";
/// Durable inter-session mailbox: send, page/wait, and recipient-only ack.
pub const MUX_MAIL_SEND: &str = "_acpmux/mail/send";
pub const MUX_MAIL_READ: &str = "_acpmux/mail/read";
pub const MUX_MAIL_WAIT: &str = "_acpmux/mail/wait";
pub const MUX_MAIL_ACK: &str = "_acpmux/mail/ack";
/// Team-scoped relay messaging (on wherever a hub is configured): send and inspect durable inbox entries.
pub const MUX_TEAM_SEND: &str = "_acpmux/team/send";
pub const MUX_TEAM_INBOX: &str = "_acpmux/team/inbox";
pub const MUX_TEAM_READ: &str = "_acpmux/team/read";
pub const MUX_TEAM_ACK: &str = "_acpmux/team/ack";
/// Open, list and close a listen on another member's agent address, and read what it receives.
pub const MUX_TEAM_LISTEN: &str = "_acpmux/team/listen";
/// RFD 0170 phase 1 views of the team directory (`server/team_directory.rs`): the navigator,
/// the recipient picker and a session's Session Info, each for the calling principal.
pub const MUX_TEAM_NAVIGATOR: &str = "_acpmux/team/navigator";
pub const MUX_TEAM_PICK: &str = "_acpmux/team/pick";
pub const MUX_TEAM_SESSION_INFO: &str = "_acpmux/team/session_info";
/// RFD 0170 phase 4 (`server/team_settings.rs`): the calling principal's customization page,
/// a person's write of their own or (as an admin) the team's choices, and `Open in cmux`.
pub const MUX_TEAM_CUSTOMIZATION: &str = "_acpmux/team/customization";
pub const MUX_TEAM_CUSTOMIZE: &str = "_acpmux/team/customize";
pub const MUX_TEAM_HANDOFF: &str = "_acpmux/team/handoff";
/// An image a session's prompt sent, by its id (`hub/prompt_images.rs`).
pub const MUX_ATTACHMENT: &str = "_acpmux/attachment";
/// A turn's before and after picture of the chat's page (`hub/turn_shots.rs`).
pub const MUX_TURN_SHOTS: &str = "_acpmux/turn_shots";
/// A turn's frames of the chat's page as it formed, the newest since a seq, or a look now
/// (`hub/turn_frames.rs`).
pub const MUX_TURN_FRAMES: &str = "_acpmux/turn_frames";
/// A wrap-up card's Try it on, Keep or Revert: `cmux customize` run from a typed, allowlisted
/// request (`customize_run.rs`).
pub const MUX_CUSTOMIZE_RUN: &str = "_acpmux/customize_run";
pub const MUX_PERMISSION_RESPOND: &str = "_acpmux/permission_respond";
/// The signed app gives this launch's person key (`hub/person.rs`).
pub const MUX_PERSON_ENROLL: &str = "_acpmux/person_enroll";
/// One Computer Use call on another of the person's machines, over the
/// peer link (`server/computer_use_relay.rs`).
pub const MUX_COMPUTER_USE_CALL: &str = "_acpmux/computer_use_call";
/// The person's other machines and whether Computer Use is on there (local only).
pub const MUX_COMPUTER_USE_MACHINES: &str = "_acpmux/computer_use_machines";
/// Whether Computer Use is on here (asked by a peer for its machine list).
pub const MUX_COMPUTER_USE_STATE: &str = "_acpmux/computer_use_state";
/// One file or command action on another of the person's machines, from this machine's
/// own socket only (`server/machine_files_relay.rs`).
pub const MUX_MACHINE_FILES_CALL: &str = "_acpmux/machine_files_call";
/// The TCP ports listening on another of the person's machines, from this machine's own
/// socket only (`server/machine_ports_relay.rs`).
pub const MUX_MACHINE_PORTS_CALL: &str = "_acpmux/machine_ports_call";
/// A scoped key minted by another of the person's machines, which keeps the provider's
/// bootstrap token (`server/keys_relay.rs`).
pub const MUX_KEYS_MINT: &str = "_acpmux/keys_mint";
/// The person proof for this connection's challenge (`hub/person.rs`).
pub const MUX_PERSON_PROVE: &str = "_acpmux/person_prove";
pub const MUX_PERSON_HOLDS: &str = "_acpmux/person_holds";
/// Explicit person-only controls for the daemon-owned embedded tailnet.
pub const MUX_TAILNET_START: &str = "_acpmux/tailnet/start";
pub const MUX_TAILNET_LOGIN: &str = "_acpmux/tailnet/login";
pub const MUX_TAILNET_STATE: &str = "_acpmux/tailnet/state";
pub const MUX_TAILNET_LOGOUT: &str = "_acpmux/tailnet/logout";
/// One placement update (`cmux_tailnet_front::PlacementMessage`: set, moved, removed) for
/// the stable tailnet node's front; answers a `PlacementReply`. Local clients only.
pub const MUX_TAILNET_PLACEMENT: &str = "_acpmux/tailnet/placement";
/// Join the embedded node to the person's own tailnet with a one-time key
/// (`tailnet/embedded_join.rs`, `JoinParams` v1).
pub const MUX_TAILNET_JOIN: &str = "_acpmux/tailnet/join";
/// The person's phones that may sign an allow (`hub/approvers.rs`).
pub const MUX_APPROVERS_SET: &str = "_acpmux/approvers_set";
/// The person's app: the folders of the workspaces its daemon lists now,
/// which a remote (Web) connection may also start sessions in.
pub const MUX_WORKSPACE_ROOTS_SET: &str = "_acpmux/workspace_roots_set";
/// The person's app: the cmux-tui daemon socket and agent tab host whose workspaces a
/// browser's NEXT sidebar groups its chats by (`server/browser_workspaces.rs`).
pub const MUX_BROWSER_WORKSPACE_SOURCE_SET: &str = "_acpmux/browser_workspace_source_set";
/// A browser that presented its enrolled device: the app's workspaces and their chats
/// (`server/browser_workspaces.rs`).
pub const MUX_BROWSER_WORKSPACES: &str = "_acpmux/browser_workspaces";
/// The person's app: the agent and model its New Tab page picked last,
/// anywhere and per folder (`newTab.lastPicks`), which `_acpmux/harnesses`
/// shows a remote device so its New Agent Chat starts where the app's does.
pub const MUX_NEW_CHAT_PICKS_SET: &str = "_acpmux/new_chat_picks_set";
pub const MUX_APPROVERS: &str = "_acpmux/approvers";
/// The person's app: this machine's own approver key, which `host enroll`
/// enrolls on a peer (`hub/mac_approvers.rs`).
pub const MUX_MAC_APPROVER_SET: &str = "_acpmux/mac_approver_set";
/// The Macs enrolled here and this machine's own key; `reload` reads the file again.
pub const MUX_MAC_APPROVERS: &str = "_acpmux/mac_approvers";
pub const MUX_PERMISSION_GROUPS: &str = "_acpmux/permission_groups";
pub const MUX_PERMISSION_GROUP_RESPOND: &str = "_acpmux/permission_group_respond";
pub const MUX_PERMISSION_CHAT_REVOKE: &str = "_acpmux/permission_chat_revoke";
pub const MUX_SET_POLICY: &str = "_acpmux/set_policy";
pub const MUX_SET_RULES: &str = "_acpmux/set_rules";
/// A session's turn cap (`hub/turn_cap.rs`): `{sessionId, turnCapMs?}`, a number sets it
/// (0 turns it off), null clears it, absent reads it.
pub const MUX_SET_TURN_CAP: &str = "_acpmux/set_turn_cap";
pub const AGENT_SESSION_TURN_PREPARE: &str = "agent-session-turn-prepare";
pub const AGENT_SESSION_TURN_ABANDON: &str = "agent-session-turn-abandon";
/// A chat's inbox threads (`hub/inbox.rs`): `{sessionId}`.
pub const MUX_INBOX_THREADS: &str = "_acpmux/inbox_threads";
/// One inbox thread's messages: `{sessionId, threadId, markRead?}`.
pub const MUX_INBOX_THREAD: &str = "_acpmux/inbox_thread";
/// An answer in an inbox thread, to its sender's inbox: `{sessionId, threadId, text}`.
pub const MUX_INBOX_REPLY: &str = "_acpmux/inbox_reply";
/// Bind a surge thread to its resolved recipient session: `{sessionId, threadId}`.
pub const MUX_INBOX_SUBSCRIPTION_SET: &str = "_acpmux/inbox_subscription_set";
/// Remove a surge thread binding: `{sessionId, threadId}`.
pub const MUX_INBOX_SUBSCRIPTION_REMOVE: &str = "_acpmux/inbox_subscription_remove";
/// List active surge thread bindings: `{sessionId}`.
pub const MUX_INBOX_SUBSCRIPTIONS: &str = "_acpmux/inbox_subscriptions";
pub const MUX_TAG: &str = "_acpmux/tag";
/// Ends a session's link to the session that started it (`acpmux session detach`,
/// `hub/lane_reports.rs`): `{sessionId}` -> `{sessionId, detached}`. Its turns no longer go
/// to that session's chat, and its tag `lane.reportsTo` is removed.
pub const MUX_DETACH_PARENT: &str = "_acpmux/detach_parent";
/// The chat menu's Archive (`archived: true`) or Unarchive of one session:
/// the `archived` tag, valued with when (milliseconds), set or removed.
pub const MUX_ARCHIVE: &str = "_acpmux/archive";
/// A deleted chat back inside its grace (`hub/soft_delete.rs`): `{sessionId}` (its id, or
/// its name) -> its summary with `undeleted: true`.
pub const MUX_UNDELETE: &str = "_acpmux/undelete";
/// The deleted chats inside their grace (`hub/soft_delete.rs`): `{}` -> `{sessions:
/// [{sessionId, name, title, deletedAt, restorableUntil}]}`.
pub const MUX_DELETED: &str = "_acpmux/deleted";
/// New side chat: tags the fork `sessionId` as a side chat of `chat` (the
/// `side` tag, valued with that session), which keeps it off the lists.
pub const MUX_SIDE: &str = "_acpmux/side";
pub const MUX_WAIT: &str = "_acpmux/wait";
pub const MUX_WATCH_ADD: &str = "_acpmux/watch_add";
pub const MUX_WATCH_LS: &str = "_acpmux/watch_ls";
pub const MUX_WATCH_RM: &str = "_acpmux/watch_rm";
/// Start the agent children for the most recent project sessions.
pub const MUX_WARM: &str = "_acpmux/warm";
/// The harness the pane is about to switch to: a hidden session for it
/// starts (debounced), so the switch takes a ready session.
pub const MUX_PREWARM: &str = "_acpmux/prewarm";
/// The permission mode a plain new chat on a harness would start in
/// (`hub/start_mode.rs`), for the pane's pending chat. Read only.
pub const MUX_START_MODE: &str = "_acpmux/start_mode";
/// The model picker's next pick for one change (`pick_rule.rs`, `hub/pick_view.rs`): `{current,
/// change, offers}` -> `{pick, code?, reason?}`.
pub const MUX_PICK_NEXT: &str = "_acpmux/pick/next";
pub const MUX_HISTORY: &str = "_acpmux/history";
/// A session's last replies, built where its log is (`server/requests/last.rs`): one
/// answer for `acpmux last`, never a page of its turn per round trip.
pub const MUX_LAST: &str = "_acpmux/last";
/// One session's messages holding every word of a query, newest first (`session_search.rs`).
pub const MUX_SESSION_SEARCH: &str = "_acpmux/session_search";
/// CPU time and memory of one chat's agent process tree, read on request
/// (`server/requests/session_resources.rs`): the app's hover cards' Memory.
pub const MUX_SESSION_RESOURCES: &str = "_acpmux/session_resources";
/// Read-only pages and find for a terminal pane's exact provider session.
pub const MUX_CHAT_TRANSCRIPT_PAGE: &str = "_acpmux/chat_transcript_page";
pub const MUX_CHAT_TRANSCRIPT_FIND: &str = "_acpmux/chat_transcript_find";
/// Personal stats over every session log (`stats.rs`); the local unix
/// socket only (the app reaches it there), never a WebSocket origin.
pub const MUX_STATS: &str = "_acpmux/stats";
/// The harness-magic scorecard over every session log (`scorecard.rs`): tokens and leo-units
/// per settled pull request, steering rate, time to the first useful result, by feature;
/// the local unix socket only, like `MUX_STATS`.
pub const MUX_SCORECARD: &str = "_acpmux/scorecard";
/// Replays recorded session logs against RFD 0161's cache-prefix invariants with no model
/// call (`scorecard_replay.rs`); local only, like `MUX_SCORECARD`.
pub const MUX_SCORECARD_REPLAY: &str = "_acpmux/scorecard_replay";
/// What turns cost, per session, workspace, repository, pull request, day, person, vendor,
/// model and account (`hub/ledger`); the local unix socket and the local app only.
pub const MUX_LEDGER: &str = "_acpmux/ledger";
/// The team's agent spend from cmux-platform's `GET /v1/usage/audit`, read with this daemon's
/// cmux sign-in (`server/chats/team_audit.rs`); the local unix socket and the local app only.
pub const MUX_TEAM_AUDIT: &str = "_acpmux/team_audit";
/// Stop and delete every chat of one cmux workspace, an incognito one when its window
/// closes (`server/chats/workspace_purge.rs`); the local unix socket only.
pub const MUX_WORKSPACE_PURGE: &str = "_acpmux/workspace_purge";
/// Every ask waiting on the person and the pull requests without a review verdict, here and
/// on each peer (`hub/review_queue.rs`); the local socket and the app, a peer its own only.
pub const MUX_REVIEW_QUEUE: &str = "_acpmux/review_queue";
/// A paused machine's file tree and search from its replica and journal, with no wake
/// (`server/paused_files.rs`, RFD 0144); the person only.
pub const MUX_PAUSED_FILES: &str = "_acpmux/paused_files";
/// A review verdict on a session's pull request, written to the audit trail
/// (`hub/audit_entries.rs`); the person's local socket or app only.
pub const MUX_REVIEW_VERDICT: &str = "_acpmux/review_verdict";
/// The approvals audit trail (`hub/audit_log.rs`); the local socket and the app only.
pub const MUX_AUDIT: &str = "_acpmux/audit";
/// Read or replace the unsent composer text for one session.
pub const MUX_DRAFT_GET: &str = "_acpmux/draft_get";
pub const MUX_DRAFT_SET: &str = "_acpmux/draft_set";
pub const MUX_COMPOSER_SET: &str = "_acpmux/composer_set";
pub const MUX_COMPOSERS: &str = "_acpmux/composers";
pub const MUX_BOOKMARK_GET: &str = "_acpmux/bookmark_get";
pub const MUX_BOOKMARK_SET: &str = "_acpmux/bookmark_set";
/// The person's saved prompts: list them (with the read-only ones the settings file names),
/// save one, or delete one (`prompts.rs`).
pub const MUX_PROMPTS_LIST: &str = "_acpmux/prompts_list";
pub const MUX_PROMPTS_SAVE: &str = "_acpmux/prompts_save";
pub const MUX_PROMPTS_DELETE: &str = "_acpmux/prompts_delete";
/// The composer's stashed drafts, a short stack per chat (`stash.rs`): list a chat's, push one,
/// read one whole, and drop one once the composer holds it again.
pub const MUX_STASH_LIST: &str = "_acpmux/stash_list";
pub const MUX_STASH_PUSH: &str = "_acpmux/stash_push";
pub const MUX_STASH_GET: &str = "_acpmux/stash_get";
pub const MUX_STASH_DROP: &str = "_acpmux/stash_drop";
pub const MUX_STASH_MOVE: &str = "_acpmux/stash_move";
/// The person's Accept or Dismiss on a chat's memory offer (`server/memory_inbox.rs`).
pub const MUX_MEMORY_RESOLVE: &str = "_acpmux/memory_resolve";
/// Session Info's carried agent memory: the head's files and the proposals waiting (`agent_home.rs`).
pub const MUX_AGENT_HOME: &str = "_acpmux/agent_home";
/// The person's Accept or Drop of carried-memory proposals, one or a batch.
pub const MUX_AGENT_HOME_RESOLVE: &str = "_acpmux/agent_home_resolve";
/// Person-facing PR chip reads, scoped to the session's checked-out branch.
pub const MUX_PULL_REQUEST_ACTION: &str = "_acpmux/pull_request_action";
pub const MUX_ASK: &str = "_acpmux/ask";
/// A side session about a chat (`/btw`, `hub/btw.rs`): read-only, on a
/// cheap model, sent the question; answers with its session id at once.
pub const MUX_BTW: &str = "_acpmux/btw";
pub const MUX_SCHEMA: &str = "_acpmux/schema";
/// The protocol IR this daemon was built with (`protocol::ir()`).
pub const MUX_PROTOCOL: &str = "_acpmux/protocol";
pub const MUX_EXPORT: &str = "_acpmux/export";
pub const MUX_IMPORT: &str = "_acpmux/import";
/// A file the person dropped into a chat, saved on the machine that runs it
/// (`hub/file_uploads.rs`).
pub const MUX_FILE_PUT: &str = "_acpmux/file_put";
pub const MUX_FILE_PUT_BEGIN: &str = "_acpmux/file_put_begin";
pub const MUX_FILE_PUT_CHUNK: &str = "_acpmux/file_put_chunk";
pub const MUX_FILE_PUT_FINISH: &str = "_acpmux/file_put_finish";
pub const MUX_FILE_PUT_CANCEL: &str = "_acpmux/file_put_cancel";
pub const MUX_FILE_PUT_STATUS: &str = "_acpmux/file_put_status";
/// `{sessionId, keep}`: keep a chat's uploads past the age cap while it is pinned or starred,
/// or stop keeping them (`hub/file_uploads/store.rs`).
pub const MUX_UPLOADS_KEEP: &str = "_acpmux/uploads_keep";
/// A binary data frame's method (`server/upload_frames.rs`); never a text request.
pub const MUX_FILE_PUT_DATA: &str = "_acpmux/file_put_data";
pub const MUX_DISPATCH: &str = "_acpmux/dispatch";
pub const MUX_STEER: &str = "_acpmux/steer";
pub const MUX_BRIEFS: &str = "_acpmux/briefs";
pub const MUX_REPORT: &str = "_acpmux/report";
/// A brief for a session already on this daemon, and a session's tasks (`hub/tasks.rs`).
pub const MUX_TASK_NEW: &str = "_acpmux/task_new";
pub const MUX_TASKS: &str = "_acpmux/tasks";
/// The session an agent link, id or name names, here or on a peer (`hub/locate.rs`).
pub const MUX_RESOLVE: &str = "_acpmux/resolve";
/// The other sessions, here and on peers, that work on the files, topic, branch or folder
/// a query names (`hub/touched.rs`, `touched_files.rs`).
pub const MUX_WHO_ELSE: &str = "_acpmux/who_else";
pub const MUX_WORKSPACE_ROSTER: &str = "_acpmux/workspace_roster";
/// A send noted: the daemon answers when one caller sent the same prompt to many sessions
/// within a minute (`send_fanout.rs`). It refuses nothing.
pub const MUX_SEND_FANOUT: &str = "_acpmux/send_fanout";
/// A chat's image or video, read on the machine that runs it (`hub/media_read.rs`).
pub const MUX_MEDIA_OPEN: &str = "_acpmux/media_open";
pub const MUX_MEDIA_RANGE: &str = "_acpmux/media_range";
pub const MUX_SHUTDOWN: &str = "_acpmux/shutdown";
/// Hold this daemon's systemd watchdog until the machine resumes: the platform asks it just
/// before it pauses the VM (`daemon/watchdog.rs`). This machine's own clients only.
pub const MUX_WATCHDOG_HOLD: &str = "_acpmux/watchdog_hold";
