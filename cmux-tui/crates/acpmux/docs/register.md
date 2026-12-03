# Register a chat cmux did not start

A Claude Code chat that `cmux agent` did not start (the Claude desktop app's Code tab, a terminal
`claude`) has no name other sessions can message. A send to it fails with `no session matches`.
`cmux agent register` gives it one. macOS only.

## The one step

In the chat's own shell (ask the chat: "run `cmux agent register desktop-zoe`"):

```bash
cmux agent register              # what is this shell, and which name does it propose?
cmux agent register desktop-zoe  # register it
```

The answer says how others reach it, and a message from acpmux arrives in the chat with its
address. From any machine that peers this one:

```bash
cmux agent send --no-wait build-mac/desktop-zoe 'Merged #812'
```

A message sent while the chat is not running waits and is tried again (`cmux agent send --status`).

## Keep the name across restarts

A registration is good for one Claude Code process: a restarted chat has a new messaging token,
and its name stops answering. The renew hook hands the new token over at every session start,
so the name keeps working after any restart that resumes the conversation. The person installs
it once, in a terminal:

```bash
cmux agent register --install-hook
```

It shows the entry it adds to Claude Code's `settings.json` (`hooks.SessionStart` and
`hooks.Stop`, running `cmux agent register --renew`), asks before writing, and keeps a copy of the
file as it was. Run from an agent's shell it only prints the entry and writes nothing: Claude
Code's settings are the person's to change. Without the hook, run `cmux agent register NAME` in
the chat again after it restarts.

## See what is registered

```bash
cmux agent register --list
```

Each registered chat on this machine, whether it answers now, why not when it does not, and
whether the renew hook is installed.

## When a message says to run `--code`

When something other than the chat itself runs `cmux agent register NAME` (a script the chat
started), the chat is asked first: a message from acpmux arrives in it naming the process that
asked, with one command to run, `cmux agent register NAME --code CODE`, good for ten minutes. A
chat that did not ask ignores it.

## What does not register

- A Codex desktop thread: nothing ties a shell to its thread. Start Codex with
  `cmux agent new -m codex -n NAME` and it has a name from the start.
- A session `cmux agent` started: it has a name already (`cmux agent ls` shows it).
- A brand-new chat before its first turn: it has no transcript yet. Register after the first turn.

What the daemon proves before it registers anything: [address-book.md](address-book.md).
