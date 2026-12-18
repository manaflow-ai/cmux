# Option-Command-U toggles unread on the active tab only (the pane's ring follows that tab)

- Section: Notifications
- Mac sends: `tab.update {marked_unread}` for the active tab (serialized per tab), or `ack-tab-notifications` / `tab.update` on the tab's own daemon when reading it; never a workspace-wide read
- Phone: no keyboard shortcut; a tab's unread mark from the Mac shows on the phone as the tab's unread dot (same `marked_unread` field)
- State: not from a phone
- Notes: a Mac keyboard shortcut; the phone has no hardware-key binding for it. The state it writes is the tab record the phone already reads.
