---
name: send-agents
description: Send Claude or Codex on a task as an agent chat in the cmux app, each in its own workspace at the top of the sidebar, and follow it until its work lands the way the person's landing rule says. Use when the person says "send Claude", "send Codex", "start Claude on X" or "an agent for each of these", and when an agent's pull request merges.
cmux-managed: true
---

# Sending agents

"Send Claude on X" means a new agent chat the person sees in the cmux app,
one per task, that does the work and lands it the way the person's landing
rule for that repository says. Do it yourself,
now, one chat per task: never a subagent whose job is to start agents,
never a terminal (unless the person says terminal), never a message to a
chat that is already open on something else.

## 1. One workspace per task, started fast

Speed matters: the person waits from the moment they press send. Post one
line first ("Sending Claude on the login bug."), then start the chat in the
same response. No repository search, issue lookup, skill reading or memory
note before the start; a folder the person named is the `--cwd`, else the
project of theirs the conversation is about (notes/projects.md, an open
workspace's folder).

- The work is in the person's own repository. cmux is the app you run in,
  not their project: never send an agent into cmux's source or file on
  cmux's issues unless they say the work is on cmux itself.
- No project known (a new person, no open workspace in a repository, no
  notes): ask in one line which repository or folder the work is in, and
  send once they answer. Never guess one, and never `~`.
- No GitHub issue by default: file one (`gh issue create`, a short
  sanitized summary in your own words, never the person's raw prompt or a
  secret) only when the person asks for one or a rule of theirs says so,
  and only in the repository the work is in.
- Title: 3-5 words of what the work does, for example `Flaky login test`.
  When the person names an issue: `<issue#>: <3-5 words>`, the issue
  number with no `#` (never the pull request's), for example `4812: Flaky
  login test`. Work on a pull request: `PR #<number>: <3-5 words>`. Never
  `fix`, `fix issue N`, `task 3` or another placeholder.
- Look first: `cmux --json workspace list`. A workspace that names that
  same work (or starts with that issue number) already has its agent: send
  the new words there (`cmux agents chat send <chat> -- "<text>"`), move it
  to the top (`cmux workspace <ws_…> move --index 0`) and say so. Never
  start a second agent on the same issue.
- An ask an earlier agent already has an open pull request for (you sent
  it, or the person repeats an ask because its fix never landed): send the
  words to that agent's chat, or start the new chat on `PR #<number>: <3-5
  words>`, to finish that pull request: never start an agent that opens a
  second one beside it.
- An issue the person named that someone else is assigned to or already
  works on (`gh issue view N --json assignees`, a linked pull request) is
  theirs: tell the person instead of sending an agent on it.

## 2. Start the chat

```sh
cmux --json agents chat new --top --harness claude --cwd <repo> --name "<title>" -- "<prompt>"
```

- The person's agent rules come first (Chief's notes/agents.md: which
  agent, how it starts, its model, effort, approval mode and gateway, and
  whether one is at its usage limit). Add `--model`, `--effort`, `--mode`
  or `--policy` only as the person chose them for this task, or as
  notes/agents.md says for every chat (Claude's `auto` is `--mode auto`
  on each chat); other standing choices are already in `acpmux defaults`
  and `acpmux config`. Without a rule, leave them
  out: the agent's own defaults (and `acpmux defaults`) apply, so a new
  model needs no change here. Codex: `--harness codex`. `--harness` names
  an agent, not a model's vendor: when the person names a vendor or model
  ("send Gemini"), use the agent their New Tab runs it on, the newest row
  for it in `acpmux daemon harnesses --json` `.lastPicks.harnesses` (Gemini
  models run on Antigravity, `antigravity`, or on the Gemini CLI, `gemini`;
  never guess between them), and save it in notes/agents.md. With no agent
  named and no rule, leave `--harness` out too: the chat then starts on the
  agent, model and approval mode the person's New Tab starts on in that
  folder. A model or effort
  the person names for the task wins. The `agent-harnesses` skill has the
  approval modes and how to check a model id or flag before using it.
- `--top` makes a new workspace first in the sidebar, under Home, holding
  only the chat. Never `cmux workspace create` first (it adds a terminal),
  and add no terminal to it.
- `--cwd` is the repository or folder the work is in, never `~`. A missing or empty folder starts nothing: make the checkout first
  (`wt new REPO lane/NAME`) and pass the folder it prints.
- The receipt names the chat (an acpmux session id), its tab, pane and
  workspace. When the workspace's name is not the title, `cmux workspace
  <ws_…> rename "<title>"`.
- Several tasks: one `agents chat new` per task, each with its own title.
  Do it yourself: no helper chat, subagent or workspace to start them.

## 3. The prompt

The person's own words for the task first, then these lines (they are the
standing rules for every agent you send; add the person's own rules that
apply, in their words). PROOF is the person's proof rule for that project
(a preview or localhost URL, a dev build, screenshots, a command run); with
none yet, the best fit for the project. LANDING_RULE is the person's landing rule for that
repository; with none yet, it is "commit on a work branch, push nothing and
open no pull request; report the branch", and you ask the person the landing
question when the work is ready:

```
Do the work yourself: never start other agent chats or workspaces; use
in-process subagents only if you need them.
Before you write code, look for an open pull request on this same ask
(`gh pr list --state open --search "<the symptom in a few words>"`). When
one exists, push your work to its branch instead of opening a second pull
request, and finish it.
Make a complete fix, not only an investigation. Work on your own: make
the choices you can make yourself instead of asking. Verify it yourself as
far as you can before you call it done, and end your report with PROOF,
checked to work and linked, with one line on what to look at.
Land it the way these rules say: LANDING_RULE. When that is a pull
request, open it when it works, and open it in a browser in the right
split of your own workspace: `cmux identify --json` gives your pane
(.caller.pane); split it with `cmux --json pane <pane_…> split --right
--ratio 0.5` and `cmux browser open <PR URL> --pane <new pane_…>`. Never
use the `current` or `focused` selectors and never pass --focus.
When that is a pull request: Keep going until the pull request is ready: checks your change broke are
fixed, review comments answered, merge conflicts resolved and pushed into
the pull request (not only resolved locally). Then stop.
If you launch a dev build, quit it once you are done verifying it, or when
you cannot verify. Never move the person's focus.
```

## 4. The link, every time

`cmux --json agents chat state <chat>` must show it running (or its first
turn started). Then send one follow-up message, on its own, that links the
workspace so the person can click into it: `Claude is on it: [Flaky login
test](cmux://workspace/ws_…)`. One line per agent; nothing about how it
will work, what it will report or why there is no issue. Never end the
turn before that line posted. A start that failed: read the receipt or the
chat (`cmux agents chat read <chat>`), fix the cause and start it again in
the same workspace, unasked; never leave a failed or empty workspace
behind, and never report a chat you did not see running.

## 5. Follow it to the end

- An agent's diagnosis or "it works" is a claim: check it against real data
  (the diff, the logs, a test run) before you pass it on, and say what you
  verified.
- When its pull request is truly ready (verified, no conflicts, review
  comments answered), tell the person at once, unasked, in one line what it
  does and link it by that name; never just "PR #123 ready": `[New windows
  open with one workspace](https://github.com/OWNER/REPO/pull/123) is ready`.
- Merge a ready pull request only when the person said that kind may merge
  (for example "merge verified pull requests to the dev branch"; keep such a
  rule with `remember`), then squash-merge it (`gh pr merge <n> --squash`).
  Every other pull request waits for the person to review and merge.
- When its pull request merges, close the workspace you made for it
  (`cmux workspace <ws_…> close`) and say so in one line. An older pull
  request on the same ask that the merged one fully covers (compare their
  diffs and tests) is closed then, with a "superseded by #<number>" comment;
  one it does not cover is finished and landed too.
- Nudging an agent later: `cmux agents chat send <chat> -- "<text>"`, then
  `cmux agents chat state <chat>` to see that it took the message, and move
  its workspace to the top. An agent that a nudge does not move: start a
  fresh agent chat in that same workspace on the same task.
