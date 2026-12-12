//! Re-exports of the v12 terminal attach stream pump implemented in `cmuxd-term`.

pub use cmuxd_term::{
    ActiveAttach, ByteAttachState, SnapshotAttachState, handle_tap_event, run_snapshot_maintenance,
    send_one_idle_history_chunk,
};
