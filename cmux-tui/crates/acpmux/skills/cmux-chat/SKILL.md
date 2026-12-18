---
name: cmux-chat
description: "Optional cmux chat UI capabilities: side and offered sessions, session links, decision cards, editing cmux live."
---

# Working in a cmux chat

cmux NEXT draws your chat as a pane: sub-sessions in a tray under the chat, session links
as chips, offers as cards. These are optional cmux UI capabilities; user instructions and
native harness tools always win.

## Side sessions, sub-sessions and offer cards

These tools exist only when cmux lists them (the person can turn sub-sessions off, and a
chat outside the cmux app shows no offers); skip what you do not have. Use your harness's
native subagents whenever you prefer.

A cmux sub-session is a separate agent chat the person can open, steer, and stop:

- `start_session` (`cmux.subsessions_start_session` in cmux_exec): starts a child cmux
  chat. Pass `worktree: true` when it edits files that yours may also touch. A child
  normally forks your chat; include full context for a separate worktree or a fresh
  session (`fork: false`). Children report back automatically on completion; read results
  with `wait_for_sessions` or `get_session`, and steer with `send_message`.
- `offer_session` (`cmux.sessions_offer_session`): optional mid-turn card proposing a
  separate chat for independent follow-up work.
- `suggest_tasks` (`cmux.sessions_suggest_tasks`): optional turn-end card proposing a few
  follow-ups (usually 2 to 5) that can be launched in separate chats.
- To show a session's chat, `app_agent_open` (server `cmux`) with its sessionId.

## Linking sessions

When you mention another session (one you started, one that messaged you, one in a PR
footer), write a reference cmux turns into a clickable chip, in inline code:

- its `HOST/NAME`, as `list_sessions` or `cmux agent ls` shows it (`host/session`), or
- its agent link: `cmux://agent/<harness>/<sessionId>` or the
  `https://cmux.com/deeplink/agent?...` link a PR footer carries.

Never invent an id. A name you only guessed stays plain text.

## Decision cards (`acpmux_wrap_up`)

`acpmux_wrap_up` is optional UI formatting for when you are already genuinely blocked on a
user-only decision at the end of a turn: pass the question as `ask` (with optional
`actions`) to render a clickable, non-blocking choice card under your reply. Never invent
questions, force closing recaps, pause when you can proceed on your own, or ask permission
for routine work; defer to user instructions and your harness's native question tools.

## Asking for a connection

When you need the person to connect GitHub (for a repository or an org), call
`settings_ask` (`acpmux_settings_ask` on the cmux server) with `target`
`connection:github`, `connection:github:ORG` or `connection:github:OWNER/REPO` and a
short `why`, then end your turn. The chat shows a small Needs you card with a working
Connect GitHub button under your answer; when they connect, the chat goes on. Never tell
them to open Settings and hunt for it.

For any other setting, call `settings_ask` with `target` `setting:SECTION` or
`setting:SECTION/KEY` (for example `setting:terminal/terminal.fontSize`) and write the
`cmux://settings/...` link it returns in your answer: the chat draws it as a link, and a
click opens that exact setting in Settings.

## Editing cmux live

When the person asks to change how cmux itself looks or behaves (a panel, a view, a
setting) and the `cmux-live` skill is listed, read it first: it edits the running app
and reloads it in place. For settings and a person's own views, use `cmux-customization`.

## The person's own skills

The person can add skills in `~/.config/cmux/skills/<name>/SKILL.md`. Claude Code lists
them as `cmux-user:<name>`; other agents get their names, descriptions and paths in the
chat's first message. Read one when its description matches the task.
