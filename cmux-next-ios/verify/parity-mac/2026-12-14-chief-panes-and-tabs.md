# Chief's own panes and tabs (the Mac's Home: the Chief chat dock and the tabs Chief opens beside it)

- Section: Chief
- Mac sends: daemon `list-workspaces` (the Home row, `kind: "home"`: its screens, split tree, columns with the `agent_chat` dock, tabs); no new message. The phone keeps it as `AppStore.chiefHomes` less the chat dock (`ChiefArea`)
- Phone: the Chief bar's tabs button (the workspace page's tab button, `square.on.square`, its own glass right of the "…") pushes Chief's area onto the Chief stack, opened on its tab grid: Chief's card first (the Chief screen; it has no close button and can't be closed), then every tab Chief has open. Chief's card goes back to Chief; a tab opens as in any workspace, and Back, from the grid or from that tab, returns to the Chief screen. An empty grid (any workspace) says No Tabs instead of drawing a blank card
- State: works
- Notes: verified on the simulator with mock data (`-cmux-mobile-demo chief-panes`, `CMUX_MOBILE_MOCK_CHIEF_TABS=N`; `UITests/ChiefPanesUITests.swift`); not yet against a live Mac's Home.
