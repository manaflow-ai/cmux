# Machine chip centered in the composer's bottom row (where the chat runs, the machine card, Move to Cloud or to a device, a failed move's Retry; on by default)

- Section: Cloud
- Mac sends: page `action.run` (`cloudMove`, `cloudBringBack`, `chatMove.cancel`, `chatMove.retry`), `pane.moveToMachine {machine, session}`, `cloudMachine.list`, `cloudMachine.resume {id}` (all existing); no new op
- Phone: missing; the phone's chat does not draw the machine chip
- State: missing
- Notes: Moves stay not-from-a-phone as the Chat place controls row says (a phone starting a host-to-cloud move needs its own relay policy, SECURITY.md). The card's machine and its Wake are on the phone's Cloud Machines page already; the chip itself is a follow-up of this row.
