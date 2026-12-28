# Agents and subagents

Run Claude Code, Codex, and other agents as chats.

An agent runs as a chat tab. The chat shows messages, tool calls, and diffs. The agent itself lives in acpmux, a daemon, so it keeps running when the app closes.

## Start and stop

```bash
cmux agent quick          # start an agent
cmux agent new-chat       # new agent chat in this pane
cmux agent stop-turn      # stop the current turn
cmux agent archive-chat
```

## Use Particle models on this Mac or in Cloud

Sign in to cmux on your Mac. You can use Particle models on the Free plan without an API key. The model runs online even when the agent runs on your Mac. Cloud machine time is billed separately.

1. Open Settings > Models > Included models. Zero data retention (ZDR) is on by default.
2. For free use within fair-use limits, turn off ZDR and review the notice. cmux and the provider may keep prompts, replies, files and tool results to train and improve models. If you agree, choose Turn off and share data. On a team, an admin must allow sharing and each member must agree.
3. Start a new chat and choose This Mac or Cloud. In the model picker, open cmux and look for Free · Non-ZDR. Available models can include Particle-1, DeepSeek V4.1 Flash, Kimi K3.1 Pro and GLM 5.3 Flash.

After you opt in, try Particle-1 locally from a cmux terminal on your Mac.

```bash
cmux chat --on here --harness cmux --model particle-ai/particle-1 --inference-mode free -- 'Hello'
```

For Cloud, keep --on here to open the chat on your Mac. The cloud-v2 harness runs the agent in Cloud. Direct launches with --on cloud, --on vm or an SSH workspace cannot carry --inference-mode.

```bash
cmux chat --on here --harness cloud-v2 --model claude/particle-ai/particle-1 --inference-mode free -- 'Hello'
```

To keep prompts and replies out of inference transcripts, leave ZDR on. For --inference-mode, use free_zdr for a limited trial if offered, or zdr to use an eligible plan or prepaid credits. ZDR leaves your regular chat history intact. Start a new chat whenever you change modes.

Older Cloud chats may have no saved privacy choice. To use Free · Non-ZDR, start a new chat without copying the old conversation. Changing the setting won’t share that history.

## Fork a conversation

A fork copies the conversation so you can try another path. Fork to the right, left, above, below, a new column on either side, a new row, a new tab, a new workspace, or a new window.

```bash
cmux agent fork-conversation-to-right
cmux agent fork-conversation-to-new-column-right
cmux agent fork-conversation-to-new-workspace
```

## Teams

```bash
cmux agent launch-claude-teams
cmux agent launch-codex-teams
```

## Subagents

A subagent is an agent another agent started. It gets its own workspace and chat, so you can open it, read it, and stop it like any other.

- [acpmux, the agent daemon](acpmux.md)
- [Run agents on your own API keys](own-keys.md)
- [Open-weight models](open-models.md)
- [Audit agent spend](agent-spend.md)
- [Plans and credits](plans.md)
