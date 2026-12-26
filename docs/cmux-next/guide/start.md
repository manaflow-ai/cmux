# Start here

From nothing to a working agent on cmux Cloud, five ways: in the app, from the CLI, by pointing an agent at one URL, through Chief, and from your phone.

This page takes you from nothing to an agent that works for you on a cmux Cloud machine. Pick the way in that fits you. Each one ends at the same place: a chat that replies, on a machine that keeps going after you close the lid.

> cmux-next is in preview. The app needs a Mac today. A Cloud machine costs money while it runs and pauses by itself when it is idle; a paused machine still pays for its disk. Plans and credits says how billing works.

## Choose your way in

- New to cmux or agents: use In the app. Home and Chief explain each step and show the one card you need when something is missing.
- Comfortable in a terminal: use From the CLI. The commands are short, repeatable, and print a session_id you can use from another terminal.
- Have an agent working for you already: use Point an agent at this page. The Markdown copy gives it the same sequence without requiring a person to translate the UI.
- Starting away from your desk: set up the Mac first, then use From your phone. Pairing is the only phone setup; the working check is a message sent from the iPhone and answered in the same chat.
- Building a team or an integration: start with Cloud machines, Machines, and MCP. They explain machine state, repeatable repository setup, and the protocol surfaces behind the app.

## Know when you are ready

You are set up when the chat runs in Cloud and answers the next message you send it there. Save its session_id: it moves the chat to Cloud and back.

## Point an agent at this page

The shortest way in. Paste this one line into Claude Code, Codex or any coding agent on your Mac, opened on the folder you want to work on. The link is this page as plain Markdown, in the cmux repository, so any agent can read it without signing in. The agent reads it and does the rest. It stops only for what you must do yourself: the browser sign-ins and your OK for a machine that costs money.

```text
Set me up with cmux Cloud: https://raw.githubusercontent.com/manaflow-ai/cmux/feat-cmux-next/docs/cmux-next/start.md (follow its "If you are an agent" steps on this Mac, and tell me only what I must do myself)
```

## If you are an agent

A person asked you to set up cmux and cmux Cloud for them. Do these steps in order, on their Mac, in the folder they started you in. They need a Mac. On Linux, `curl -fsSL https://cmux.com/tui/install.sh | sh` installs the cmux CLI, but no command there starts a Cloud chat today: tell the person so and stop.

1. Install. If ~/Applications/cmux NEXT DEV.app is missing, run `curl -fsSL -o /tmp/update-dev-daily.sh https://raw.githubusercontent.com/manaflow-ai/cmux/feat-cmux-next/scripts/cmux-next/update-dev-daily.sh` and then `bash /tmp/update-dev-daily.sh`. Run `open "$HOME/Applications/cmux NEXT DEV.app"`. Run every cmux command below with the CLI inside that app, "$HOME/Applications/cmux NEXT DEV.app/Contents/Resources/bin/cmux", not another cmux on PATH. Repeat `cmux whoami` every few seconds, for up to a minute, until it answers: then the app is up.
2. Set up this Mac. Run `cmux setup local` and `cmux setup harness`. Each prints what it found. If one names a sign-in only the person can do, tell them which and go on.
3. Sign in. If `cmux whoami` shows no account, run `cmux login` and tell the person to finish it in the browser. Repeat `cmux whoami` every 10 seconds, for up to 5 minutes, until it names their account.
4. Start an agent and move it to a Cloud machine. Tell the person first that a Cloud machine costs money while it runs, and wait for their OK. In the folder they started you in, run `cmux chat --on here --harness claude --prompt 'Say hello in one sentence.' --wait --json`: it prints the first reply and the chat's session_id. Then run `cmux chat move SESSION_ID --on cloud --json`: it prepares a machine, moves the chat there and answers `moved`.
5. If a command is refused, tell the person what its message says is missing, wait for them to say it is done, and run the same command again. `cmux cloud diagnostics` says what is wrong when the message does not.
6. Show it works. Give the person the reply text and the session_id, and tell them how many seconds each step took. More work goes to that chat in the cmux app, where the person opens it and types: `cmux chat send` does not reach a chat in Cloud yet.
7. Say how to stop paying. The machine pauses by itself when it is idle, and a paused machine still pays for its disk. `cmux chat move SESSION_ID --on local` brings the chat back to this Mac. There is no Pause or Delete button for this machine yet: say so plainly. Only older machines have both, in Settings > Cloud > Machines.

Rules for the agent: never type a password or a payment detail; never buy a plan or click a card that costs money for the person; if a step fails, show its error and the command to retry, and do not guess. `cmux setup list` names every other setup task, each with its own prompt.

## In the app

1. Install cmux NEXT and open it (Getting started has the two builds).
2. Sign in to cmux in Settings > Accounts. The sign-in finishes in your browser.
3. Choose File > New Cloud Chat, or run New Cloud Chat from the command palette (Cmd+Shift+P).
4. Type what you want done and press Return. cmux prepares a machine, shows its progress in the chat, and the agent replies there.

If cmux needs something first (a Cloud plan, a model connection, GitHub), the chat shows a card that names the one thing to do. Do it and the same chat goes on.

## From the CLI

In any terminal inside cmux (install cmux NEXT first: Getting started has the two builds). The first command finishes in your browser; run the second until it prints your account. The third starts a chat in this folder, waits for its first reply and prints it with the chat's session_id. The fourth moves that chat to a Cloud machine.

```bash
cmux login
cmux whoami
cmux chat --on here --harness claude --prompt 'Say hello in one sentence.' --wait --json
cmux chat move SESSION_ID --on cloud
```

If a command is refused, do the one thing its message names and run the same command again. When the message does not say what is wrong, this does:

```bash
cmux cloud diagnostics
```

Send it more work in the cmux app: cmux chat send does not reach a chat in Cloud yet. The machine pauses by itself when it is idle. Bring the chat back to this Mac when you are done:

```bash
cmux chat move SESSION_ID --on local
```

## Through Chief

Open Home and paste this to Chief, with HARNESS changed to claude or codex. Chief runs each step, shows you the reply, and asks before anything that costs money.

```text
Start me a chat on cmux Cloud and show me it works: run `cmux whoami`; if I am signed out, run `cmux login` and wait while I finish it in the browser. Then run `cmux chat --on here --harness HARNESS --prompt 'Say hello in one sentence.' --wait --json` (HARNESS is claude or codex) and show me its reply. Tell me a Cloud machine costs money while it runs and wait for my OK, then run `cmux chat move SESSION_ID --on cloud --json` with the answer's session_id, and tell me to open that chat in the cmux app and send it one message: it answers from Cloud. If a step is refused for a model connection, run `cmux cloud connections`: when none of them serves Cloud, open `cmux://settings/cloud/claude` (Settings > Cloud; `/cloud/chatgpt` or `/cloud/api-key` for those), or use `cmux cloud connect chatgpt` (I open its link in a browser on this Mac); not `cmux accounts`, which is CodeRouter. Then run that step again. If it is refused for a Cloud plan or GitHub, tell me the one card or Settings page that fixes it and run it again once I have. Tell me how long each step took, that the machine pauses by itself when it is idle, and that `cmux chat move SESSION_ID --on local` brings the chat back.
```

## From your phone

Open the chats on your Mac from an iPhone, Cloud chats included, and keep them going: read the history, send a message, stop a turn. The phone reaches them through your Mac, so the Mac stays on and signed in. The iPhone app is in beta. Paste this into Chief or any agent chat in cmux on your Mac.

```text
Set up the cmux iPhone app with this Mac and get me to a working agent on it: run `cmux settings get mobile.allowIPhoneConnections` and `cmux cloud open-mobile-pairing` (it opens Settings > Accounts > iPhone). iPhone connections are on by default; if they are off, tell me to turn them on there (only I can). Then tell me to install cmux on my iPhone and sign in there with the same cmux account: this Mac shows up on the phone by itself, and I allow the phone on this Mac when it asks. When I say the phone is paired, run `cmux chat --on here --harness claude --prompt 'Say hello in one sentence.' --wait --json`, show me its reply, and tell me to open that chat on the phone and send it one message. Then read the chat and show me the agent's answer to what I sent.
```

The phone is working when the message you sent from it gets an answer in that chat.

## Keep going

- Move a chat you already have to Cloud with cmux chat move SESSION_ID --on cloud, and bring it back with cmux chat move SESSION_ID --on local.
- Run cmux setup list for every setup task: trust a folder, add another machine, connect GitHub, turn on Computer Use.
- Stuck or slow? Run cmux cloud diagnostics, then cmux acp machine status. Read the named machine and next action before retrying.

- [Getting started with cmux-next](getting-started.md)
- [Cloud machines](cloud.md)
- [Home and Chief](home-and-chief.md)
- [Plans and credits](plans.md)
- [Machines](machines.md)
- [MCP server](mcp.md)
- [Network requirements for the iPhone app](network-requirements.md)
