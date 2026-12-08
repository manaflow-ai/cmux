# Machine chip centered in the composer's bottom row (where the chat runs, the machine card, Move to Cloud or to a device, a failed move's Retry; on by default)

- Section: Cloud
- Mac sends: page `action.run` (`cloudMove`, `cloudBringBack`, `chatMove.cancel`, `chatMove.retry`), `pane.moveToMachine {machine, session}`, `cloudMachine.list`, `cloudMachine.resume {id}` (all existing); no new op
- Phone: missing; the phone's chat does not draw the machine chip
- State: missing
- Notes: Since T45 (2026-12-06) no trust rule keeps moves off an approved phone ([SECURITY.md](../../SECURITY.md) "An approved phone has the Mac app's rights"); the phone's moves come with this chip, as for the Chat place controls row. The card's machine and its Wake are on the phone's Cloud Machines page already; the chip itself is a follow-up of this row.
