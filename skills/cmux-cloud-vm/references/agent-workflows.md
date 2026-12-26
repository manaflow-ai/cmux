# Agent workflows on cmux Cloud machines

Use the matching recipe after target and capacity authorization in [the skill](../SKILL.md).

Every recipe runs inside a machine with its own `cmux`: in a terminal there, or as the
agent of a chat that was moved there with `cmux chat move SESSION_ID --on cloud`
([command reference](commands.md)).

## 1. Set up a project workspace

```bash
cmux env set --from-file .env.cloud               # secrets stay on the machine, out of the layout
cat > /tmp/app-layout.json <<'JSON'
{"name":"app","cwd":"work/app","layout":{"direction":"horizontal","split":0.6,"children":[
  {"pane":{"surfaces":[{"type":"terminal","name":"claude","command":"claude"}]}},
  {"pane":{"surfaces":[{"type":"terminal","name":"dev","command":"bun run dev"},{"type":"browser","url":"http://localhost:3000"}]}}]}}
JSON
cmux layout apply --name app /tmp/app-layout.json --json
cmux terminal list
cmux terminal term_… screen wait --pattern 'localhost:3000' --timeout-ms 120000
cmux notify --title "Workspace ready: app" --body "open the app workspace on this machine"
```

`cmux layout export --workspace <ws>` prints the same document for reuse. `layout apply`
builds a new or empty workspace; it does not rearrange an occupied one.

Getting code onto the machine has no cmux verb now: clone on the machine
(`git clone https://github.com/org/repo work/repo`) or use git over its own
credentials. `vm push` and `git bundle` transfer through cmux were removed.

## 2. Run a command or agent and read the result

```bash
cmux workspace current run --name tests -- sh -c 'cd work/app && make test'
cmux terminal list                                      # find the new term_… id
cmux terminal term_… process wait --timeout-ms 900000   # exits 124 (timed_out: true) if it still runs
cmux terminal term_… output read > test.log             # the full output, not just the screen
```

`process wait` returns the exit status. Report the real outcome from it and the log;
a finished wait is not a passed test. `cmux agent claude --timeout 600 "fix the tests"`
runs an agent in the calling terminal until it exits (guest adapter verb).

## 3. Drive an interactive program headlessly

```bash
cmux terminal term_… write --text $'run the failing test again\n'
cmux terminal term_… screen wait --pattern 'passed|failed' --timeout-ms 300000
cmux terminal term_… screen read
cmux terminal term_… keys ctrl+c
```

No pane is attached and no Mac focus moves. `screen wait` exits 124 on timeout with its
result (`timed_out: true`), so branch on it rather than sleeping.

## 4. Agents on other machines

Inside a machine, `cmux self peers` lists the owner's other machines and their routes.

## 5. Desktop, browser and services

Shells on desktop machines get `DISPLAY=:1`. Drive the desktop from inside the
machine (for example `DISPLAY=:1 xdotool key ctrl+l`).

## 6. Showing the human

```bash
cmux notify --title "Review ready" --body "tests tab has the results"
```

`cmux notify` from a machine terminal appears on the Mac pane that shows that
terminal.

## 7. Cleanup etiquette

- Leaving a machine running for the user to inspect is fine; say so in your handoff.
- `cmux terminal term_… close` ends a terminal; `cmux workspace ws_… close` closes a
  workspace. Limit these to resources created for this task.
- Never delete a machine you didn't create without explicit user confirmation.
