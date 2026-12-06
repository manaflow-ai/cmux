# An agent picked for a new chat starts on the model, level and account last picked on it

- Section: Agent chat
- Mac sends: acpmux `_acpmux/new_chat_picks_set` `harnesses` (the model last picked on each agent); level and account are the Mac acpmux's own saved level and family account (`_acpmux/route/default.set`)
- Phone: New Agent Chat with an agent named
- State: partial
- Notes: cmux#74125. The phone's chat starts on the agent's last model (`AgentCatalog.resolve`, unit tested) and, on the Mac's acpmux, its saved level and default account. The phone cannot pick an account itself (a route is set only from the Mac, SECURITY.md); not yet verified on a simulator.
