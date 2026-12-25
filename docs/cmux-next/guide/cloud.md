# Cloud machines

Run workspaces on cloud machines.

A cloud machine is a remote computer that cmux sets up for you. Start a chat there, or move one over and bring it back.

## Pick the level you need

- One chat: use New Cloud Chat in the app or paste the setup prompt below into Chief. cmux prepares the machine and keeps the conversation in one place.
- From a terminal or another agent: start a chat in a folder on this Mac, then move it with cmux chat move. It keeps its session_id, so a script or another agent can continue the same work.
- Team and integration work: describe the checkout in .cmux/machine.toml, list secret names under [secrets], and store each value on your Mac with cmux cloud secret set (Secrets and the vault). Use MCP or acpmux when another client needs to drive the session.

## Paste this into your agent

Copy this into any agent chat in cmux, opened on the folder you want to work on. It signs you in, starts a chat in that folder and moves it to a Cloud machine. New to cmux? The prompt on Getting started installs it first.

```text
Get me working in cmux Cloud from this folder: run `cmux cloud diagnostics`; if it says I am signed out, run `cmux login` and tell me to finish it in the browser. Then run `cmux chat --on here --harness claude --prompt 'Say hello in one sentence.' --wait --json` in this folder and show me its reply. Tell me a Cloud machine costs money while it runs and wait for my OK, then run `cmux chat move SESSION_ID --on cloud --json` with the answer's session_id. Tell me the chat's session_id, and that `cmux chat move SESSION_ID --on local` brings it back to this Mac. If a step fails, show me its error and what it needs from me; never guess.
```

## Move a chat

Move a chat from this Mac to a Cloud machine, and bring it back. A move takes the chat's folder along.

```bash
cmux chat move SESSION_ID --on cloud
cmux chat move SESSION_ID --on local
```

## Stop paying

A Cloud machine costs money while it runs. It pauses by itself when it is idle, and your next message in its chat wakes it. A paused machine still pays for its disk.

Older machines are listed in Settings > Cloud > Machines, where you can pause or delete them. The machines that New Cloud Chat and cmux chat move use have no Pause or Delete button yet.

## Check and recover a session

A Cloud machine can be running while its chat is waiting, paused, or unreachable. Check the machine and the session separately so a network problem does not look like lost work.

```bash
cmux cloud diagnostics
cmux acp machine status
cmux acp ls
```

Use the machine or session id named by those commands when you retry.

> Running machines do not update themselves. New software reaches new machines first.

- [Machines](machines.md)
- [Remote machines and Tailscale](remote.md)
- [Secrets and the vault](vault.md)
- [Plans and credits](plans.md)
