---
name: cmux-cloud-vm
description: "Run an agent chat on a cmux Cloud machine by moving it there (`cmux chat move SESSION_ID --on cloud`), use the cmux VM API with no app (provision, exec, pause, delete), and drive a machine's own cmux-tui session from inside it. Use for cmux machine/vm/cloud tasks; backend implementation belongs to cmux-backend."
---

# cmux Cloud machines

Use this skill when a task involves a cmux Cloud machine. Machine terminals persist
when panes close or the Mac disconnects.

The Swift CLI's `cmux vm …` family (route, run, agent, dev, push, pull, tree, open
and the rest) was removed. What works now:

| Where | What works |
| --- | --- |
| Mac, app running | start a chat here and move it to Cloud with `cmux chat move SESSION_ID --on cloud` (below); `cmux login`, `cmux cloud diagnostics`, `cmux cloud team-picker` |
| No app (CI, a headless agent) | `cmux machine` (`new`, `show`, `exec`, `pause`, `resume`, `rm` and more; `cmux vm` is its old name) against the cmux VM API with an API key: [provision, run, pause, delete](references/headless.md) |
| Inside a machine | the machine's `cmux`, a guest adapter over its cmux-tui daemon: the resource grammar (`cmux workspace list`, `cmux terminal current screen read`) plus guest verbs (`cmux self`, `cmux coderouter`, `cmux env`, `cmux layout`, `cmux notify`, `cmux open-url`) |

## Run a chat on a Cloud machine

```sh
cmux chat --on here --harness claude --prompt 'Summarize README.md' --wait --json   # reply and session_id
cmux chat move SESSION_ID --on cloud --json                                         # answers `moved`
cmux chat move SESSION_ID --on local                                                # back to this Mac
```

The first command starts the chat in the folder you run it in. The move prepares a
machine and takes the chat's folder along; the same `session_id` brings it back.
Once it is in Cloud, the person sends it more work in the cmux app: `cmux chat send` does
not reach a chat in Cloud yet. A person can also start one in the app: File > New Cloud Chat. If a step is refused, its message says
what is missing; `cmux cloud diagnostics` says more. `cmux chat --help` and
`cmux chat move --help` have every flag.

A Cloud machine costs money while it runs. It pauses by itself when it is idle, and a
paused machine still pays for its disk. Older machines can be paused and deleted in
Settings > Cloud > Machines; the ones these chats use have no Pause or Delete yet.

## What the app has no command for

The app's `cmux cloud` actions that made, listed, opened, paused, resized, forked or
removed a machine, ran commands on it, or moved files and ports have no handler in the app
now and answer an error. Do not plan a task around them. `cmux action list --category
cloud --available` lists the ones that run.

## Work inside a machine

In a terminal on the machine, or as an agent in a chat there, use the machine's own `cmux`. `current` selectors address the
session's active terminal, pane and workspace; use `$CMUX_TUI_TERMINAL_ID` for the
caller's own terminal:

```sh
cmux self --json
cmux workspace list
cmux pane current split --right
cmux terminal term_… write --text $'bun test\n'
cmux terminal term_… screen wait --pattern 'pass|fail' --timeout-ms 600000
cmux terminal term_… screen read
cmux notify --title "Tests done" --body "see the tests tab"
```

Read [guest operations](references/guest.md) for guest auth, CodeRouter, layouts,
computer use on the machine's desktop (`agent-desktop`, baked into every desktop
image) and browser authentication. The machine's `cmux --help` is authoritative.

## Constraints that apply throughout

- Provisioning, forking, restoring, resizing and killing machines need the user's
  authorization for the target and effect; retain authorization already given. Do not
  kill machines to make capacity.
- Keep account and upstream tokens on the host. Do not copy the user's credentials
  into a machine unless requested. Secret values do not belong in layout JSON, logs or
  command arguments.
- App actions can change focus. Prefer working inside the machine's session, which
  does not move the Mac's focus.

## Old `vm` verbs

The Swift `cmux vm …` family is gone; today's `cmux machine` (old name `cmux vm`) is
the API client in [headless.md](references/headless.md).

## Read only the relevant detail

- [Without the app](references/headless.md): `cmux machine` with an API key, from provision to delete.
- [Workflow recipes](references/agent-workflows.md): the supported paths for common tasks.
- [Command reference](references/commands.md): the cloud commands that run from the Mac.
- [Guest operations](references/guest.md): inside-machine grammar, CodeRouter, desktop computer use (`agent-desktop`), notifications.
- [Local workspace rules](../cmux-workspace/SKILL.md): presenting work without disrupting the caller.
