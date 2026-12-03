# Workspace row menu: Mark as Read or Mark as Unread right after Pin, with Toggle Unread's Option-Command-U

- Section: Sidebar
- Mac sends: the same `ack-tab-notifications` on unread tabs + `set-workspace-metadata {marked_unread}` (and `tab.update {marked_unread: false}` for a tab marked unread by hand) as the existing Mark Workspace as Read / Unread rows
- Phone: row menu > **Options** > **Mark Workspace as Read / Unread** (the existing row, `parity-mac.md` "Mark Workspace as Read / Unread")
- State: works
- Notes: https://github.com/manaflow-ai/cmux/issues/44931. Only where the Mac shows the rows changes (top level after Pin, one of the two by the row's dot) and the Mac's Option-Command-U key; a phone has no keyboard shortcut to match.
