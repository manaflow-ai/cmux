# The unread bar in chats (`agentPane.debug.unreadBar`, the `unread-bar` experiment)

- Section: Agent chat
- Mac sends: nothing new; read state is the daemon's per-person seen cursor (acpmux `read_through`, `_acpmux/seen`), which the Mac moves only for rows on screen to a person who attends, and which every client reads.
- Phone: the conversation view's catch-up arrow ("Scroll to first unread message") jumps to the first unread message from the same cursor; no line is drawn and Jump to latest shows no arrivals count.
- State: partial
- Notes: Lawrence 2026-12-05 asked for prototypes of a "new" bar for Chief and every agent chat; the Mac shows five arms to pick from (Cmd-Shift-P "Unread Bar: ..."). The phone gets the picked arm's line and count once the pick is made, as a change of its own.
