# Jump to Latest Unread lands where the blue dot shows (tabs marked unread and agent requests too; pinned rows show the dot)

- Section: Notifications
- Mac sends: none (the Mac picks from its daemon tree: unread notification markers, `extra.marked_unread`, tab-attention-v1)
- Phone: Workspaces palette "Jump to Latest Unread" (`LiveTabAttention.latestUnread`), notification markers only
- State: partial
- Notes: The Mac's ⇧⌘U picks from every place its sidebar draws a blue dot. The phone still jumps by notification markers only, so a tab marked unread or an agent's request is not a place the phone's jump reaches. The phone's tree already carries those fields; extending `latestUnread` to them is the follow-up.
