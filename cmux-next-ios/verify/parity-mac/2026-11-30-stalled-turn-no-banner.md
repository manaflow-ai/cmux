# A turn whose agent stopped answering reads as a stop, with no "Paused after an error" banner

- Section: Agent Chat
- Mac sends: nothing new; reads acpmux's `turn_result` `detail: "stalled"` (hub/stalled_turn.rs)
- Phone: the chat's turn and composer (`AcpmuxRecords.swift` maps a stalled end to a stopped turn with no error text, so `ChatComposer`'s paused line never names it)
- State: partial
- Notes: Leo, 2026-11-30: "I don't think we should do this, or at least we don't need to show this message". acpmux no longer pauses the queue for a stalled end and goes on by itself once, so neither app shows a banner; the phone mapping is unit-level only, not yet run on a simulator.
