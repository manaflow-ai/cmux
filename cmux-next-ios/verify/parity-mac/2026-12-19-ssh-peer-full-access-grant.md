# SSH peer Full access grant

- Section: Agent chats / machine permissions
- Mac sends: a chat on an SSH machine starts in Ask. After the Mac app's owner authenticates locally and grants Full access to that machine's current daemon run, each new chat there is raised to `approve-all` with a person-key proof over acpmux's own challenge (`agent-session-set-policy`); the grant ends when the daemon run or key changes
- Phone: no corresponding control
- State: not from a phone
- Notes: This is macOS-only machine chrome and local owner authentication. The grant and the person key live only in the Mac app's memory; a phone, a remote WebSocket or any other client of that machine's daemon cannot make the proof.
