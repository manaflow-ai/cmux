//! `cmuxd-term`: Cross-platform isolated PTY (POSIX openpty + Win32 ConPTY) and
//! pluggable `TerminalScreen` (real `ghostty-vt` on macOS/Linux) runtime for `cmuxd` v2.

pub mod attach_stream_v12;
pub mod colors;
pub mod cwd;
#[cfg(feature = "ghostty")]
pub mod ghostty_backend;
#[cfg(feature = "ghostty")]
mod ghostty_helpers;
pub mod manager;
mod manager_io;
pub mod osc;
pub mod persist;
mod plain_screen;
pub mod pty;
#[cfg(unix)]
pub mod pty_unix;
#[cfg(windows)]
pub mod pty_windows;
pub mod replay;
pub mod screen;
pub mod session_attach;
pub mod sizing;
pub mod tap;
pub mod wire_v12;

pub use attach_stream_v12::{
    ActiveAttach, ByteAttachState, SnapshotAttachState, handle_tap_event, run_snapshot_maintenance,
    send_one_idle_history_chunk,
};
pub use colors::{CursorStyle, DefaultColors, Rgb, TerminalColors};
pub use cwd::{
    GhosttyWorkingDir, GhosttyWorkingDirConfig, SpawnCwdKind, default_home_cwd,
    parse_ghostty_working_dir_text, read_ghostty_working_dir_config, sanitize_cwd_candidate,
};
#[cfg(feature = "ghostty")]
pub use ghostty_backend::{GhosttyScreen, host_snapshot_version};
pub use manager::{
    DEFAULT_BYTE_RING_CAP, TerminalInfo, TerminalManager, TerminalMetaEvent, TerminalOutputChunk,
};
pub use osc::{
    ClipboardEvent, OscDelta, OscState, OscTracker, PromptMarker, TerminalNotification,
    parse_osc7_cwd,
};
pub use persist::{
    MAX_PERSIST_VT_BYTES, PersistedTerminalMeta, TerminalLiveSnapshot, TerminalRestoreSeed,
    load_persisted_meta, load_persisted_restore, remove_persisted_terminal,
};
pub use pty::{
    DEFAULT_CELL_HEIGHT_PX, DEFAULT_CELL_WIDTH_PX, ForegroundProcessInfo, PtyProcess, PtySession,
    PtySpawnSpec, default_child_term,
};
pub use replay::{
    ClearHistoryOutcome, HISTORY_CHUNK_BYTES, IdleDigestData, KittyGraphicsState, KittyImageAlias,
    LocalReadySnapshot, ProtocolKeyInput, SNAPSHOT_CONTINUATION_MAX_BYTES, ScreenDigestData,
    ScrollPosition, ScrollbackPage, ScrollbackRun, SnapshotBundle, VT_REPLAY_MAX_BYTES,
    VtReplayBundle, hex_lower,
};
pub use screen::{
    DEFAULT_GHOSTTY_SCROLLBACK_BYTES, DEFAULT_MAX_SCROLLBACK, DirtyRowSnapshot, FeedResult,
    PlainAnsiScreen, ScreenDelta, ScreenSnapshot, StyledSpan, TerminalModes, TerminalScreen,
};
pub use session_attach::{ByteAttachHandle, SnapshotAttachHandle, TerminalSizeStateEvent};
pub use sizing::{
    SizingClientIdentity, SizingMutationOutcome, TerminalDeviceKind, TerminalGridSize,
    TerminalSizingEngine, TerminalSizingMode, TerminalSizingParticipant, TerminalSizingPolicy,
    TerminalSizingReason, TerminalSizingSession, TerminalSizingState, size_state_json,
};
pub use tap::{
    ATTACH_STREAM_CAPACITY, ATTACH_STREAM_MAX_BYTES, AttachFrame, AttachTap, AttachTapConfig,
    AttachTapReceiver, DEFAULT_VIEWER_BACKLOG_BYTES, DeflatedHistoryChunk, HIDDEN_BATCH_MAX_BYTES,
    MAX_VIEWER_BACKLOG_BYTES, MIN_VIEWER_BACKLOG_BYTES, SNAPSHOT_DIGEST_IDLE,
    SNAPSHOT_REQUEST_MIN_INTERVAL, SnapshotGate, SnapshotRequestOutcome, SnapshotStreamPosition,
    TapEvent, deflate_history_chunks,
};
pub use wire_v12::{
    colors_changed_event, encode_attach_output_frame, overflow_event, resized_event,
    snapshot_history_event, snapshot_local_ready_event, snapshot_ready_event, vt_state_event,
};

#[cfg(not(feature = "ghostty"))]
pub fn host_snapshot_version() -> u16 {
    0
}
