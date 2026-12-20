# Terminal selection copy stays plain text in rich-text destinations

- Section: Terminal
- Mac sends: the terminal clipboard callback keeps the `text/plain` representation and omits Ghostty's styled `text/html` representation
- Phone: terminal selection copy already writes `UIPasteboard.general.string`, so it remains plain text
- State: works
- Notes: Rich-text destinations no longer inherit the terminal's foreground or background colors from a terminal selection copy
