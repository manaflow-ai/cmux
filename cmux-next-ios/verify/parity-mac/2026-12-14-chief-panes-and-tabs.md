# Chief's own panes and tabs (the Mac's Home: the Chief chat dock and the tabs Chief opens beside it)

- Section: Chief
- Mac sends: daemon `list-workspaces` (the Home row, `kind: "home"`: its screens, split tree, columns with the `agent_chat` dock, tabs); no new message. The phone keeps it as `AppStore.chiefHomes` less the chat dock (`ChiefArea`)
- Phone: the Chief tab's tabs button (the workspace page's tab button, `square.on.square`) pushes Chief's area onto the Chief stack, opened on its tab grid: only the tabs Chief has open, never Chief itself, so Chief is never closed from it; with no tab open the button is hidden. A tab opens as in any workspace; Back, from the grid or from that tab, returns to the Chief screen
- State: works
- Notes: verified on the simulator with mock data (`-cmux-mobile-demo chief-panes`, `CMUX_MOBILE_MOCK_CHIEF_TABS=N`; `UITests/ChiefPanesUITests.swift`); not yet against a live Mac's Home.
