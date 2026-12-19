# SSH peer Full access grant

- Section: Agent chats / machine permissions
- Mac sends: a keyed SSH peer chat stays in Ask until the Mac app's owner authenticates locally and grants Full access for that machine's current daemon run; the grant resets when the daemon run changes
- Phone: no corresponding control
- State: not from a phone
- Notes: This is macOS-only machine chrome and local owner authentication. The grant is held in the Mac app's in-memory SSH key state and cannot be issued by a phone or a remote WebSocket.
