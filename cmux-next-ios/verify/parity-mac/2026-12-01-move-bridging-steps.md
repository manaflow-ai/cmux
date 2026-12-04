# Bridging steps of a moved chat (the folder's sync behind Move to Cloud: files N of M, bytes, "waiting for <device>")

- Section: Cloud
- Mac sends: `cmux link project sync-status --follow` lines read by FFI op `cloud_move_bridge` (`cmux-cloud-start-core` `moves/bridge.rs`); the same view from the machine's `projection.sync_status`
- Phone: nothing yet: the phone starts no move of a Mac folder, but a moved chat it watches should show the same steps and "Waiting for <Mac>"
- State: missing
- Notes: the Rust view is shared (`moves/bridge.rs` builds for iOS with `cmux-cloud-start-core`); the phone needs the machine's status over its own link and the row in the chat's header. Until then the phone shows the handoff line only.
