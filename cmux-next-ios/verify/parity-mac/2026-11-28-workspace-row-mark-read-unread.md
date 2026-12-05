# Workspace row menu: Mark as Read or Mark as Unread right after Pin

- Section: Sidebar
- Mac sends: the same `ack-tab-notifications` on unread tabs + `set-workspace-metadata {marked_unread}` (and `tab.update {marked_unread: false}` for a tab marked unread by hand) as the existing Mark Workspace as Read / Unread rows
- Phone: row menu > **Options** > **Mark Workspace as Read / Unread** (the existing row, `parity-mac.md` "Mark Workspace as Read / Unread")
- State: works
- Notes: https://github.com/manaflow-ai/cmux/issues/44931. Only where the Mac shows the rows changes (top level after Pin, one of the two by the row's dot). The rows show no key: Option-Command-U toggles the active tab only (`2026-12-03-toggle-unread-active-tab.md`).
