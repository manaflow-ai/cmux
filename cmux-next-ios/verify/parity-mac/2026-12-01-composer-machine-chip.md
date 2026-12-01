# Machine chip in the composer foot (where the chat runs, its moves, Resize and the machine toggles; experiments.composerMachineChip, off)

- Section: Cloud
- Mac sends: page `action.run` `cloudMove`, `cloudBringBack`, `chatMove.cancel`, `chatMove.retry`, `pane.moveToMachine {machine, session}` (all existing); `chatMachine.resize {size}` and `chatMachine.toggle {toggle, on}`, drawn only when the app's `place.machine` offers them (not sent by any app yet)
- Phone: missing; the phone's chat does not draw the machine chip
- State: missing
- Notes: Moves stay not-from-a-phone as the Chat place controls row says (a phone starting a host-to-cloud move needs its own relay policy, SECURITY.md). Resize and the pause toggle act on the person's own Cloud machine, which the phone's Cloud Machines page already reaches; the phone gets them when the Rust ops land, as a follow-up of this row.
