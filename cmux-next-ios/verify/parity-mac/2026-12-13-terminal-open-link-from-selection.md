# Open a terminal link (Cmd-click: URLs, wrapped URLs, OSC 8 links, localhost, file paths)

- Section: Terminal
- Mac sends: daemon `new-browser-tab {url, pane}` (the phone's Open Link; the Mac's own Cmd-click opens the same tab)
- Phone: a text selection over any part of a link: Open Link (the in-app browser tab beside the terminal), Copy Link (Copy Path for a file), Open in Safari for a public page; a tap on a web link still opens it
- State: works
- Notes: OSC 8 links read through Ghostty's Command-hover report, for rows on screen; a file path opens in the Mac's browser tab, absolute paths only (the phone has no shell directory for a relative one). `TerminalSelectionLinkTests`, `TerminalLinkSelectionUITests`.
