//! `cmuxd-kernel`: Pure, deterministic, I/O-free event-sourced microkernel.

pub mod clock;
pub mod command;
pub mod journal;
pub mod model;
pub mod reducer;

pub use clock::{Clock, IdGenerator, ManualClock, SeqIdGen, SystemClock};
pub use command::{KernelCommand, KernelError};
pub use journal::{
    EventLog, ReplaySlice, SnapshotEnvelope, read_journal_records, replay_from_snapshot,
    write_journal_record,
};
pub use model::{
    AgentMeta, ClosedTabRecord, KernelState, MAX_CLOSED_TAB_UNDO, Pane, RoomState, Screen,
    SplitNode, Tab, TerminalMeta, Workspace,
};
