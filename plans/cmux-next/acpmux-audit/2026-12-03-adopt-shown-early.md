# An adopted Claude Code chat shows its past before its harness starts

Branch `chat-rewrite-acpmux`. Opening a past Claude Code chat waited for the `claude` process before
its history was written, although the history is read from the transcript file alone. On one Mac the
history reached the log 0.79 to 1.04 s after the open, and the client drew it at 1.7 to 2.4 s, when
`session/new` answered.

- `session/new` with `adopt` on a Claude Code chat (no fork, no watch) calls `replay_adopted` before
  the harness starts (`hub/adoption.rs` `show_adopted_early`, called from `hub/lifecycle.rs`). The
  later replay after `check_resumed` stays (`replay_adopted_own`): it finds the history and writes
  nothing. Codex and OpenCode are as before.
- New notification `_acpmux/adopt_shown` `{sessionId, harness, agentSessionId}`, to the creating
  connection only, once, when the past is logged (`NewRequest::adopt_shown`, set in
  `server/requests/session_new.rs`). The method name is `AdoptShown::METHOD` in
  `hub/new_request.rs`, not in `rpc.rs`, so `rpc.rs` does not grow.
- A start that fails removes the session, and the early records with it. A client that selected the
  chat on the notice must handle that removal.
- Cost: one `scan_kinds` more per Claude Code adopt (it stops at the first message). No new work on
  any other path. Measured on a chat of 1,934 messages: the history is in the log 0.07 s after the
  open.
