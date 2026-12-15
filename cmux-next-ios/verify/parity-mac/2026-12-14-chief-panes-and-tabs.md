# Chief's own panes and tabs (the Mac's Home: the Chief chat dock and the tabs Chief opens beside it)

- Section: Chief
- Mac sends: daemon `list-workspaces` (the Home row, `kind: "home"`: its screens, split tree, columns with the `agent_chat` dock, tabs); no new message. The phone keeps it as `AppStore.chiefHomes` less the chat dock (`ChiefArea`)
- Phone: the Chief tab's zoom-out button (the workspace page's tab button, `square.on.square`): Chief's area opens in the workspace page with Chief as its first tab and zooms out of it into the tab grid (Chief's card, then every tab Chief has open). A tab opens as in any workspace; Chief's card zooms back into the Chief screen
- State: works
- Notes: verified on the simulator with mock data (`-cmux-mobile-demo chief-panes`, `CMUX_MOBILE_MOCK_CHIEF_TABS=N`; `UITests/ChiefPanesUITests.swift`); not yet against a live Mac's Home.
