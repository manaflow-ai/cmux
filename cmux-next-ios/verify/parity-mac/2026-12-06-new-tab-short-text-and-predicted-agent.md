# New Tab completes short text from the person's visits ("gm" to gmail.com) and preselects the agent their past picks predict

- Section: Agent Chat
- Mac sends: `newTab.omnibar.sites` (the visited sites with typed and total visits, `AgentPaneOmnibar.sites(of:now:)`); the page learns the agent picks itself (`webviews/src/agent-session/acpmux/newtab/harnessRouting.ts`, `siteCompletion.ts`)
- Phone: the phone's New Tab screen keeps its own search field and agent menu
- State: missing
- Notes: the picks model and the typed sites live in the Mac page's own storage, never sent anywhere; the phone has no browser history of its own to complete from. A phone version would learn on the phone. Lawrence, 2026-12-05.
