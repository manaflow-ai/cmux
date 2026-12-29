//! Additional `_acpmux/*` JSON-RPC method name constants.

/// A `dhat-heap` build writes its heap profile now and answers its bytes (`heap_profile.rs`;
/// `available: false` in every other build). With `sample` in the params, any build starts,
/// stops or reports its sampled profile by allocation site (`heap_sample.rs`,
/// `acpmux daemon heap-dump`). This machine's own clients only.
pub const MUX_HEAP_PROFILE: &str = "_acpmux/heap_profile";
/// Fork a session through its latest completed turn (`server/fork_through.rs`).
pub const ACP_SESSION_FORK: &str = "acp.session.fork";
/// Folder trust (`crate::trust`): the agents' levels for a folder and
/// acpmux's own decision; `set` records the decision, never the agents' files.
pub const ACP_TRUST_GET: &str = "acp.trust.get";
pub const ACP_TRUST_SET: &str = "acp.trust.set";
/// A folder harness profile's "Enable harness" prompt (no `sha256`), or
/// the user's confirmation of exactly the bytes it showed (`sha256`).
/// The unix socket and the local app only (BRING-YOUR-OWN-HARNESS H4).
pub const MUX_HARNESS_ENABLE: &str = "_acpmux/harness_enable";
/// Forgets a folder harness profile's confirmations (`cmux harness
/// disable`): the undo of `_acpmux/harness_enable`, from the same callers.
pub const MUX_HARNESS_DISABLE: &str = "_acpmux/harness_disable";
// Your own harness from the app, the CLI and MCP (BRING-YOUR-OWN-HARNESS
// H2; harness_admin.rs). add and doctor: the unix socket only; remove,
// restore and registry: also the local app. Never Web or peer.
pub const MUX_HARNESS_ADD: &str = "_acpmux/harness/add";
pub const MUX_HARNESS_REMOVE: &str = "_acpmux/harness/remove";
pub const MUX_HARNESS_RESTORE: &str = "_acpmux/harness/restore";
pub const MUX_HARNESS_DOCTOR: &str = "_acpmux/harness/doctor";
/// Store a harness env key's secret in the system secret store and point
/// the profile at it (`{id, key, value}`; the value is never echoed).
/// The unix socket only.
pub const MUX_HARNESS_SECRET_SET: &str = "_acpmux/harness/secret/set";
/// Set the icon of a profile in the user's harness folder (`{id, icon}`,
/// `{id, data, ext}` for image bytes, or `{id, clear: true}`); the unix
/// socket and the local app (Settings), never Web or peer.
pub const MUX_HARNESS_ICON: &str = "_acpmux/harness/icon";
/// The ACP Registry's agents and how each can start here.
pub const MUX_REGISTRY: &str = "_acpmux/registry";
/// Agent CLI health (hq #1875; `hub/health_view.rs`): the unix socket
/// and the local app.
pub const MUX_HARNESS_HEALTH: &str = "_acpmux/harness/health";
/// An agent CLI's own sign-in on this machine (`agent_login.rs`): the
/// unix socket, the local app and the owner's own peer daemon.
pub const MUX_AGENT_LOGIN_START: &str = "_acpmux/agent_login/start";
pub const MUX_AGENT_LOGIN_FINISH: &str = "_acpmux/agent_login/finish";
pub const MUX_AGENT_LOGIN_RECOVER_START: &str = "_acpmux/agent_login/recover_start";
pub const MUX_AGENT_LOGIN_RECOVER_FINISH: &str = "_acpmux/agent_login/recover_finish";
pub const MUX_AGENT_LOGIN_CANCEL: &str = "_acpmux/agent_login/cancel";
pub const MUX_AGENT_LOGIN_STATUS: &str = "_acpmux/agent_login/status";
pub const MUX_AGENT_LOGIN_LOGOUT: &str = "_acpmux/agent_login/logout";
pub const MUX_AGENT_LOGIN_API_KEY: &str = "_acpmux/agent_login/api_key";
/// Local socket only: bounded, cached inventory snapshots; no health control.
pub const MUX_HARNESS_INVENTORY_WATCH: &str = "_acpmux/harness/inventory/watch";
/// Local socket only: refresh registries for cached installs, never run CLIs or updates.
pub const MUX_HARNESS_INVENTORY_REFRESH: &str = "_acpmux/harness/inventory/refresh";
pub const MUX_HARNESS_UPDATE_PLAN: &str = "_acpmux/harness/update/plan";
pub const MUX_HARNESS_UPDATE_PREPARE: &str = "_acpmux/harness/update/prepare";
/// A complete partial-cache replacement on an explicitly subscribed local connection.
pub const MUX_HARNESS_INVENTORY: &str = "_acpmux/harness_inventory";
/// One cheap completion through the user's own harness login, for
/// naming chats and workspaces (hq#1957, `crate::complete`): no chat
/// session, tools, MCP, hooks or session file. The unix socket only.
pub const MUX_COMPLETE: &str = "_acpmux/complete";
/// One plain sentence for one diff hunk (`crate::hunk_summary`), kept by the hunk's content
/// hash; a `_acpmux/complete` run on a miss. The unix socket only.
pub const MUX_HUNK_SUMMARY: &str = "_acpmux/hunk_summary";
/// Update Everything (cx-1mbnu; `hub/health_view.rs`): run now the
/// no-sudo updater of the named outdated harnesses. The unix socket only.
pub const MUX_HARNESS_UPDATE: &str = "_acpmux/harness/update";
/// Update Everything: restart the live sessions' harness processes on
/// the installed version and resume them (`hub/route_switch.rs`). The
/// unix socket only.
pub const MUX_SESSIONS_RESTART_HARNESS: &str = "_acpmux/sessions/restart_harness";
// Routes: how a harness reaches its model provider (ROUTES R1-R3;
// server/routes.rs). add, edit, remove, restore: the unix socket only;
// the rest also the local app. Never Web or peer.
pub const MUX_ROUTE_LIST: &str = "_acpmux/route/list";
pub const MUX_ROUTE_SHOW: &str = "_acpmux/route/show";
pub const MUX_ROUTE_ADD: &str = "_acpmux/route/add";
pub const MUX_ROUTE_EDIT: &str = "_acpmux/route/edit";
pub const MUX_ROUTE_REMOVE: &str = "_acpmux/route/remove";
pub const MUX_ROUTE_RESTORE: &str = "_acpmux/route/restore";
pub const MUX_ROUTE_TEST: &str = "_acpmux/route/test";
pub const MUX_ROUTE_DEFAULT_SET: &str = "_acpmux/route/default.set";
pub const MUX_CHAT_ROUTE_SET: &str = "_acpmux/chat/route.set";
// Accounts: the subscription logins and whether routing may move a chat
// onto each (server/accounts.rs). list: also the local app; set: the
// unix socket only. Never Web or peer.
pub const MUX_ACCOUNTS: &str = "_acpmux/accounts";
pub const MUX_ACCOUNT_SET: &str = "_acpmux/account/set";
pub const MUX_ACCOUNT_USAGE: &str = "_acpmux/account/usage";
// Signing an account in, adding one, switching and removing, for Codex, Claude and GitHub
// (server/account_sign_in.rs): the unix socket and the local app. Never Web or peer.
pub const MUX_ACCOUNT_SIGN_IN: &str = "_acpmux/account/sign_in";
pub const MUX_ACCOUNT_SIGN_IN_FINISH: &str = "_acpmux/account/sign_in.finish";
pub const MUX_ACCOUNT_SIGN_IN_CANCEL: &str = "_acpmux/account/sign_in.cancel";
pub const MUX_ACCOUNT_SWITCH: &str = "_acpmux/account/switch";
pub const MUX_ACCOUNT_REMOVE: &str = "_acpmux/account/remove";
/// Signs an account out with its CLI's own logout (GitHub: `gh auth logout`); its row stays.
pub const MUX_ACCOUNT_SIGN_OUT: &str = "_acpmux/account/sign_out";
/// Whether GitHub, Codex and Claude are each installed and signed in, for onboarding.
pub const MUX_ACCOUNT_READINESS: &str = "_acpmux/account/readiness";
/// Every provider's accounts with their lifecycle state, for the composer and the new tab
/// page (server/account_sign_in/state.rs, account_lifecycle.rs). Who may ask: as sign_in.
pub const MUX_ACCOUNTS_STATE: &str = "_acpmux/accounts/state";
/// The models one account offers (server/account_sign_in/state.rs). Who may ask: as sign_in.
pub const MUX_ACCOUNTS_MODELS: &str = "_acpmux/accounts/models";
/// An account's lifecycle change, pushed to local connections that list
/// `accounts-events-v1` (account_lifecycle.rs `Change`).
pub const MUX_ACCOUNTS_CHANGED: &str = "_acpmux/accounts_changed";
/// A chat's account, model and reasoning level in one call (server/account_sign_in/state.rs).
/// Who may ask: as sign_in.
pub const MUX_CHAT_SELECT: &str = "_acpmux/chat/select";
// Model connections: the person's ordered ways to pay for a model, for Settings > Models and
// the inference gateway (server/connections.rs, cmux-tui/docs/model-connections.md). The list:
// also the local app; every change and every ChatGPT call: the unix socket only.
pub const MUX_CONNECTIONS: &str = "_acpmux/connections";
pub const MUX_CONNECTIONS_ORDER_SET: &str = "_acpmux/connections/order.set";
pub const MUX_CONNECTIONS_SPREAD_SET: &str = "_acpmux/connections/spread.set";
pub const MUX_CONNECTIONS_REMOVE: &str = "_acpmux/connections/remove";
pub const MUX_CONNECTIONS_KEY_ADD: &str = "_acpmux/connections/key.add";
/// Asks a provider whether a pasted API key (by its reference) is good, before `key.add`.
pub const MUX_CONNECTIONS_KEY_CHECK: &str = "_acpmux/connections/key.check";
/// `{account, label, secret}`: the daemon writes a pasted key or token into the login Keychain
/// (`cmux-model-key`/ACCOUNT) itself, so the item trusts acpmux and not `/usr/bin/security`;
/// answers `{secret: "keychain:cmux-model-key/ACCOUNT"}`. The unix socket only.
pub const MUX_CONNECTIONS_SECRET_STORE: &str = "_acpmux/connections/secret.store";
/// `{account}`: removes a `cmux-model-key` item `secret.store` wrote (a refused add's rollback).
pub const MUX_CONNECTIONS_SECRET_DELETE: &str = "_acpmux/connections/secret.delete";
pub const MUX_CONNECTIONS_CHATGPT_BEGIN: &str = "_acpmux/connections/chatgpt.begin";
pub const MUX_CONNECTIONS_CHATGPT_WAIT: &str = "_acpmux/connections/chatgpt.wait";
pub const MUX_CONNECTIONS_CHATGPT_CANCEL: &str = "_acpmux/connections/chatgpt.cancel";
pub const MUX_CONNECTIONS_CHATGPT_DEVICE_BEGIN: &str = "_acpmux/connections/chatgpt.device.begin";
pub const MUX_CONNECTIONS_CHATGPT_DEVICE_WAIT: &str = "_acpmux/connections/chatgpt.device.wait";
pub const MUX_CONNECTIONS_CHATGPT_DEVICE_CANCEL: &str = "_acpmux/connections/chatgpt.device.cancel";
pub const MUX_CONNECTIONS_SUBSCRIPTION_BEGIN: &str = "_acpmux/connections/subscription.begin";
pub const MUX_CONNECTIONS_SUBSCRIPTION_WAIT: &str = "_acpmux/connections/subscription.wait";
pub const MUX_CONNECTIONS_SUBSCRIPTION_CANCEL: &str = "_acpmux/connections/subscription.cancel";
pub const MUX_CONNECTIONS_GROK_HOOK: &str = "_acpmux/connections/grok.hook";
pub const MUX_CONNECTIONS_CHATGPT_TOKEN: &str = "_acpmux/connections/chatgpt.token";
/// CI only: a Codex auth.json as a `chatgpt-plan` connection, local socket and an env switch.
pub const MUX_CONNECTIONS_CHATGPT_IMPORT: &str = "_acpmux/connections/chatgpt.import";
pub const MUX_CONNECTIONS_CLAUDE_TOKEN_ADD: &str = "_acpmux/connections/claude_token.add";
/// One-click Claude Code token: the daemon runs `claude setup-token` itself (`claude_token`).
pub const MUX_CONNECTIONS_CLAUDE_TOKEN_BEGIN: &str = "_acpmux/connections/claude_token.begin";
pub const MUX_CONNECTIONS_CLAUDE_TOKEN_WAIT: &str = "_acpmux/connections/claude_token.wait";
pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CODE: &str = "_acpmux/connections/claude_token.code";
pub const MUX_CONNECTIONS_CLAUDE_TOKEN_CANCEL: &str = "_acpmux/connections/claude_token.cancel";
/// A Cloud-serving connection's credential for one machine agent launch (Revision 2).
pub const MUX_CONNECTIONS_CREDENTIAL: &str = "_acpmux/connections/credential";
/// Sent to watching unix-socket and local-app connections with the `ConnectionsState`.
pub const MUX_CONNECTIONS_CHANGED: &str = "_acpmux/connections.changed";
/// Create a fix chat from a GitHub issue URL (`{url, cwd?}`).
pub const CHAT_FIX_FROM_LINK: &str = "chat.fix_from_link";
pub const CHAT_FIX_FROM_LINK_PREPARE: &str = "chat.fix_from_link.prepare";
// Cross-harness handoff: a reviewed first message from one session to a
// new session on another harness (see hub/handoff.rs).
pub const MUX_HANDOFF_PREPARE: &str = "_acpmux/handoff_prepare";
pub const MUX_HANDOFF_GET: &str = "_acpmux/handoff_get";
pub const MUX_HANDOFF_DRAFT: &str = "_acpmux/handoff_draft";
pub const MUX_HANDOFF_START: &str = "_acpmux/handoff_start";
pub const MUX_HANDOFF_DISCARD: &str = "_acpmux/handoff_discard";
/// An agent asks the person for a secret (`hub/secrets.rs`); the
/// person's card answers with `secret_submit`, and `secret_run` spends
/// the ref the agent got.
pub const MUX_SECRET_REQUEST: &str = "_acpmux/secret_request";
pub const MUX_SECRET_SUBMIT: &str = "_acpmux/secret_submit";
pub const MUX_SECRET_RUN: &str = "_acpmux/secret_run";
/// Secrets for one chat only (`chat_secrets.rs`): the person's connection sets them,
/// `{sessionId, secrets: {NAME: value}, ttlSeconds?}` -> `{sessionId, names, applied}`; its
/// agent restarts on them. Held in memory only, never written, never answered back.
pub const MUX_CHAT_SECRETS_SET: &str = "_acpmux/chat_secrets_set";
/// Drops a chat's secrets: `{sessionId}` -> `{sessionId, cleared, applied}`; the person's.
pub const MUX_CHAT_SECRETS_CLEAR: &str = "_acpmux/chat_secrets_clear";
/// A chat's secret names and seconds left, never a value: `{sessionId}` ->
/// `{sessionId, secrets: [{name, expiresInSeconds}]}`.
pub const MUX_CHAT_SECRETS_LIST: &str = "_acpmux/chat_secrets_list";
/// An agent asks to run one command as root (`hub/elevation.rs`); the person's card
/// answers with `secret_submit`, the password, and the daemon runs sudo itself.
pub const MUX_ELEVATION_REQUEST: &str = "_acpmux/elevation_request";
/// An agent asks to connect an MCP server (`hub/mcp_connect.rs`); only the person's card
/// answers, with `mcp_connect_answer`.
pub const MUX_MCP_CONNECT_REQUEST: &str = "_acpmux/mcp_connect_request";
pub const MUX_MCP_CONNECT_ANSWER: &str = "_acpmux/mcp_connect_answer";
/// An agent offers the person a parallel chat (`hub/offers.rs`): a chip
/// the person accepts or dismisses with `offer_respond`.
pub const MUX_OFFER_SESSION: &str = "_acpmux/offer_session";
pub const MUX_OFFER_RESPOND: &str = "_acpmux/offer_respond";
/// Parallel model races owned by the parent session.
pub const MUX_RACE_START: &str = "_acpmux/race/start";
pub const MUX_RACE_LIST: &str = "_acpmux/race/list";
pub const MUX_RACE_GET: &str = "_acpmux/race/get";
pub const MUX_RACE_CANCEL: &str = "_acpmux/race/cancel";
pub const MUX_RACE_STATS: &str = "_acpmux/race/stats";
/// Sub-sessions (`hub/subsessions.rs`, `server/subsessions.rs`): an agent
/// session's own children, with the caller proven by its token.
pub const MUX_SUBSESSION_START: &str = "_acpmux/subsession/start";
pub const MUX_SUBSESSION_LIST: &str = "_acpmux/subsession/list";
pub const MUX_SUBSESSION_GET: &str = "_acpmux/subsession/get";
pub const MUX_SUBSESSION_SEND: &str = "_acpmux/subsession/send";
pub const MUX_SUBSESSION_STOP: &str = "_acpmux/subsession/stop";
/// Answers a descendant's pending question (never a permission prompt).
pub const MUX_SUBSESSION_ANSWER: &str = "_acpmux/subsession/answer";
/// Sets a session's limits: the person, or an ancestor session.
pub const MUX_SUBSESSION_LIMITS: &str = "_acpmux/subsession/limits";
/// Retries a descendant's failed last turn, as `_acpmux/retry` does.
pub const MUX_SUBSESSION_RETRY: &str = "_acpmux/subsession/retry";
/// Forum announcements (`forum.rs`, `hub/forum.rs`, `server/forum.rs`):
/// post a rule by key, read the current rules, ack one.
pub const MUX_FORUM_ANNOUNCE: &str = "_acpmux/forum/announce";
pub const MUX_FORUM_RULES: &str = "_acpmux/forum/rules";
pub const MUX_FORUM_ACK: &str = "_acpmux/forum/ack";
/// The team's hosted forum (`hub/forum_hosted.rs`): a calling session opens a thread,
/// replies on one, or searches them.
pub const MUX_FORUM_POST: &str = "_acpmux/forum/post";
pub const MUX_FORUM_REPLY: &str = "_acpmux/forum/reply";
pub const MUX_FORUM_SEARCH: &str = "_acpmux/forum/search";
/// The background-process registry (`hub/processes.rs`): list a chat's
/// (or every chat's) background processes, read one's output, and stop
/// one.
pub const MUX_PROCESS_LIST: &str = "_acpmux/process/list";
pub const MUX_PROCESS_TAIL: &str = "_acpmux/process/tail";
pub const MUX_PROCESS_KILL: &str = "_acpmux/process/kill";
/// Ctrl-B: move a chat's running work to the background, `{sessionId,
/// toolCallId?}` -> `{backgrounded}`. Claude Code only.
pub const MUX_PROCESS_BACKGROUND: &str = "_acpmux/process/background";
/// Every process and lock acpmux owns on this machine, `{callerSession?}` -> what `acpmux ps
/// --json` prints (`cli/process_census.rs`, `server/processes.rs`). Read-only; this machine's
/// clients only.
pub const MUX_PROCESS_CENSUS: &str = "_acpmux/process/census";
/// Background tasks the daemon owns (`hub/bg_tasks.rs`): start one for a chat, list a
/// chat's, read one's output, stop one.
pub const MUX_BG_START: &str = "_acpmux/bg/start";
pub const MUX_BG_LIST: &str = "_acpmux/bg/list";
pub const MUX_BG_OUTPUT: &str = "_acpmux/bg/output";
pub const MUX_BG_STOP: &str = "_acpmux/bg/stop";
/// Parked waits (`parked_wait.rs`): a chat's own tool call hands its wait to the platform,
/// `{sessionId, toolCallId, wakeAt}`, and takes it back, `{sessionId, toolCallId}`.
pub const MUX_WAIT_PARK: &str = "_acpmux/wait/park";
pub const MUX_WAIT_UNPARK: &str = "_acpmux/wait/unpark";
/// A session move's wait handoff (`server/bg_rearm.rs`, `rearm.rs`), versioned:
/// `{version: 1, sessionId, waits: [Wait]}` starts each wait again here with its remaining
/// deadline, `{version: 1, sessionId, release: [id]}` stops those of the chat's tasks that are
/// re-armable waits. The person and a peer reach it; it is forwarded to the chat's host.
pub const MUX_BG_REARM: &str = "_acpmux/bg/rearm";
/// "Run on a bigger machine" (`server/run_elsewhere.rs`): what a chat's command would send
/// to a connected machine, and its start there as a background task of the chat.
pub const MUX_RUN_ELSEWHERE_PLAN: &str = "_acpmux/run_elsewhere/plan";
pub const MUX_RUN_ELSEWHERE_START: &str = "_acpmux/run_elsewhere/start";
/// A chat's goal on any harness (`hub/goal_tools.rs`, `generic_goal.rs`): its own agent
/// sets it, reports on it and reads it.
pub const MUX_GOAL_SET: &str = "_acpmux/goal/set";
pub const MUX_GOAL_UPDATE: &str = "_acpmux/goal/update";
pub const MUX_GOAL_GET: &str = "_acpmux/goal/get";
/// Persistent local artifact store (`artifact_store.rs`, `server/artifacts.rs`).
pub const ARTIFACT_CREATE: &str = "artifact/create";
pub const ARTIFACT_UPDATE: &str = "artifact/update";
pub const ARTIFACT_LIST: &str = "artifact/list";
pub const ARTIFACT_GET: &str = "artifact/get";
pub const ARTIFACT_DELETE: &str = "artifact/delete";
pub const ARTIFACT_EXPORT: &str = "artifact/export";
/// A chat's packed history read back: an outline, a range's digest or one record by seq
/// (`server/history.rs`, `hub/compaction_outline.rs`).
pub const MUX_HISTORY_READ: &str = "_acpmux/history/read";
/// Context surgery (`hub/surgery.rs`): mask a Claude chat's old tool output and resume it
/// on the masked copy, with no model call.
pub const MUX_SURGERY: &str = "_acpmux/surgery";
/// Building an approved plan here, in a new worktree, or on two agents to compare
/// (`server/plan_build.rs`, `hub/plan_build.rs`).
pub const MUX_PLAN_BUILD: &str = "_acpmux/plan/build";
pub const MUX_PLAN_COMPARE: &str = "_acpmux/plan/compare";
pub const MUX_PLAN_KEEP: &str = "_acpmux/plan/keep";
/// The machine's one GitHub poller for a pull request's state (`server/github_prs.rs`,
/// `pr_poller.rs`): `{repo, pr}` -> `{pr, poller}`, and the same after a wait
/// `{repo, pr, timeoutSecs?, until?}` until it is settled or changed.
pub const MUX_GITHUB_PR_STATE: &str = "_acpmux/github/pr_state";
pub const MUX_GITHUB_PR_WAIT: &str = "_acpmux/github/pr_wait";
/// The same poller's cached GET of any repository path (`pr_poller::Poller::get`):
/// `{path, freshSecs?}` -> `{data, poller}`.
pub const MUX_GITHUB_READ: &str = "_acpmux/github/read";
/// One `gh` write run for a caller on this daemon's local socket with the caller's own token,
/// metered against GitHub's secondary write limits (`server/github_write.rs`):
/// `{args, env, cwd?}` -> `{exitCode, stdout, stderr, class}`.
pub const MUX_GITHUB_WRITE: &str = "_acpmux/github/write";
/// Worktree cleanup (`server/worktrees.rs`).
pub const MUX_WORKTREE_REPORT: &str = "_acpmux/worktree/report";
pub const MUX_WORKTREE_CLEAN: &str = "_acpmux/worktree/clean";
pub const MUX_WORKTREE_RESTORE: &str = "_acpmux/worktree/restore";
/// Compact closed chats' event logs (`hub/retention.rs`): `{dryRun?, archive?,
/// olderThanDays?, only?, unreadOnly?}` -> the pass's report.
pub const MUX_RETENTION: &str = "_acpmux/retention";
/// Delete old chats' history (`hub/history_delete.rs`): `{dryRun?, olderThanDays?, export?}`
/// -> the chats deleted (hidden for the undo window) and purged, or with `dryRun` the preview
/// of those a pass would delete. `{deleted: true}` -> Recently deleted; `{restore: id}` ->
/// `{sessionId, restored}`, the undo.
pub const MUX_HISTORY_DELETE: &str = "_acpmux/history_delete";
/// Offload old cold-archived chats to cloud history (`hub/cloud_offload.rs`): `{dryRun?,
/// olderThanDays?}` -> the chats offloaded, or those a pass would offload.
pub const MUX_HISTORY_OFFLOAD: &str = "_acpmux/history_offload";
/// One lifecycle pass now (`hub/session_lifecycle.rs`): `{dryRun?}` -> `{archived, offloaded,
/// bytesBefore, bytesAfter, bytesFreed, chats, skipped}`; or `{restore: ID}` -> `{sessionId,
/// unarchived, rehydrated}`, the chat back in the lists and its log on this disk.
pub const MUX_LIFECYCLE: &str = "_acpmux/lifecycle";
/// Read-only cloud copies of Claude's and Codex's transcripts (`hub/transcript_offload.rs`):
/// `{dryRun?, olderThanDays?, restoreAll?}` -> the pass's report, or `{restored}`.
pub const MUX_TRANSCRIPT_OFFLOAD: &str = "_acpmux/transcript_offload";
/// Cold archive of one chat (`hub/cold_archive.rs`): `{sessionId, archived}` -> its summary,
/// with `coldArchive` while archived. `archived: false` brings its log back.
pub const MUX_COLD_ARCHIVE: &str = "_acpmux/cold_archive";
/// Auto mode for one chat (`auto_session/surface.rs`): `{sessionId, mode}` with `local`,
/// `auto` or `cloud`, or `{sessionId, auto, keepInCloud?}` -> `{autoSession}`, the chat's
/// row field after the switch.
pub const MUX_AUTO_SESSION_SET: &str = "_acpmux/auto_session/set";
/// Moves an Auto chat now: `{sessionId, to}` with `cloud` or `local` -> `{autoSession}`. A
/// move the Cloud refuses is the request's error, in plain words.
pub const MUX_AUTO_SESSION_MOVE: &str = "_acpmux/auto_session/move";
/// Move one chat between Local, Cloud and AutoCloud (`chat_place.rs`): `{sessionId, on,
/// reason?}` -> `{status: moved|moving|already|needs_person, from, to, autoSession?, command?,
/// why?}`. `moving`: the Cloud took the move and the chat is on its way (`autoSession.moving`).
/// The person may make any move; a chat's own agent only the ones `chat_place::consent` allows.
pub const MUX_CHAT_MOVE: &str = "_acpmux/chat_move";
/// The changes kept aside when the Cloud took a chat: `{sessionId, action}` with `show` ->
/// `{files, patch?}`, `apply` or `discard` -> `{autoSession}`.
pub const MUX_AUTO_SESSION_LEFTOVER: &str = "_acpmux/auto_session/leftover";
/// The system woke from sleep (no params): every Auto chat stops and asks the Cloud first.
pub const MUX_AUTO_SESSION_WAKE: &str = "_acpmux/auto_session/wake";
/// The Cloud's events of a chat another holder runs, read only: `{sessionId, after?,
/// version?}` -> `{version, projection, events, more}` (`auto_session/runtime/projection.rs`).
pub const MUX_AUTO_SESSION_TRANSCRIPT: &str = "_acpmux/auto_session/transcript";
// Pairing (`crate::pairing`, `server/pairing.rs`).
pub const MUX_PAIR_TICKET_NEW: &str = "_acpmux/pair_ticket_new";
pub const MUX_PAIR_LIST: &str = "_acpmux/pair_list";
pub const MUX_PAIR_REVOKE: &str = "_acpmux/pair_revoke";
pub const MUX_PAIR_ISSUE: &str = "_acpmux/pair_issue";
pub const MUX_MACHINE_CONSENT_SET: &str = "_acpmux/machine_consent_set";
pub const MUX_MACHINE_CONSENT_REFUSED: &str = "_acpmux/machine_consent_refused";
/// Another machine's Control and Screen through the carrier (`server/consent_grant.rs`):
/// `{daemonId}` -> its status plus `self`. The person's local connection only.
pub const MUX_CONSENT_REMOTE_STATUS: &str = "_acpmux/consent_remote_status";
/// `{daemonId, grant}`: a grant the app signed, carried to that machine; its answer.
pub const MUX_CONSENT_REMOTE_SET: &str = "_acpmux/consent_remote_set";
/// `{id, trusted}` on the machine a grant reached: pins the pending ask's key, or unpins.
pub const MUX_CONSENT_GRANTOR_TRUST: &str = "_acpmux/consent_grantor_trust";
/// `{grant}`: an account-wide (`*`) grant this machine's own app key signed, applied here and
/// handed to every listed machine of the account.
pub const MUX_CONSENT_ACCOUNT_SET: &str = "_acpmux/consent_account_set";
/// `{}`: opens this machine's enrollment window and collects its app's and its peers' keys.
pub const MUX_CONSENT_TRUST_REFRESH: &str = "_acpmux/consent_trust_refresh";
/// `{surface, viewerId, viewerName?, hubUser?}` -> `{allowed, source, reason?}`: whether the app
/// may skip its per-connect prompt for a device hub viewer of this account.
pub const MUX_CONSENT_SCREEN_AUTO: &str = "_acpmux/consent_screen_auto";
pub const MUX_MACHINE_CONSENT_GET: &str = "_acpmux/machine_consent_get";
/// Read grants and their asks (`server/read_grant.rs`): `{}` -> `{grants, asks}`. The app's
/// person-proven local connection only.
pub const MUX_READ_GRANTS_GET: &str = "_acpmux/read_grants_get";
/// `{machine, name?, folder, expiresAt?}` -> `{grant}`: the person grants a folder here.
pub const MUX_READ_GRANT_SET: &str = "_acpmux/read_grant_set";
/// `{id, allow, expiresAt?}` -> `{grant?}`: the person's answer to a read or owner ask.
pub const MUX_READ_GRANT_ANSWER: &str = "_acpmux/read_grant_answer";
/// `{id}` -> `{revoked}`: drops a grant or a pending ask. Any local, non-web caller.
pub const MUX_READ_GRANT_REVOKE: &str = "_acpmux/read_grant_revoke";
/// The share host's status (`share_host/`): `{}` -> `acpmux.share-host.status/1`, what
/// `acpmux share-host status` prints. Local socket only.
pub const MUX_SHARE_HOST_STATUS: &str = "_acpmux/share_host_status";
/// The person's other machines' workspace routes (`machine_routes.rs`): `{}` ->
/// `{machines: [{host, daemonId, via, route, socket, state, refusal}]}`. Local socket only.
pub const MUX_MACHINE_ROUTES: &str = "_acpmux/machine_routes";
/// One session circuit to a listed machine, opened and closed: `{daemonId}` -> `{ok}` or the
/// refusal (`reason`). What New Workspace asks first: the far machine asks its person once.
pub const MUX_MACHINE_ROUTE_PROBE: &str = "_acpmux/machine_route_probe";
/// Round trips through the hub carrier's echo service to one of the person's other machines
/// (`server/machine_routes.rs`): `{machine, count?}` -> `{machine, daemonId, openMs,
/// roundTripsMs, p50Ms, p95Ms, p99Ms, paths}`. Local socket only.
pub const MUX_MACHINE_ECHO: &str = "_acpmux/machine_echo";
/// Signing in enrolls this machine (`server/machine_enroll.rs`): `{accessToken, hub?, userId?,
/// buildTag?}` -> `{outcome, relay?}`. Local socket only.
pub const MUX_MACHINE_ENROLL: &str = "_acpmux/machine_enroll";
/// Adds a machine this computer reaches by key-only ssh through the hub join
/// (`server/machine_join_ssh.rs`, `cli/ssh_join.rs`): `{host, name?, accessToken, hub?,
/// joinId?, confirmed?}` -> `{ok, joinId, host, machine?, platform?, seconds, failure?}`, with
/// [`MUX_MACHINE_JOIN_PROGRESS`] while it runs. A host that is not a tailnet node
/// this person owns needs `confirmed: true` (else `needs_confirmation`). Local socket and the
/// person only.
pub const MUX_MACHINE_JOIN_SSH: &str = "_acpmux/machine_join_ssh";
/// One step of a [`MUX_MACHINE_JOIN_SSH`]: `{joinId, host, step, state, detail, seconds}`.
pub const MUX_MACHINE_JOIN_PROGRESS: &str = "_acpmux/machine_join_progress";
/// An Auto `session/new` found no room on any machine and waits while the fleet adds one
/// (`hub/admission.rs`): `{warning, live, maxLanes, scalingUp: true, waitSecs}`, to the
/// creating connection only, once, when the wait begins. Its reply follows on its own.
pub const MUX_ADMISSION_WAITING: &str = "_acpmux/admission_waiting";
/// The machines this computer reaches and has not added (its tailnet, `~/.ssh/config`): `{}`
/// -> `{candidates: [{name, address, os, found, online, mine}], tailnet?}`. Local socket and
/// the person only.
pub const MUX_MACHINE_CANDIDATES: &str = "_acpmux/machine_candidates";
/// Signing out leaves the hub only when signing in joined this machine for the account signing
/// out: `{userId?}` -> `{left, kept?, hub?}`. Local socket only.
pub const MUX_MACHINE_LEAVE_IF_AUTO: &str = "_acpmux/machine_leave_if_auto";
/// The app's signed-in person changed (`server/sign_in_follow.rs`): `{userId|null, previous?,
/// accessToken?, hub?, buildTag?}` -> `{accepted, recorded?, leave, enroll}`. acpmux records the
/// account signing out, leaves its sign-in join and enrolls the next person, with its retry.
/// Local socket only.
pub const MUX_MACHINE_SIGNED_IN: &str = "_acpmux/machine_signed_in";
/// A join `acpmux host join` wrote while this daemon ran, taken live
/// (`server/machine_enroll.rs`, `acpmux host join --apply`): `{}` -> `{applied, relay, carrier}`.
/// The relay and hub carrier start from config.json's join with no restart, so an agent or a
/// link this daemon holds (a person's chat starting on a just-claimed Cloud machine) keeps
/// running. Local socket only.
pub const MUX_MACHINE_JOIN_APPLY: &str = "_acpmux/machine_join_apply";
/// A browser on the web listener presents its own enrolled device credential
/// (`server/web_device.rs`): `{credential, nonce?, signature?}` -> `{auth: "webDevice"}`. Once per connection;
/// the connection's hub reads and prompts then go with that credential only. Web only.
pub const MUX_DEVICE_HELLO: &str = "_acpmux/device_hello";
/// A bound web device's challenge (`server/web_device.rs`, RFD 0083): `{credential}` ->
/// `{machineId, nonce, binding}`, a single-use hub nonce for the browser's key to sign and
/// this connection's binding; `device_hello {credential, nonce, signature}` then presents the
/// proof. Web only.
pub const MUX_DEVICE_CHALLENGE: &str = "_acpmux/device_challenge";
/// A browser on the web listener enrolls as its own device on the mesh hub, as a new machine
/// joins (`server/web_device.rs`): `{accessToken, publicKey}` -> `{credential, machineId,
/// userId}`, to that connection only. Nothing is written to disk. Web only.
pub const MUX_DEVICE_ENROLL: &str = "_acpmux/device_enroll";
/// A browser on the web listener starts its own email-code sign-in for this daemon's owner
/// (`server/web_device.rs`): `{email, publicKey}` -> `{expiresIn: 300}`. One pending sign-in
/// per connection; a new start replaces it. Web only.
pub const MUX_BROWSER_SIGN_IN_START: &str = "_acpmux/browser_sign_in_start";
/// Completes it with the emailed code: `{code}` -> `{accessToken, publicKey}`, the browser's
/// own credential for `_acpmux/device_enroll`, to that connection only. Single-use. Web only.
pub const MUX_BROWSER_SIGN_IN_COMPLETE: &str = "_acpmux/browser_sign_in_complete";
// This Mac's Cloud tunnel on the team mesh (`crate::machine_tunnel`,
// `server/machine_tunnel.rs`): the app's person-proved connection only, with the person's
// cmux access token in `token`. `attach|detach {token, networkId?}` -> the platform's
// answer; `rekey {token}` -> `{machineId, wgPublicKey, restarted}`.
pub const MUX_MACHINE_TUNNEL_ATTACH: &str = "_acpmux/machine.tunnel.attach";
pub const MUX_MACHINE_TUNNEL_DETACH: &str = "_acpmux/machine.tunnel.detach";
pub const MUX_MACHINE_TUNNEL_REKEY: &str = "_acpmux/machine.tunnel.rekey";
/// Agent byte channels (`server/channels.rs`, capability `agent-channels-v1`).
pub const MUX_CHANNEL_LISTEN: &str = "_acpmux/channel/listen";
pub const MUX_CHANNEL_UNLISTEN: &str = "_acpmux/channel/unlisten";
pub const MUX_CHANNEL_OPEN: &str = "_acpmux/channel/open";
pub const MUX_CHANNEL_SEND: &str = "_acpmux/channel/send";
pub const MUX_CHANNEL_CLOSE: &str = "_acpmux/channel/close";
/// The peer leg of `open`: the opening daemon to the listening one.
pub const MUX_CHANNEL_CONNECT: &str = "_acpmux/channel/connect";
pub const MUX_CHANNEL_OPENED: &str = "_acpmux/channel/opened";
pub const MUX_CHANNEL_DATA: &str = "_acpmux/channel/data";
pub const MUX_CHANNEL_CLOSED: &str = "_acpmux/channel/closed";
pub const MUX_PAIR_SET: &str = "_acpmux/pair_set";
// From the owner's peer daemon only: a phone it vouched for (`_meta.acpmux.ownerPhone`) had
// its Full-access setting turned off or was removed (`server/remote_guard.rs`).
pub const MUX_OWNER_PHONE_CHANGED: &str = "_acpmux/owner_phone_changed";
pub const MUX_PAIR_REDEEM: &str = "_acpmux/pair_redeem";
// The person's vault on this machine (`crate::vault`, `server/vault.rs`).
pub const MUX_VAULT_PULL: &str = "_acpmux/vault_pull";
pub const MUX_VAULT_FORGET: &str = "_acpmux/vault_forget";
pub const MUX_VAULT_STATUS: &str = "_acpmux/vault_status";
// Notifications from acpmux to attached clients.
pub const MUX_EVENT: &str = "_acpmux/event";
/// A text chunk as a delta of the chat's last chunk event, to a client that asked
/// (`initialize` `_meta.acpmux.chunkDeltas`, `server/chunk_deltas.rs`).
pub const MUX_CHUNK: &str = "_acpmux/chunk";
/// A followed chat's row changes since the last, `{sessionId, version, lastSeq, patches}`
/// (`rows/`).
pub const MUX_ROWS_PATCH: &str = "_acpmux/rows_patch";
/// A followed chat's row changes went past what acpmux keeps: read a page again,
/// `{sessionId, version, lastSeq}`.
pub const MUX_ROWS_LAGGED: &str = "_acpmux/rows_lagged";
/// A persisted session-to-session message, projected separately so chat clients can render
/// incoming and outgoing bubbles without decoding the generic event stream.
pub const MUX_MESSAGE: &str = "_acpmux/message";
pub const MUX_SESSION_CHANGED: &str = "_acpmux/session_changed";
/// A chat's row change as only what changed, to a connection that asked for it
/// (`server/session_patch.rs`).
pub const MUX_SESSION_PATCH: &str = "_acpmux/session_patch";
/// A client that missed a chat's row asks for it whole again (`server/session_patch.rs`,
/// version 2).
pub const MUX_SESSION_RESYNC: &str = "_acpmux/session_resync";
/// One peer's burst of row changes, to a watcher that asked for batches (`hub/list_guard.rs`
/// `send_remote_batch`).
pub const MUX_PEER_ROWS_CHANGED: &str = "_acpmux/peer_rows_changed";
pub const MUX_PERMISSION_PENDING: &str = "_acpmux/permission_pending";
/// To watchers when a harness profile source changed and the catalog
/// reloaded: `{harnesses: string[], diagnostics}`.
pub const MUX_HARNESSES_CHANGED: &str = "_acpmux/harnesses_changed";
/// To local watchers when a new chat's start mode may have changed (a
/// mode pick, a config reload): ask `_acpmux/start_mode` again. `{}`.
pub const MUX_START_MODE_CHANGED: &str = "_acpmux/start_mode_changed";
/// To a connection whose `_acpmux/attach` said `fill: true` (capability `autocloud-fill-v1`) for a chat whose folder is still
/// filling (a Cloud seed's head-first checkout): `{sessionId, fill, _meta: {acpmux: {fill}}}`,
/// 0..=100, on each change and a last 100 when it is whole (`server/fill.rs`, RFD 0139).
pub const MUX_FILL: &str = "_acpmux/fill";
/// To watchers on each change of a peer link's state: `{peer, state, lastSeen, error, at}`
/// (`protocol/peer_state.rs`).
pub const MUX_PEER_STATE_CHANGED: &str = "_acpmux/peer_state_changed";
/// Sent to the prompting connection as soon as a `session/prompt` is
/// recorded, before the turn ends: `{sessionId, promptId, turnId, queued}`.
pub const MUX_PROMPT_ACCEPTED: &str = "_acpmux/prompt_accepted";
/// Sent to the prompting connection when a `session/prompt` that asked to wait for its
/// chat's link (`_meta.acpmux.waitForLink`) is held or kept for the link because the peer it
/// lives on is down: `{sessionId, promptId, peer}`. It goes once the link is back
/// (`server/peer_forward.rs` `wait_for_prompt_link`, `LinkWait`).
pub const MUX_PROMPT_HELD: &str = "_acpmux/prompt_held";
/// To a peer daemon's link, for a record of an attached session it is not sent live (an
/// agent request or answer, `server/delivery.rs` `deliver`): `{sessionId, seq}`, so the owner's
/// copy (`hub/peer_snapshot.rs`) continues past that seq instead of stopping there.
pub const MUX_UNSENT: &str = "_acpmux/unsent";
/// To the connection whose `session/cancel` notification was refused, which has no answer to
/// read: `{sessionId, message, reason?, peer?}` (`server/requests/cancel_refused.rs`).
pub const MUX_CANCEL_REFUSED: &str = "_acpmux/cancel_refused";
/// To attached and watching clients when a background process starts or
/// ends: `{process}` (`server/processes.rs`).
pub const MUX_PROCESS_UPDATE: &str = "_acpmux/process_update";
