# A moved chat's "Handed off to Cloud" / "Handed off to <device>" line where the move happened

- Section: Agent chat
- Mac sends: nothing new; both read the chat's durable `transferred_in` record (acpmux `hub/transfer_in.rs`, its `device`), which a `transcript` attach carries
- Phone: the chat's transcript, one quiet line after the turn the chat left from (`HandoffDivider`, `AgentHandoff`)
- State: partial
- Notes: the record reaches the phone with the `transcript` kinds (acpmux `hub/paging.rs`); the phone's line is built but not yet seen on the simulator or a phone. Leo, 2026-12-01: "thsi is the handoff state we need".
