# Chief's own panes and tabs (the Mac's Home: the Chief chat dock and the splits and tabs Chief opens beside it)

- Section: Chief
- Mac sends: daemon `list-workspaces` (the Home row, `kind: "home"`: its screens, split tree, columns with the `agent_chat` dock, tabs); no new message. The phone keeps it as `AppStore.chiefHomes` less the chat dock (`ChiefArea`)
- Phone: the Chief tab, behind the developer switch `chief.panes` (off by default): A, a bar button with Chief's tab count opening a sheet of its tabs pane by pane; B, on iPhone Duo's inner display the chat beside Chief's area as on the Mac (on a phone the button opens the area's tab grid); C, a map of Chief's splits as the Mac lays them out (a sheet on a phone, a column beside the chat on a wide display). A tab opens full screen in the Workspaces tab's page
- State: partial
- Notes: prototypes, none on by default; one to be chosen. Verified on the simulator with mock data (`-cmux-mobile-demo chief-panes`, `CMUX_MOBILE_MOCK_CHIEF_TABS=N`); not yet against a live Mac's Home.
