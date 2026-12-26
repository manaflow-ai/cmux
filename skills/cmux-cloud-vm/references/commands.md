# cmux Cloud CLI reference

What runs from the Mac today. The Swift `cmux vm …` family and its `cmux cloud` alias
were removed, and so were the app's machine actions. Today's `cmux vm` calls the cmux VM
API with an API key and no app; see [headless.md](headless.md).

## Conventions

- **Requires** the cmux app running on the Mac and a signed-in account.
- **Discover** with `cmux action list --category cloud --available` and
  `cmux action describe "<cli name>"`.
- **Exit codes:** `0` success, `1` action failure, `2` usage, `3` app unreachable.

## Chats on a Cloud machine

```bash
cmux chat --on here --harness claude --prompt '…' --wait --json   # start here; reply and session_id
cmux chat move SESSION_ID --on cloud --json                       # move it to a Cloud machine
cmux chat move SESSION_ID --on local                              # bring it back
```

`cmux chat send` does not reach a chat in Cloud yet: the person sends it more work in the app.

## Account and diagnostics

```bash
cmux login
cmux logout
cmux cloud team-picker
cmux cloud diagnostics
cmux cloud open-mobile-pairing
```

## Secrets a machine may ask for

```bash
cmux cloud secret set NAME [--repo OWNER/NAME]
cmux cloud secret ls
```

## SSH remotes

`cmux remote connect|new-workspace|reconnect|disconnect|install|forget|open-terminal-here` are the
app's actions for cmux-tui on an SSH host. `cmux action describe "remote connect"`
lists its arguments (destination, session, binary, state directory).

## Inside a machine

The machine's own `cmux` speaks the cmux-tui resource grammar (`cmux workspace …`,
`cmux pane …`, `cmux tab …`, `cmux terminal …`) plus guest verbs: `self`, `auth
status`, `coderouter`, `agent`, `env`, `layout export|apply`, `notify`, `open-url`
and `vm ls`. See [guest operations](guest.md).
