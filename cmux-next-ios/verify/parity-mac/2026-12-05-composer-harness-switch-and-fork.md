# The composer picker's other harnesses and Fork Conversation from the chat

- Section: Agent chat
- Mac sends: acpmux `_acpmux/harnesses` and `_acpmux/models` (the picker's harness list, `remote.startable`/`remote.reason`); a started chat's pick runs `chat.new {harness}` (`ComposerPickers.tsx` `switchHarness`); Fork Conversation `acp.session.fork`
- Phone: the composer's model picker lists the Mac's other agents with their models, one the Mac cannot start shows disabled with the Mac's reason (since T45, 2026-12-06, an approved phone starts every agent the Mac starts); before the first message a pick becomes the chat's agent for its start, in a started chat it opens a new chat on that agent and model beside it; the same menu has Fork Conversation…, which asks where the copy opens
- State: partial
- Notes: the Mac's started chat can also hold another harness's pick and fork onto it at the next message (`forkHold.ts`); the phone opens a new chat instead. Verified on the simulator (AgentHarnessSwitchUITests)
