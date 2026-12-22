# Agent links in a terminal: OSC 8 links, paths a program broke across rows, commit hashes

- Section: Terminal
- Mac sends: nothing new (Cmd-hover and Cmd-click in the Mac pane; the hash resolves against the terminal's repository on the Mac)
- Phone: a tap on an OSC 8 link's label opens the program's link (a page, or a file in a browser tab on the Mac); a path a program broke across rows was already one link in the selection's menu (`TerminalLinkFinder`)
- State: partial
- Notes: OSC 8 taps and wrapped paths work on the phone (`TerminalLinkSelectionUITests.testTapOnAnOSC8LabelOpensItsLink`, FlowSuite `terminal-tap-osc8-link`). A commit hash is missing on the phone: the repository and its remote are on the Mac, and the phone has no request that resolves a hash there yet.
