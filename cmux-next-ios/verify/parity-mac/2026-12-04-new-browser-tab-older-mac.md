# New Browser Tab on a Mac that does not stream browser tabs

- Section: Browser
- Mac sends: nothing new (hostd's `browser-stream-v1` capability decides it)
- Phone: New Tab lists New Browser Tab only for a Mac that streams browser tabs; an older Mac gets no row
- State: partial
- Notes: replaces the parity-mac.md New Browser Tab note "An older Mac now keeps the entry; a tap says…": the row looked like a working one and a tap only toasted (redundant-UI audit workspaces-35, I62). Updating cmux on the Mac brings the row back. `WorkspacesTests.newTabListsOnlyWhatTheMacOpens`.
