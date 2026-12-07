//! `cmuxd-kernel`: Pure, deterministic, I/O-free event-sourced microkernel + durable WAL storage.

pub mod clock;
pub mod command;
pub mod journal;
pub mod model;
pub mod reducer;
pub mod replay;
pub mod storage;
pub mod v12_store;

pub use clock::{Clock, IdGenerator, ManualClock, SeqIdGen, SystemClock};
pub use command::{KernelCommand, KernelError};
pub use journal::{
    EventLog, ReplaySlice, SnapshotEnvelope, read_journal_records, read_journal_records_tolerant,
    replay_from_snapshot, write_journal_record,
};
pub use model::{
    AgentMeta, ClosedTabRecord, KernelState, MAX_CLOSED_TAB_UNDO, Pane, RoomState, Screen,
    SplitNode, Tab, TerminalMeta, Workspace,
};
pub use storage::{DEFAULT_COMPACT_THRESHOLD, DurableKernelStore, atomic_write_file};
pub use v12_store::{
    LAUNCH_SNAPSHOT_FILE, MAX_LAUNCH_SNAPSHOT_BYTES, ProjectionKey, StoredProjection,
    V12PersistedMeta, load_projections, load_v12_meta, save_projections, save_v12_meta,
    write_launch_snapshot,
};
