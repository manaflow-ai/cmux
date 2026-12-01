# Menu bar item: chats by name and workspace, their state and place, and an optional CPU and memory readout

- Section: Mac chrome
- Mac sends: nothing new: the menu bar item reads the chats the sidebar lists (acpmux lanes) and words its rows in Rust (cmux-action-catalog `menu_bar_items`, `menu_bar_load_title`)
- Phone: —
- State: not from a phone
- Notes: Mac-only chrome: the macOS menu bar has no iPhone counterpart. The phone already lists the same chats by name, workspace and state in its own chat list and notifications. `app.menuBarLoad` (off by default) reads the Mac's own processor and memory, which the phone has no reason to show. Leo, 2026-12-01: "we need to be able to actually surface the names of the chats and/or workspaces".
