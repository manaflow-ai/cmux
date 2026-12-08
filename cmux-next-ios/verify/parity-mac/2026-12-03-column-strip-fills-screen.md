# The column strip always fills the screen

- Section: Workspaces
- Mac sends: nothing new; column widths stay shares of the strip (`width`)
- Phone: New Pane (Auto Layout) measures the last column widened to the strip's edge when the shares end short (`WorkspaceLayout.Screen.autoLayoutFrames`)
- State: works
- Notes: cmux#74162 (Lawrence 2026-12-03: "non ideal behavior: being able to resize columns so it takes up less than full width of screen"). The Mac draws the last column to the window's edge when the widths end short, and a column-edge drag gives the room to the next column. The phone draws no column strip; it only reads the Mac's frames to pick the pane New Pane splits, so it reads them the same way. Verified by the kit test `autoLayoutWidensTheLastColumnToTheStripsEdge` (`PanesLiveTests`); the phone has no strip to look at.
