# iPhone Use: Cable's Live screen row (Allow Camera for a plugged-in iPhone's live screen)

- Section: Agents
- Mac sends: nothing new over the link. Settings > iPhone Use > Cable shows the Live screen row: the cmux helper's Camera grant as read (never asking) and one button the person presses, Allow Camera (macOS's one dialog on the Mac) or, once Camera was turned off, Open Camera Settings (Privacy & Security > Camera on the Mac); both are `phone.allowCamera`, which refuses agents, the CLI, MCP, scripts and other devices
- Phone: no row. Not shown on the iPhone app
- State: not from a phone
- Notes: Mac-only hardware grant: the grant belongs to the Mac's helper, and macOS's dialog and its Privacy pane are on the Mac, so a phone cannot answer or open them. A phone is not allowed to ask for it remotely either: `phone.allowCamera` runs only from the person's own press on the Mac.
