# Annotations in the diff viewer (select code, Add to chat, optional comment, joins the chat's annotations chip)

- Section: Viewers
- Mac sends: nothing new to the daemon; the diff page hands each annotation to the chat that owns the tab, and the chat sends it in the same `# Response annotations:` block, with the file, its lines and the side (old or new)
- Phone: none yet; the phone has no diff viewer annotations, and a prompt sent from the Mac shows the block as plain text
- State: missing
- Notes: the chat's draft is the one store; the diff page shows the chat's list as numbered markers
