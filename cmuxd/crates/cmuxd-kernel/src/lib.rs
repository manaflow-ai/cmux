//! `cmuxd-kernel`: Pure, deterministic, I/O-free event-sourced microkernel + durable WAL storage.

pub mod clock;
pub mod command;
pub mod dock_wire;
pub mod journal;
pub mod model;
pub mod project_actions;
pub mod reducer;
pub mod replay;
pub mod storage;
pub mod v12_meta;
pub mod v12_store;

pub use clock::{Clock, IdGenerator, ManualClock, SeqIdGen, SystemClock};
pub use command::{KernelCommand, KernelError};
pub use dock_wire::{
    V12_CAPABILITIES, apply_set_column_dock, build_screen_columns_json, build_screen_get_doc,
    compute_workspace_move_index, is_pinned_dock_pane, numeric_handle, remove_pane_docks,
    remove_screen_docks, serialize_layout, update_dock_allow_tabs, upsert_screen_dock,
    valid_dock_edge, valid_dock_mode,
};
pub use journal::{
    EventLog, ReplaySlice, SnapshotEnvelope, read_journal_records, read_journal_records_tolerant,
    replay_from_snapshot, write_journal_record,
};
pub use model::{
    AgentMeta, ClosedTabRecord, KernelState, MAX_CLOSED_TAB_UNDO, Pane, RoomState, Screen,
    SplitNode, Tab, TerminalMeta, Workspace,
};
pub use project_actions::resolve_project_actions;
pub use storage::{DEFAULT_COMPACT_THRESHOLD, DurableKernelStore, atomic_write_file};
pub use v12_meta::{ScreenLeaves, V12MetaData};
pub use v12_store::{
    LAUNCH_SNAPSHOT_FILE, MAX_LAUNCH_SNAPSHOT_BYTES, PersistedColumnDock, ProjectionKey,
    StoredProjection, V12PersistedMeta, load_projections, load_v12_meta, save_projections,
    save_v12_meta, write_launch_snapshot,
};
