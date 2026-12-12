# An agent picked for a new chat starts on the model, level and account last picked on it

- Section: Agent chat
- Mac sends: acpmux `_acpmux/new_chat_picks_set` `harnesses` (the model last picked on each agent); level and account are the Mac acpmux's own saved level and family account (`_acpmux/route/default.set`)
- Phone: New Agent Chat with an agent named
- State: partial
- Notes: cmux#74125. The phone's chat starts on the agent's last model (`AgentCatalog.resolve`, unit tested) and, on the Mac's acpmux, its saved level and default account. Limit: the phone has no account picker yet. Since T45 (2026-12-06) an approved phone may set a chat's route as the Mac does ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"), so the picker is a follow-up. Not yet verified on a simulator.
