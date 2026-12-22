# Each tab of a helper app keeps its own state, with a link that brings it back

- Section: Panes
- Mac sends: daemon `helper_storage.open`, `.write`, `.delete` (the verified Mac app only); Settings > Extensions > Helper Apps, Remove asks to keep or delete data
- Phone: nothing of its own; a helper tab's `cmux://tab/` link reopens the tab on the Mac like any tab's
- State: not from a phone
- Notes: a helper app is a macOS process drawn into a Mac window; a phone has none to run, so there is no state of it to keep there
