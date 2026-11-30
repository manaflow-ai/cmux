# Computer Use's menu bar agent rows and live preview in Release and NIGHTLY builds (the daemon's own worker)

- Section: Agents
- Mac sends: none to the phone: the daemon's `computer-use-activity` and `computer-use-preview` events, now also from its own Computer Use worker, go to the Mac's own local connections only
- Phone: —
- State: not from a phone
- Notes: Same as the frozen table's "Menu bar item: Computer Use row" and "Computer Use's live preview" rows: Mac-only chrome and pixels of the Mac's own windows. This change makes them work in a build with no cmux Remote (cmux#66870); a phone's chat Stop still ends an agent's Computer Use calls.
