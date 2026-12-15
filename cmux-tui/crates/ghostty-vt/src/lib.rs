//! Safe Rust wrapper around libghostty-vt.
//!
//! The terminal engine is the exact same VT parser and state machine used
//! by the Ghostty app (libghostty-vt built from the `ghostty-next/` submodule), so anything
//! rendered from this crate matches what a real Ghostty surface would show.

// The crash ratchet keeps this crate at zero production panics
// (plans/cmux-next/crash-elimination.md section 6).
#![cfg_attr(
    not(test),
    deny(
        clippy::unwrap_used,
        clippy::expect_used,
        clippy::panic,
        clippy::unreachable,
        clippy::todo,
        clippy::unimplemented,
        clippy::exit
    )
)]

mod formatter_options;
mod key;
mod kitty;
mod kitty_replay;
mod mouse;
mod render;
mod render_cells;
/// Differential property: fast frame path == pre-#84069 per-cell reference.
#[cfg(any(test, feature = "reference"))]
pub mod render_differential;
mod screen_text;
mod snapshot;
mod terminal;

/// Raw bindings, re-exported for key/mode constants.
pub use ghostty_vt_sys as sys;

pub use key::{KeyAction, KeyEncoder, KeyInput, Mods, key_input_from_chord};
pub use kitty::{
    KITTY_INFLIGHT_REPLAY_MAX_BYTES, KittyGraphicsSnapshot, KittyImage, KittyImageAlias,
    KittyImageFormat, KittyPlacement, KittyPlacementAnchor, KittyPlacementKey,
    MAX_KITTY_IMAGE_BYTES, MAX_KITTY_IMAGES, MAX_KITTY_PLACEMENTS,
    kitty_inflight_replay_limit_for_image_bytes,
};
pub use mouse::{
    MouseAction, MouseButton, MouseEncoder, MouseEncoders, MouseInput, MouseWireFormat,
};
pub use render::{
    ATTR_BLINK, ATTR_BOLD, ATTR_FAINT, ATTR_INVERSE, ATTR_INVISIBLE, ATTR_ITALIC,
    ATTR_STRIKETHROUGH, Cell, CellWidth, ColorSpec, CursorInfo, CursorShape, Dirty,
    KittyGraphicsFrameDelta, RenderFrame, RenderRow, RenderState, StyledRun, UnderlineStyle,
    rows_to_runs,
};
pub use screen_text::{ScreenRowText, ScreenSearch, ScreenTextCell};
pub use snapshot::{
    HISTORY_DIGEST_VERSION, HistoryDigest, SCREEN_DIGEST_VERSION, SNAPSHOT_ENVELOPE_LEN,
    SNAPSHOT_RECORD_HEADER_LEN, ScreenDigest, SnapshotHistoryPage, SnapshotPhase, SnapshotRecord,
    primary_history_pages, reencode_ready, snapshot_digest_input, snapshot_envelope_version,
    snapshot_ready_len, snapshot_records, snapshot_version, tag as snapshot_tag,
};
pub use terminal::{
    Callbacks, ClearHistoryOutcome, ClipboardLocation, ClipboardReadFn, ClipboardReadRequest,
    CommandOutput, HistoryPage, HistoryPages, HistorySnapshot, KittyGraphicsLimits,
    KittyImageIdCursors, KittyReplayState, MAX_CLIPBOARD_READ_BYTES, MarkerError, NotifyFn,
    ProgramStatusEvent, ProgramStatusFn, ProgramStatusKind, ProgramStatusReport,
    ProgramStatusState, PromptPhases, PtyWriteFn, Rgb, SNAPSHOT_CONTINUATION_MAX_BYTES, Screen,
    Scrollbar, SelectionPoint, SelectionRange, Terminal, TerminalColorOverrides,
    TerminalPointerSemanticSnapshot, TrackedScreenPoint, VtReplay, VtReplayTail, VtReplayWindow,
    parse_color, parse_palette_entry,
};

pub(crate) fn check(result: ghostty_vt_sys::GhosttyResult) -> std::result::Result<(), Error> {
    match result {
        ghostty_vt_sys::GHOSTTY_SUCCESS => Ok(()),
        ghostty_vt_sys::GHOSTTY_OUT_OF_MEMORY => Err(Error::OutOfMemory),
        ghostty_vt_sys::GHOSTTY_INVALID_VALUE => Err(Error::InvalidValue),
        ghostty_vt_sys::GHOSTTY_OUT_OF_SPACE => Err(Error::OutOfSpace),
        ghostty_vt_sys::GHOSTTY_NO_VALUE => Err(Error::NoValue),
        other => Err(Error::Unknown(other)),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    OutOfMemory,
    InvalidValue,
    OutOfSpace,
    NoValue,
    Unknown(i32),
}

impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Error::OutOfMemory => write!(f, "libghostty-vt: out of memory"),
            Error::InvalidValue => write!(f, "libghostty-vt: invalid value"),
            Error::OutOfSpace => write!(f, "libghostty-vt: buffer too small"),
            Error::NoValue => write!(f, "libghostty-vt: no value"),
            Error::Unknown(code) => write!(f, "libghostty-vt: unknown error {code}"),
        }
    }
}

impl std::error::Error for Error {}

pub type Result<T> = std::result::Result<T, Error>;
