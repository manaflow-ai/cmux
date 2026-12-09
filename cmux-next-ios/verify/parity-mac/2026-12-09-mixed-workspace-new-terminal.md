# Mixed workspaces: a split, tab or New Tab page terminal from another computer's tab starts on that computer, and a Space on another computer marks the rows that are not on it

- Section: Spaces
- Mac sends: `create-terminal {detached, terminal_id}` on the tab's own computer and `new-remote-terminal-tab` on the workspace's (with `split`, `remote-terminal-tab-split-v1`, the split shows before that computer answers); the row mark is drawn from the Mac's personal Space computer
- Phone: none
- State: exception (Mac-only for now)
- Notes: The phone shows remote-terminal tabs as the daemon lists them but makes no new terminal of another computer in a workspace, and has no Space computer yet (2026-12-08-remote-spaces.md). New Chat beside another computer's terminal in a workspace of this Mac is refused on the Mac until a chat reference tab exists; the phone has no such entry point. Follow-up: the phone's new terminal from a remote-terminal tab asks that tab's computer, with the same "not connected" refusal.
