//! Tool steers appended to `cmux_exec` when the corresponding folded tools are present.

/// acpmux's `bg_start` behind this server (its upstream prefix `acpmux`).
/// Only the bg_start rule: the parallel-work rule reaches the chat once, in the
/// first-turn context (`acpmux::agent_tools::CONCURRENT_WORK_RULE`), and Claude Code's
/// own prompt says it too.
pub(super) const BG_START: &str = "acpmux_bg_start";
pub(super) const BG_STEER: &str = " Long-running commands (a dev server, a watcher, a long build or \
    test run) go to `cmux.acpmux_bg_start({command, cwd})`, not a background shell or terminal \
    of your own: this chat's agent hibernates after 2 idle minutes and its own background shells \
    end with it, while that task keeps running; `cmux.acpmux_bg_output({id, fromByte})` reads it.";

/// acpmux's `github_status` behind this server (acpmux `github_status.rs`).
pub(super) const GITHUB_STATUS: &str = "acpmux_github_status";
pub(super) const GITHUB_STEER: &str = " When the person asks about their GitHub (can you see my GitHub, \
    which account), call `cmux.acpmux_github_status({})`: it lists the GitHub accounts cmux can \
    see for this chat and how cmux checked each, with no token. Answer with those logins and say \
    they are connected through cmux; an organization account is the one their cmux team \
    connected, not the person.";

/// acpmux's `settings_ask` behind this server (acpmux `acpmux_mcp_settings_ask.rs`): a card or
/// link that opens one setting or GitHub connection. Its steer was only in acpmux's server
/// instructions, which a code-mode chat sees only after a `cmux.docs` search, so a NIGHTLY chat
/// asked "Do you have a settings_ask tool (acpmux_settings_ask)?" said no (cmux ask
/// c-073fa3e7ff, 2026-11-27).
pub(super) const SETTINGS_ASK: &str = "acpmux_settings_ask";
pub(super) const SETTINGS_STEER: &str = " To get a GitHub connection or any setting from the person, call \
    `cmux.acpmux_settings_ask({target, why})` (target connection:github[:ORG[/REPO]], \
    setting:SECTION[/KEY] or a cmux://settings/... link): it opens that one control as a card or \
    link, instead of telling them to open Settings.";

/// acpmux's `wrap_up` behind this server (acpmux `acpmux_mcp_wrap_up.rs`): the next-step box the
/// person sees under the answer. Its `call_log` record carries what it showed (`shown`), which
/// the agent pane reads to draw the box (webviews `conversation/wrapUp.ts`). The steer goes in
/// `cmux_exec`'s description, which Claude Code always loads: while it was deferred, a DEV chat
/// asked for "your next-step box" reached for AskUserQuestion instead (2026-11-04), and the
/// server's instructions carried a second copy until `cmux_exec` stopped being deferred.
pub(super) const WRAP_UP: &str = "acpmux_wrap_up";
pub(super) const WRAP_UP_STEER: &str = " When you end a turn that did work, end your answer \
    with two or three plain sentences on what changed and where things stand, including what is \
    not done or not verified. When a decision waits on the person at the end of a turn, call \
    `cmux.acpmux_wrap_up({recap, ask, actions})` from cmux_exec as the last step, in place of a \
    question in prose: it draws the question box under your answer and does not block, so end the \
    turn right after and their click comes back as their next message (for a question that must \
    wait for an answer before you continue, use your blocking question tool instead). recap is one \
    line and is not shown; ask is one short question, actions one or two answers, your pick first. \
    When the person corrected you this turn, or a command failed and a later one worked, call it \
    with learned: at most three one-line facts about this project for its instructions file \
    (\"Use pnpm, not npm.\"). Then end the turn.";

/// acpmux's `offer_session` (`offer_mcp.rs`, folded under `sessions`): a new chat the agent
/// suggests, drawn with Options, Do it here and Start (`offer/SuggestedTasks.tsx`). Code mode only
/// exposes server instructions via `cmux.docs`, so the steer lives in `cmux_exec`'s description.
/// Leo, 2026-11-05, on Claude Desktop's suggested-session card: "I want to be able to, like,
/// recommend Claude to be able to do that as well. in our cmux-next app. and have it be rendered."
pub(super) const OFFER: &str = "sessions_offer_session";
pub(super) const OFFER_STEER: &str = " When you notice work outside the task at hand that the \
    person would likely want (a bug, a follow-up, a cleanup), do not do it inline and do not only \
    mention it: call `cmux.sessions_offer_session({title, prompt, cwd?, worktree?})` from cmux_exec. It \
    draws a card in this chat; the person starts it as a new chat (or has you do it here) with your \
    prompt, which must carry the whole task and its context, since the new chat has none of this \
    one's history. It returns at once: go on with your task. For a few follow-ups at the end of a \
    turn, `cmux.sessions_suggest_tasks({tasks: [{title, prompt, cwd?}]})`.";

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
pub(super) const SUBSESSIONS_STEER: &str = " For parallel research, reviews, or independent subtasks, launch \
    helper sub-sessions in one script with `await Promise.all([cmux.subsessions_start_session({prompt, name?, worktree?}), ...])` \
    (set `worktree: true` if it edits files you may touch), then continue or end your turn without \
    polling: each helper automatically reports back when it finishes or needs help (`cmux.subsessions_send_message` \
    steers it; `cmux.subsessions_wait_for_sessions` blocks only when you need its answer mid-turn).";
