# New terminals beside a Cloud chat open on its machine (New Terminal Tab on This Mac for one here)

- Section: Terminal
- Mac sends: the chat's machine's daemon `create-terminal {detached, cwd}`, then this Mac's `new-remote-terminal-tab`; `newTerminal.opensOnChatMachine` (on by default); New Terminal Tab on This Mac, `cmux tab new-terminal --on-this-mac`, `cmux tab new-local-terminal`
- Phone: a Cloud chat's terminal on the phone already runs on its machine (the phone has no terminal of its own device); the setting and the This Mac alternate have no phone meaning
- State: missing
- Notes: Leo, 2026-12-01: "a new terminal would be inside that VM". Not verified on the phone yet: the phone's New Terminal beside a Cloud chat needs the same machine pick (follow-up); a waking machine says "Waking <machine>" on the Mac.
