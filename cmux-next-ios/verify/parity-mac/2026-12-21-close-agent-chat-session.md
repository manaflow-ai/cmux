# Closing an agent chat: keep, end or ask about its session (app.closeAgentChat)

- Section: Agents
- Mac sends: acpmux `_acpmux/kill {sessionId, purge: false}` for each closed chat with End Session (or the question's End Session); the setting is the shared cmux.json key `app.closeAgentChat`
- Phone: missing. The phone closes a chat's tab without ending its session (the session keeps running, as the Mac's default); it reads no `app.closeAgentChat` and asks nothing
- State: missing
- Notes: design-propose dp-c1de3b0fe3; the Mac's default (Keep Session Running) matches what the phone does today, so only the opt-in End Session and Ask Each Time are missing there
