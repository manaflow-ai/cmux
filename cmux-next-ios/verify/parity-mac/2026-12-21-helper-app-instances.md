# Each tab of a helper app has a lasting id and a link that brings it back

- Section: Panes
- Mac sends: daemon `closed.lookup` (the verified Mac app only), asked for a helper about the tabs it was given
- Phone: nothing of its own; a helper tab's `cmux://tab/` link reopens the tab on the Mac like any tab's
- State: not from a phone
- Notes: a helper app is a macOS process drawn into a Mac window; a phone has none to run, so no helper there asks about its tabs
