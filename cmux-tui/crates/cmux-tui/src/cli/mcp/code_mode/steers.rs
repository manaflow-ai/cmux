//! Tool steers appended to `cmux_exec` when the corresponding folded tools are present.

/// acpmux's `bg_start` behind this server (its upstream prefix `acpmux`).
/// Only the bg_start rule: the parallel-work rule reaches the chat once, in the
/// first-turn context (`acpmux::agent_tools::CONCURRENT_WORK_RULE`), and Claude Code's
/// own prompt says it too.
pub(super) const BG_START: &str = "acpmux_bg_start";
pub(super) const BG_STEER: &str = " Optional: `cmux.acpmux_bg_start({command, cwd})` runs a \
    daemon-managed background command that survives chat hibernation (`cmux.acpmux_bg_output({id, \
    fromByte})` reads it); use your harness's native background tools when preferred.";

/// acpmux's `github_status` behind this server (acpmux `github_status.rs`).
pub(super) const GITHUB_STATUS: &str = "acpmux_github_status";
pub(super) const GITHUB_STEER: &str = " `cmux.acpmux_github_status({})` lists the GitHub accounts \
    cmux can see for this chat (without tokens); org entries are team-connected accounts.";

/// acpmux's `settings_ask` behind this server (acpmux `acpmux_mcp_settings_ask.rs`): a card or
/// link that opens one setting or GitHub connection. Its steer was only in acpmux's server
/// instructions, which a code-mode chat sees only after a `cmux.docs` search, so a NIGHTLY chat
/// asked "Do you have a settings_ask tool (acpmux_settings_ask)?" said no (cmux ask
/// c-073fa3e7ff, 2026-11-27).
pub(super) const SETTINGS_ASK: &str = "acpmux_settings_ask";
pub(super) const SETTINGS_STEER: &str = " `cmux.acpmux_settings_ask({target, why})` opens a GitHub \
    connection (`connection:github[:ORG[/REPO]]`) or setting (`setting:SECTION[/KEY]`) as an \
    inline card or `cmux://settings/...` link.";

/// acpmux's `wrap_up` behind this server (acpmux `acpmux_mcp_wrap_up.rs`): the next-step box the
/// person sees under the answer. Its `call_log` record carries what it showed (`shown`), which
/// the agent pane reads to draw the box (webviews `conversation/wrapUp.ts`). Kept as a concise
/// optional capability note so it stays discoverable without nudging unsolicited question cards,
/// forced closing recaps, or extra `learned` roundtrips.
pub(super) const WRAP_UP: &str = "acpmux_wrap_up";
pub(super) const WRAP_UP_STEER: &str = " Optional UI card: `cmux.acpmux_wrap_up({recap, ask, \
    actions})` renders a non-blocking choice card under your reply only when you are already \
    genuinely blocked on a user-only decision (never invent questions, recaps, or permission \
    prompts; defer to user instructions and native question tools).";

/// acpmux's `offer_session` (`offer_mcp.rs`, folded under `sessions`): a new chat the agent
/// suggests, drawn with Options, Do it here and Start (`offer/SuggestedTasks.tsx`). Code mode only
/// exposes server instructions via `cmux.docs`, so a concise optional note lives here.
pub(super) const OFFER: &str = "sessions_offer_session";
pub(super) const OFFER_STEER: &str = " Optional UI cards: `cmux.sessions_offer_session({title, \
    prompt, cwd?, worktree?})` renders a card to launch a separate chat (include full context; \
    new chats have no history) and `cmux.sessions_suggest_tasks({tasks: [{title, prompt, cwd?}]})` \
    renders optional follow-up cards.";

/// acpmux's `send` behind this server (acpmux `acpmux_mcp_send.rs`). Its own description says to
/// use it instead of `acpmux send` in a shell, but code mode shows that description only after a
/// `cmux.docs` search, so a folded chat never read it: in 172 NEXT Claude transcripts, chats that
/// had only `cmux_exec` sent 9,260 messages with `acpmux send` in Bash and 2 with
/// `cmux.acpmux_send`, while chats shown `mcp__acpmux__send` itself sent a third through it
/// (117 of 340), 2026-11-09 audit.
pub(super) const SEND: &str = "acpmux_send";
pub(super) const SEND_STEER: &str = " Message another agent session (a lane, a coordinator, host/name) \
    with `cmux.acpmux_send({to, text})` (messages: [...] batches; file, attach, class, pr), not \
    `acpmux send` in a shell; `cmux.acpmux_inbox_reply({thread, text})` answers an inbox thread.";

/// acpmux's `start_session` behind this server (`cmux-subsessions`, folded as `subsessions_*`).
/// Without a steer here, a code-mode chat sees its reactive wakeup and batching rules only after
/// a `cmux.docs` search.
pub(super) const SUBSESSIONS_START: &str = "subsessions_start_session";
pub(super) const SUBSESSIONS_STEER: &str = " Optional cmux child chats: \
    `cmux.subsessions_start_session({prompt, name?, worktree?})` starts a separate cmux chat \
    (batchable with `Promise.all`; automatically reports back on completion; \
    `cmux.subsessions_send_message` steers; `cmux.subsessions_wait_for_sessions` waits) when you \
    want cmux sub-sessions rather than native subagents.";
