# Move a chat between machines from the sidebar: drag its row onto a machine (its group header or among its rows; This Mac, a Cloud machine) and the row slides there at once, says the step and about how long is left with a bar, then is the moved chat's row (a stop slides it back); every Move to… (menu, palette, CLI) shows the same row (`ChatMoveRows`, `ChatMoves`; 2026-11-19)

- Section: Chief and the Feed
- Mac sends: the Mac's own `cloudMove`, `cloudMoveToMachine`, `cloudBringBack` actions
- Phone: —
- State: missing
- Notes: The move runs on the Mac: it copies the Mac's folder (`cmux link seed push`) and hands the agent over between daemon sockets on the Mac (`cmux link agent move`), Since T45 (2026-12-06) no trust rule keeps it off an approved phone ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"); the phone has no Move to… row yet, and a phone version asks the Mac to run the same move and shows the same row (a follow-up). The phone follows the chat where it lands, as it lists that machine's chats.
