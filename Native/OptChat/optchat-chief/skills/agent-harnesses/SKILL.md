---
name: agent-harnesses
description: Choose the model, effort and approval mode for each coding agent (Claude Code, Codex, Antigravity, OpenCode, Cursor's CLI, pi and others) the way the person chose them, without hard-coded model ids or stale flags. Use before starting an agent chat or terminal agent, when the person names a model or a permission mode, and when an agent refuses a flag or a model.
cmux-managed: true
---

# Agent harnesses: models and approval modes

Models and flags change every few months. This skill holds no current
model id on purpose. The person's choices live in places you keep:

- `notes/agents.md`: per agent, how the person starts it (agent chat or
  terminal), its model, effort, approval level, gateway, and limits, each
  with the date you learned or checked it.
- `acpmux defaults <family> model=... effort=...`: the model and effort
  every agent chat of that family starts on, on this machine.
- `acpmux config --set permissions.<family>=ask|standard|yolo`: the
  approval level every new agent chat of that family starts in, over the
  cmux setting `agents.defaultPermissionMode`. Read the level a chat
  starts in now from both: `acpmux config` (a `permissions` key wins) and
  `cmux settings explain agents.defaultPermissionMode` (Settings, team or
  administrator; full access when nothing is set). Write these only with
  the person's answer.

## 1. Models: never hard-code one

- A model or effort the person names for a task wins for that task.
- Else the person's rule in notes/agents.md or `acpmux defaults`.
- Else pass no `--model` and no `--effort`: the agent's own default
  applies, and the vendor keeps it current. When you must name a family,
  use the agent's alias (Claude takes `opus`, `sonnet`, `fable`;
  acpmux takes `claude/opus`), not a dated id.
- Read the current list before you name an id: `acpmux daemon models`
  (all agents), `claude --help` (aliases), `codex` config `model`,
  `agy models`, `opencode models`, `cursor-agent --list-models`,
  `pi --list-models`.
- When an agent refuses a model (unknown, retired, not on the plan), say
  so in one line, start it on its default, and ask the person which model
  replaces the old one. Update notes/agents.md and `acpmux defaults`.
- When a newer model of the same family shows up in a list and the
  person's rule names an older id, tell the person once and ask: reply
  `move to <new id>` or `keep <old id>`.

## 2. Approval levels: the person picks, once per agent

Each agent has three levels. The names below were checked on 2026-12-03
(claude 2.1.335, codex-cli 0.174.0, agy 1.5.23, opencode 2.4.3).

| Agent | Asks before actions | Auto (a classifier or reviewer approves safe steps) | Skips every prompt |
|---|---|---|---|
| Claude Code | `--permission-mode manual`, or `acceptEdits` (edits run, commands ask) | `--permission-mode auto` | `--dangerously-skip-permissions` (or `--permission-mode bypassPermissions`) |
| Codex | `-a on-request -s workspace-write` (interactive `codex`; `codex exec` takes no `-a` and never asks, so give it `-s read-only` or `-s workspace-write`) | `--approve-for-me` | `--yolo` (a hidden alias of `--dangerously-bypass-approvals-and-sandbox`) |
| Antigravity (`agy`) | its default, or `--mode accept-edits` | `--mode auto` | `--dangerously-skip-permissions` |
| OpenCode | its default | none | `--auto` (approves every permission its config does not deny) |
| Cursor's CLI | its default, or `--sandbox enabled` | `--auto-review` | `-f` / `--force` (alias `--yolo`) |
| An agent chat in cmux | `permissions.<family>=ask`, or `standard` (the agent's own start mode; Claude Code's asks) | `--mode auto` on each chat, with the answer kept in notes/agents.md (the setting has no auto value; cmux can refuse the mode, then say so) | `permissions.<family>=yolo` (full access) |

Rules:

- Ask once per agent the person uses, before its first unattended task,
  in one self-contained line that names the level it runs at now and
  every option in full. Example: "Claude Code chats start with every
  prompt skipped (your cmux setting). Reply `keep skip all`, `auto` (a
  classifier approves safe steps and asks on risky ones) or `ask me` (it
  waits for your OK on edits and commands)."
- Until the person answers: an agent chat in cmux starts at the level
  the person or their administrator set in cmux (Settings, or `acpmux
  config`); pass no `--mode` or `--policy` over it. A terminal agent starts
  with no approval flag, at its own default. Never choose a level above
  these yourself.
- Save the answer in notes/agents.md. For agent chats: when the answer is
  the level chats start in now, write nothing more, so the person's
  Settings keep applying. Else write `acpmux config --set
  permissions.<family>=ask|standard|yolo` and tell the person in one line
  that this agent's chats no longer follow the Settings value. An `auto`
  answer has no setting value: pass `--mode auto` on each of its chats.
  Use exactly that level every time. Never go above it, even when a task would be faster. A one-task
  exception needs the person's words for that task.
- Whatever the level, the person's other rules (landing, outside
  actions) still hold.

## 3. Stale flags: check, then fix your notes

- Before the first use of a flag in a day, or after an agent update,
  check it: `<cli> --help` (Codex hides `--yolo` from its help; check
  `--dangerously-bypass-approvals-and-sandbox` there instead).
- When a flag is gone or renamed, or the CLI prints a deprecation
  warning: use the new spelling, fix the row in notes/agents.md, date it,
  and tell the person in one line (for example: "Codex renamed
  `--old-flag` to `--new-flag`; I use the new one.").
- When the meaning changed (for example "auto" now skips more prompts than
  before), do not map it yourself: ask the person again which level they
  want.
