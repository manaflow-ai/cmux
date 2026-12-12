# A chat read on the phone counts as read on the Mac (no "new since" line for it)

- Section: Agent chat
- Mac sends: acpmux `_acpmux/seen {sessionId, seq}` from the chat page while the person reads it (direct.ts `markSeenThrough`)
- Phone: the native chat sends the same `_acpmux/seen` through its newest record while it is on screen, the app is active and the view is at its newest row (`AgentChatStore.reading`, `AcpmuxSessionSource.markSeen()`)
- State: works
- Notes: before, the phone never sent it, so the Mac drew the "new since" line over turns already read on the phone. Test: `ChatReadOnPhoneTests`. An older Mac with no `_acpmux/seen` answers method-not-found once and the phone stops asking.
