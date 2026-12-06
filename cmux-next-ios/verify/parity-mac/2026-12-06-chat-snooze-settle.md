# Chat Snooze and Settle/Complete (Snooze presets, Until Agent Needs Me, Done shelf, Reopen, Never Auto-Settle)

- Section: Agent Chats
- Mac sends: acpmux `_acpmux/snooze {sessionId, until}`, `_acpmux/settle {sessionId, settled}`, `_acpmux/auto_settle {sessionId, never}`
- Phone: Agent Chats list Filter scopes (`Chats`, `Snoozed`, `Done`, `Archived`), row context menu (Snooze presets, Wake Now, Mark Done, Reopen, Never Auto-Settle), and leading/trailing swipe actions
- State: works
- Notes: Shares the daemon-owned acpmux RPCs and tag model (`snoozedUntil`, `settled`, `autoSettle=never`) with macOS and CLI (`cmux chat snooze|settle|reopen`). Custom date picker sheet is macOS-first; iPhone covers all five presets (`1h`, `tonight`, `tomorrow`, `next-week`, `until-needed`) plus Wake, Mark Done, Reopen, and Never Auto-Settle.
