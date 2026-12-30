use std::borrow::Cow;
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::ffi::c_void;
use std::ptr;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use ghostty_vt_sys as sys;

use crate::formatter_options::{
    FormatterScreenExtra, FormatterTerminalExtra, FormatterTerminalOptions,
};
use crate::kitty::{
    self, KITTY_INFLIGHT_REPLAY_MAX_BYTES, KittyGraphicsSnapshot, KittyImageAlias,
    KittyInFlightTracker, MAX_KITTY_IMAGE_BYTES, MAX_KITTY_IMAGES, MAX_KITTY_PLACEMENTS,
};
use crate::mouse::{MouseModeProbe, MouseModeSignature, MouseWireFormat};
#[cfg(test)]
use crate::render::read_grid_ref_cell;
use crate::render::{Cell, CellWidth, CursorShape, GridCellReader, terminal_palette};
use crate::{Error, Result, check};

pub(crate) mod byte_scan;
mod fast_write;
mod kitty_replay_plan;
use kitty_replay_plan::{KittyReplayRowIndex, ReplayRowRange, ReplayText};
mod selection;
mod vt_replay;

mod resize_rules;

mod prompt_semantic;
pub use prompt_semantic::PromptPhases;
use prompt_semantic::*;

mod vt_boundary;
use vt_boundary::*;

mod replay_rows;

mod window_replay;
pub use window_replay::VtReplayWindow;

mod settled_replay;

mod alternate_replay;

mod color_override;
use color_override::*;

mod cursor_override;
use cursor_override::*;

mod palette_override;
use palette_override::*;

mod mouse_mode_change;
use mouse_mode_change::*;

mod color_parse;
pub use color_parse::{parse_color, parse_palette_entry};

mod clipboard_read;
pub use clipboard_read::{
    ClipboardLocation, ClipboardReadFn, ClipboardReadRequest, MAX_CLIPBOARD_READ_BYTES,
};

mod callbacks;
pub use callbacks::{Callbacks, NotifyFn, PtyWriteFn};

mod active_text;

mod logical_text;

mod clear_history;

mod history_runs;
#[cfg(test)]
use history_runs::*;

mod command_output;
pub use command_output::CommandOutput;

// The input of the command the shell just started.
mod latest_input;

mod program_status;
pub use program_status::{
    ProgramStatusEvent, ProgramStatusFn, ProgramStatusKind, ProgramStatusReport, ProgramStatusState,
};

static NEXT_TERMINAL_ID: AtomicU64 = AtomicU64::new(1);
static NEXT_HISTORY_EPOCH: AtomicU64 = AtomicU64::new(1);
const VT_REPLAY_ESTIMATED_BYTES_PER_CELL: u64 = 32;
const DEFAULT_KITTY_IMAGE_STORAGE_LIMIT: u64 = MAX_KITTY_IMAGE_BYTES as u64;
const DEFAULT_KITTY_IMAGE_COUNT_LIMIT: u64 = MAX_KITTY_IMAGES;
const DEFAULT_KITTY_PLACEMENT_COUNT_LIMIT: u64 = MAX_KITTY_PLACEMENTS;
const KITTY_REPLAY_CHUNK: usize = 4096;
/// Largest unfinished escape sequence a snapshot carries as its continuation.
/// Above it the snapshot encoder refuses until the stream reaches ground, and
/// attach falls back to the byte replay. Matches the 1 MiB bound of the
/// surface-side encoder in ghostty-next.
pub const SNAPSHOT_CONTINUATION_MAX_BYTES: usize = 1 << 20;
const KITTY_REPLAY_RAW_CHUNK: usize = KITTY_REPLAY_CHUNK / 4 * 3;
const _: () = assert!(
    matches!(base64::encoded_len(KITTY_REPLAY_RAW_CHUNK, true), Some(len) if len <= KITTY_REPLAY_CHUNK)
);
const MAX_COLOR_OSC_BYTES: usize = 16 * 1024;
const MOUSE_DEC_MODES: [u16; 8] = [9, 1000, 1002, 1003, 1005, 1006, 1015, 1016];
/// DEC private mode 2026, synchronized output.
const SYNCHRONIZED_OUTPUT_MODE: u16 = 2026;

/// Per-terminal Kitty resource limits that every byte-stream emulator must
/// share to make admission and eviction deterministic.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KittyGraphicsLimits {
    pub image_bytes: u64,
    pub inflight_bytes: u64,
    pub images: u64,
    pub placements: u64,
}

impl KittyGraphicsLimits {
    pub const fn disabled() -> Self {
        Self { image_bytes: 0, inflight_bytes: 0, images: 0, placements: 0 }
    }

    pub fn validate(self) -> Result<Self> {
        if self.image_bytes > MAX_KITTY_IMAGE_BYTES as u64
            || self.inflight_bytes > KITTY_INFLIGHT_REPLAY_MAX_BYTES as u64
            || self.images > MAX_KITTY_IMAGES
            || self.placements > MAX_KITTY_PLACEMENTS
        {
            return Err(Error::InvalidValue);
        }
        Ok(self)
    }
}

impl Default for KittyGraphicsLimits {
    fn default() -> Self {
        Self {
            image_bytes: DEFAULT_KITTY_IMAGE_STORAGE_LIMIT,
            inflight_bytes: KITTY_INFLIGHT_REPLAY_MAX_BYTES as u64,
            images: DEFAULT_KITTY_IMAGE_COUNT_LIMIT,
            placements: DEFAULT_KITTY_PLACEMENT_COUNT_LIMIT,
        }
    }
}

/// Per-screen automatic Kitty image-ID cursors.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KittyImageIdCursors {
    pub primary: u32,
    pub alternate: u32,
}

impl KittyImageIdCursors {
    pub const DEFAULT_NEXT_IMAGE_ID: u32 = 2_147_483_647;

    pub const fn defaults() -> Self {
        Self { primary: Self::DEFAULT_NEXT_IMAGE_ID, alternate: Self::DEFAULT_NEXT_IMAGE_ID }
    }

    fn validate(self) -> Result<Self> {
        if self.primary == 0 || self.alternate == 0 {
            return Err(Error::InvalidValue);
        }
        Ok(self)
    }
}

impl Default for KittyImageIdCursors {
    fn default() -> Self {
        Self::defaults()
    }
}

/// Kitty state that cannot be represented by protocol escape sequences.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KittyReplayState {
    pub limits: KittyGraphicsLimits,
    /// Byte offset where replay must restore `replay_next_image_ids`.
    /// Prefix bytes may contain a synthetic terminal reset; suffix bytes can
    /// contain an in-flight upload that allocates an automatic ID.
    pub replay_cursor_offset: u32,
    /// Per-screen cursors installed at `replay_cursor_offset`. A cursor may
    /// point at an automatic ID already reserved by an in-flight multipart upload.
    pub replay_next_image_ids: KittyImageIdCursors,
    /// Per-screen steady-state cursors restored after replay bytes and aliases.
    pub next_image_ids: KittyImageIdCursors,
}

impl KittyReplayState {
    pub const fn disabled() -> Self {
        Self {
            limits: KittyGraphicsLimits::disabled(),
            replay_cursor_offset: 0,
            replay_next_image_ids: KittyImageIdCursors::defaults(),
            next_image_ids: KittyImageIdCursors::defaults(),
        }
    }

    pub fn validate(self) -> Result<Self> {
        self.limits.validate()?;
        self.replay_next_image_ids.validate()?;
        self.next_image_ids.validate()?;
        Ok(self)
    }

    pub fn validate_for_replay(self, replay_len: usize) -> Result<Self> {
        let state = self.validate()?;
        if state.replay_cursor_offset as usize > replay_len {
            return Err(Error::InvalidValue);
        }
        Ok(state)
    }
}

impl Default for KittyReplayState {
    fn default() -> Self {
        Self::disabled()
    }
}

/// Terminal state replay plus Kitty metadata that cannot share one APC command.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VtReplay {
    /// Formatted state. Always ends at a parser boundary, so a consumer may
    /// append its own sequences (for example color overrides) after it.
    pub bytes: Vec<u8>,
    pub kitty_image_aliases: Vec<KittyImageAlias>,
    pub kitty_state: KittyReplayState,
    /// The incomplete escape sequence, control string, Kitty command, or
    /// UTF-8 code point the source parser is inside. Write it after `bytes`
    /// and after anything the consumer appends, immediately before the live
    /// stream that completes it.
    pub pending_sequence: Vec<u8>,
}

/// A replay that keeps only the newest rows of the history
/// ([`Terminal::vt_replay_tail_theme_portable_with_aliases`]).
#[derive(Debug, Clone)]
pub struct VtReplayTail {
    pub replay: VtReplay,
    /// Rows of history older than the replay's first row, left out.
    pub history_rows_omitted: u64,
}

impl VtReplay {
    /// One byte stream for consumers that append nothing between the replay
    /// and the live stream.
    pub fn into_self_contained_bytes(mut self) -> Vec<u8> {
        self.bytes.append(&mut self.pending_sequence);
        self.bytes
    }

    /// Borrowing form of [`Self::into_self_contained_bytes`].
    pub fn self_contained_bytes(&self) -> Cow<'_, [u8]> {
        if self.pending_sequence.is_empty() {
            Cow::Borrowed(&self.bytes)
        } else {
            Cow::Owned([self.bytes.as_slice(), &self.pending_sequence].concat())
        }
    }
}

/// RGB color triple.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct Rgb {
    pub r: u8,
    pub g: u8,
    pub b: u8,
}

impl From<sys::GhosttyColorRgb> for Rgb {
    fn from(c: sys::GhosttyColorRgb) -> Self {
        Rgb { r: c.r, g: c.g, b: c.b }
    }
}

/// Process-host render metadata. Color and palette entries are sparse
/// application-authored overrides, while version 2 cursor metadata is the
/// host-resolved visual pair.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TerminalColorOverrides {
    pub foreground: Option<Rgb>,
    pub background: Option<Rgb>,
    pub cursor: Option<Rgb>,
    /// Host-resolved cursor shape/blink for the active screen. Version 2
    /// process-host snapshots always populate this; `None` represents a
    /// decoded legacy version 1 frame whose raw VT cursor state must be
    /// preserved (the value is unknown, not a reset request).
    pub cursor_visual: Option<(CursorShape, bool)>,
    pub palette: [Option<Rgb>; 256],
}

impl Default for TerminalColorOverrides {
    fn default() -> Self {
        Self {
            foreground: None,
            background: None,
            cursor: None,
            cursor_visual: None,
            palette: [None; 256],
        }
    }
}

/// Which screen buffer is active.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Screen {
    Primary,
    Alternate,
}

/// Immutable terminal state that can change how pointer input is encoded or
/// interpreted. Capture this under the same lock as a rendered frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TerminalPointerSemanticSnapshot {
    pub terminal_instance_id: u64,
    pub mouse_mode_revision: u64,
    pub mouse_tracking: bool,
    /// Last-set-wins active coordinate wire format (xterm semantics), from
    /// Ghostty's own encoder behavior rather than the boolean mode flags.
    pub active_mouse_format: MouseWireFormat,
    pub active_screen: Screen,
    pub cols: u16,
    pub rows: u16,
}

/// Result of a prompt-preserving scrollback clear.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClearHistoryOutcome {
    Cleared(Vec<u8>),
    Blocked,
    Unchanged,
}

/// Scrollbar geometry for the viewport, in rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Scrollbar {
    /// Total scrollable rows (scrollback + screen).
    pub total: u64,
    /// Row offset of the viewport within `total`.
    pub offset: u64,
    /// Viewport height in rows.
    pub len: u64,
}

/// An owned terminal cell anchor that follows its row through scrollback
/// growth, pruning, and reflow. Callers must serialize access with the
/// originating [`Terminal`].
pub struct TrackedScreenPoint {
    raw: sys::GhosttyTrackedGridRef,
    terminal_instance_id: u64,
}

/// One absolute coordinate in the active screen, including retained
/// scrollback rows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SelectionPoint {
    pub column: u16,
    pub row: u32,
}

/// A selection range returned by Ghostty's terminal selection rules.
/// Endpoints preserve the direction supplied by the terminal.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SelectionRange {
    pub start: SelectionPoint,
    pub end: SelectionPoint,
}

// The C handle is owned by this value and Ghostty permits freeing it after
// its terminal is gone. All other access requires the originating Terminal,
// whose callers already serialize mutation.
unsafe impl Send for TrackedScreenPoint {}

impl Drop for TrackedScreenPoint {
    fn drop(&mut self) {
        unsafe { sys::ghostty_tracked_grid_ref_free(self.raw) };
    }
}

impl Scrollbar {
    /// Whether the viewport is scrolled away from the live bottom.
    pub fn scrolled_back(&self) -> bool {
        self.offset.saturating_add(self.len) < self.total
    }
}

/// A terminal instance: VT parser plus full screen/scrollback state.
pub struct Terminal {
    raw: sys::GhosttyTerminal,
    instance_id: u64,
    history_epoch: u64,
    // Detect fixed-size scrollback eviction without scanning retained rows.
    history_anchor: sys::GhosttyTrackedGridRef,
    mouse_mode_revision: u64,
    kitty_inflight: Box<KittyInFlightTracker>,
    // Keep the potentially long-lived replay cache behind one pointer so
    // adding it does not inflate every Surface enum value.
    kitty_replay_pixel_cache: Box<KittyReplayPixelCache>,
    mouse_mode_bits: u8,
    mouse_mode_signature: MouseModeSignature,
    mouse_mode_probe: MouseModeProbe,
    active_mouse_format: MouseWireFormat,
    mouse_mode_change_detector: MouseModeChangeDetector,
    vt_boundary: VtBoundaryTracker,
    prompt_semantic: PromptSemanticTracker,
    // Heap-pinned so the userdata pointer stays valid for the terminal's
    // lifetime.
    hooks: Box<callbacks::Hooks>,
    cursor_override: CursorOverrideTracker,
    palette_override: Box<PaletteOverrideTracker>,
    color_overrides: ColorOverrideTracker,
    c1_normalizer: C1Normalizer,
    /// Stable primary-screen row markers (`terminal.history`).
    history_markers: history::HistoryMarkers,
    empty_kitty_probe_filter: EmptyKittyProbeFilter,
    /// A resize may have put off a prompt clear the replay must show run
    /// (`settled_replay`); false once a snapshot showed none waits.
    prompt_clear_may_wait: bool,
    /// Monotonic counter bumped whenever the host replaces the default palette.
    default_palette_gen: u64,
}

enum PendingSequenceReplay<'a> {
    /// The parser is at a boundary.
    None,
    /// Bytes since the last boundary.
    Bytes(&'a [u8]),
    /// A direct Kitty upload larger than the generic budget, which the
    /// Kitty in-flight prefix reproduces.
    KittyCommand,
}

#[derive(Default)]
struct KittyReplayPixelCache(HashMap<u64, Arc<[u8]>>);

/// Ghostty's protocol integer grammar for OSC color indices (ghostty-next
/// `lib/parse_int.zig`): ASCII decimal digits only, no sign, no digit
/// separators, at most `max`.
fn parse_protocol_decimal(bytes: &[u8], max: u16) -> Option<u16> {
    if bytes.is_empty() {
        return None;
    }
    let mut value = 0_u16;
    for &byte in bytes {
        let digit = byte.checked_sub(b'0')?;
        if digit > 9 {
            return None;
        }
        value = value.checked_mul(10)?.checked_add(u16::from(digit))?;
        if value > max {
            return None;
        }
    }
    Some(value)
}

fn trim_ascii_spaces(mut bytes: &[u8]) -> &[u8] {
    while let Some(rest) = bytes.strip_prefix(b" ") {
        bytes = rest;
    }
    while let Some(rest) = bytes.strip_suffix(b" ") {
        bytes = rest;
    }
    bytes
}

// The handle is not thread-safe, but it is movable and we only expose
// mutation through &mut self, so guarding a Terminal with a Mutex is sound.
unsafe impl Send for Terminal {}

impl Terminal {
    pub fn new(cols: u16, rows: u16, max_scrollback: usize, callbacks: Callbacks) -> Result<Self> {
        kitty::install_png_decoder()?;
        let mouse_mode_probe = MouseModeProbe::new()?;
        let mut raw: sys::GhosttyTerminal = ptr::null_mut();
        check(unsafe {
            sys::ghostty_terminal_new(ptr::null(), &mut raw, cols.max(1), rows.max(1))
        })?;
        // The scrollback limit is retained storage in bytes (Ghostty's page
        // budget), not a line count. Snapshots need the continuation of an
        // unfinished escape sequence, so tracking is on from the first byte.
        let configured = check(unsafe {
            sys::ghostty_terminal_set(
                raw,
                sys::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                (&max_scrollback as *const usize).cast(),
            )
        })
        .and_then(|()| {
            let limit = SNAPSHOT_CONTINUATION_MAX_BYTES;
            check(unsafe {
                sys::ghostty_terminal_set(
                    raw,
                    sys::GHOSTTY_TERMINAL_OPT_CONTINUATION_MAX_BYTES,
                    (&limit as *const usize).cast(),
                )
            })
        });
        if let Err(error) = configured {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        if let Err(error) = configure_kitty_graphics(raw) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        // Grapheme clustering (DEC mode 2027) defaults on, as Ghostty's
        // `grapheme-width-method = unicode` default sets it in every viewer
        // that loads a Ghostty config. With it off here the host grid and the
        // viewers disagree on emoji widths, so cursors and reflow drift apart.
        let grapheme_default = sys::GhosttyTerminalModeConfig {
            mode: sys::ghostty_mode_new(2027, false),
            value: true,
        };
        if let Err(error) = check(unsafe {
            sys::ghostty_terminal_set(
                raw,
                sys::GHOSTTY_TERMINAL_OPT_MODE_DEFAULT,
                (&grapheme_default as *const sys::GhosttyTerminalModeConfig).cast(),
            )
        }) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }
        if let Err(error) = resize_rules::configure(raw) {
            unsafe { sys::ghostty_terminal_free(raw) };
            return Err(error);
        }

        let mut term = Terminal {
            raw,
            instance_id: NEXT_TERMINAL_ID.fetch_add(1, Ordering::Relaxed),
            history_epoch: NEXT_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed),
            history_anchor: ptr::null_mut(),
            mouse_mode_revision: 0,
            kitty_inflight: Box::new(KittyInFlightTracker::default()),
            kitty_replay_pixel_cache: Box::default(),
            mouse_mode_bits: 0,
            mouse_mode_signature: MouseModeSignature::default(),
            mouse_mode_probe,
            active_mouse_format: MouseWireFormat::default(),
            mouse_mode_change_detector: MouseModeChangeDetector::default(),
            vt_boundary: VtBoundaryTracker::default(),
            prompt_semantic: PromptSemanticTracker::default(),
            hooks: Box::new(callbacks::Hooks::new(callbacks, cols.max(1), rows.max(1))),
            cursor_override: CursorOverrideTracker::default(),
            palette_override: Box::default(),
            color_overrides: ColorOverrideTracker::default(),
            c1_normalizer: C1Normalizer::default(),
            history_markers: Default::default(),
            empty_kitty_probe_filter: EmptyKittyProbeFilter,
            prompt_clear_may_wait: false,
            default_palette_gen: 1,
        };
        // SAFETY: `hooks` is heap-pinned for the terminal's lifetime and
        // Drop uninstalls the trampolines before the Box is freed.
        unsafe { callbacks::install(raw, &mut term.hooks) };
        term.mouse_mode_bits = term.current_mouse_mode_bits();
        term.mouse_mode_signature = term.mouse_mode_probe.signature(term.raw);
        Ok(term)
    }

    pub(crate) fn raw(&self) -> sys::GhosttyTerminal {
        self.raw
    }

    pub(crate) fn mouse_mode_revision(&self) -> u64 {
        self.mouse_mode_revision
    }

    pub(crate) fn instance_id(&self) -> u64 {
        self.instance_id
    }

    pub(crate) fn default_palette_gen(&self) -> u64 {
        self.default_palette_gen
    }

    /// Monotonic token for retained-history row contents and coordinates.
    /// Frontends must match this with a paged history read before projecting
    /// absolute graphics anchors onto those rows.
    pub fn history_epoch(&self) -> u64 {
        self.history_epoch
    }

    fn bump_history_epoch(&mut self) {
        self.history_epoch = NEXT_HISTORY_EPOCH.fetch_add(1, Ordering::Relaxed);
    }

    fn ensure_history_anchor(&mut self) {
        if !self.history_anchor.is_null() || self.scrollback_rows() == 0 {
            return;
        }
        let point = sys::GhosttyPoint {
            tag: sys::GHOSTTY_POINT_TAG_HISTORY,
            value: sys::GhosttyPointValue {
                coordinate: sys::GhosttyPointCoordinate { x: 0, y: 0 },
            },
        };
        let mut anchor: sys::GhosttyTrackedGridRef = ptr::null_mut();
        if check(unsafe { sys::ghostty_terminal_grid_ref_track(self.raw, point, &mut anchor) })
            .is_ok()
        {
            self.history_anchor = anchor;
        }
    }

    fn reset_history_anchor(&mut self) {
        unsafe { sys::ghostty_tracked_grid_ref_free(self.history_anchor) };
        self.history_anchor = ptr::null_mut();
        self.ensure_history_anchor();
    }

    /// Feed VT-encoded bytes (pty output) into the terminal.
    pub fn vt_write(&mut self, data: &[u8]) {
        let _ = self.vt_write_with_normalized(data);
    }

    /// Feed VT-encoded bytes and return the exact byte stream accepted by
    /// Ghostty. Standalone 8-bit control-string/ST controls are returned in
    /// their 7-bit forms, while UTF-8 continuation bytes remain unchanged
    /// across calls.
    ///
    /// Process hosts should publish this returned stream so every frontend
    /// parses the same bytes as the authoritative terminal.
    pub fn vt_write_with_normalized<'a>(&mut self, data: &'a [u8]) -> Cow<'a, [u8]> {
        self.vt_write_forwarding(data, |_| {})
    }

    /// [`Self::vt_write_with_normalized`] that hands the accepted bytes to
    /// `forward` before Ghostty parses them: a host can send its viewers the
    /// exact stream its own parser takes while that parse runs, instead of
    /// after it (goal terminal-throughput, G3). `forward` is not called for
    /// empty `data`.
    pub fn vt_write_forwarding<'a, F: FnMut(&[u8])>(
        &mut self,
        data: &'a [u8],
        mut forward: F,
    ) -> Cow<'a, [u8]> {
        if data.is_empty() {
            return Cow::Borrowed(data);
        }
        self.ensure_history_anchor();
        let previous_history_rows = self.scrollback_rows();
        let history_anchor_missing = previous_history_rows > 0 && self.history_anchor.is_null();
        let (normalized, mouse_modes_may_have_changed) = self.prepare_write(data);
        forward(&normalized);
        self.history_markers_before_write();
        unsafe { sys::ghostty_terminal_vt_write(self.raw, normalized.as_ptr(), normalized.len()) };
        self.history_markers_after_write();
        let history_rows = self.scrollback_rows();
        let history_anchor_evicted = !self.history_anchor.is_null()
            && !unsafe { sys::ghostty_tracked_grid_ref_has_value(self.history_anchor) };
        if previous_history_rows != history_rows || history_anchor_missing || history_anchor_evicted
        {
            self.bump_history_epoch();
        }
        if history_rows == 0 || history_anchor_evicted {
            self.reset_history_anchor();
        } else if self.history_anchor.is_null() {
            self.ensure_history_anchor();
        }
        if mouse_modes_may_have_changed {
            self.refresh_mouse_mode_revision();
        }
        normalized
    }

    /// Whether the persistent VT stream has no incomplete control sequence or
    /// UTF-8 codepoint. A formatter replay is safe to hand to a fresh parser
    /// only while this is true, serialized with [`Self::vt_write`].
    pub fn vt_stream_is_ground(&self) -> bool {
        self.c1_normalizer.utf8_remaining == 0
            && self.get::<bool>(sys::GHOSTTY_TERMINAL_DATA_VT_GROUND).unwrap_or(false)
    }

    /// Whether a replay built now, followed by the rest of the live stream,
    /// reproduces this terminal in a fresh parser.
    ///
    /// Replays end with the incomplete sequence the parser is inside, so this
    /// holds at every byte except inside a control string larger than the
    /// pending-sequence budget. Callers that cannot resume must fall back to a
    /// fresh attachment at a later boundary.
    pub fn vt_replay_resumes_stream(&self) -> bool {
        self.pending_sequence_replay().is_some()
    }

    /// Abandon a pending VT control sequence that exceeded its replay budget.
    ///
    /// Checkpoint capture can continue from the rendered terminal state when
    /// a client leaves an unbounded control string (most often a Kitty upload)
    /// open forever. CAN has no screen effect and returns the parser to ground;
    /// callers must publish the returned bytes to every attached parser before
    /// resuming the live stream.
    pub fn discard_unreplayable_replay(&mut self) -> Option<Vec<u8>> {
        // CAN cannot undo completed multipart chunks. Reject recovery even
        // when a later control string also exceeds the generic replay budget.
        if self.kitty_inflight.has_unreplayable_prefix() {
            return None;
        }
        // The generic VT boundary can still retain a complete replay for an
        // APC while the Kitty-specific tracker has already overflowed its
        // smaller upload budget. In that case the generic result is not a
        // usable replay, so CAN recovery is still required.
        if self.vt_replay_resumes_stream() && !self.kitty_inflight.has_unreplayable_command() {
            return None;
        }
        let normalized = self.vt_write_with_normalized(b"\x18").into_owned();
        self.kitty_inflight.discard_unreplayable();
        self.vt_stream_is_ground().then_some(normalized)
    }

    /// How the replay reproduces the parser's incomplete sequence, if it can.
    fn pending_sequence_replay(&self) -> Option<PendingSequenceReplay<'_>> {
        if self.vt_stream_is_ground() {
            return Some(PendingSequenceReplay::None);
        }
        if let Some(pending) = self.vt_boundary.pending_replay() {
            return Some(PendingSequenceReplay::Bytes(pending));
        }
        // A direct Kitty upload may exceed the generic budget; its own
        // tracker retains it up to the image limit.
        self.kitty_inflight.has_partial_command().then_some(PendingSequenceReplay::KittyCommand)
    }

    fn refresh_mouse_mode_revision(&mut self) {
        let next_bits = self.current_mouse_mode_bits();
        let bits_changed = next_bits != self.mouse_mode_bits;
        let tracking_bits = next_bits & 0x0f;
        let format_bits = next_bits >> 4;
        // A bit tuple is sufficient when at most one tracking and wire-format
        // mode is active. When modes overlap, query Ghostty's encoder because
        // its parsed last-set precedence is not represented by the bits.
        // Overlapping wire formats stay ambiguous even with tracking off:
        // the active format must be current before tracking is re-enabled
        // or a replay is serialized.
        let behavior_can_be_ambiguous =
            tracking_bits.count_ones() > 1 || format_bits.count_ones() > 1;
        if !bits_changed && !behavior_can_be_ambiguous {
            return;
        }
        let next_signature = self.mouse_mode_probe.signature(self.raw);
        if bits_changed || next_signature != self.mouse_mode_signature {
            self.mouse_mode_revision = self.mouse_mode_revision.wrapping_add(1);
        }
        self.mouse_mode_bits = next_bits;
        self.mouse_mode_signature = next_signature;
        if let Some(format) = self.mouse_mode_probe.classify_wire_format(self.raw) {
            self.active_mouse_format = format;
        }
    }

    /// Last-set-wins active coordinate wire format (xterm semantics).
    ///
    /// This mirrors Ghostty's parsed precedence, which the boolean DEC mode
    /// flags cannot represent when several format modes are flagged at once.
    pub fn active_mouse_format(&self) -> MouseWireFormat {
        self.active_mouse_format
    }

    /// How many synchronized updates (DEC private mode 2026) the program may
    /// have started so far, counted as the parser meets each `CSI ? 2026 h`.
    /// A reader that looks at the mode only now and then compares it with
    /// the count it last saw: a change means a new update began since, even
    /// when the last one ended and this one started between two looks.
    pub fn synchronized_update_starts(&self) -> u64 {
        self.mouse_mode_change_detector.synchronized_update_starts
    }

    fn current_mouse_mode_bits(&self) -> u8 {
        MOUSE_DEC_MODES
            .into_iter()
            .enumerate()
            .fold(0, |bits, (index, mode)| bits | (u8::from(self.mode(mode, false)) << index))
    }

    /// Whether the current cursor style/blink came from an active DECSCUSR
    /// override rather than the embedder defaults.
    pub fn cursor_overridden(&self) -> bool {
        self.cursor_override.active
    }

    /// Whether a PTY has an active OSC 4 override for this palette index.
    pub fn palette_overridden(&self, index: u8) -> bool {
        self.palette_override.active.get(usize::from(index)).copied().unwrap_or(false)
    }

    /// Monotonic revision for PTY-authored palette or special-color changes.
    pub fn color_revision(&self) -> u64 {
        self.palette_override.revision
    }

    /// Monotonic revision for terminal resets that require byte frontends to
    /// reapply the authoritative palette even when its values are unchanged.
    pub fn color_reapply_revision(&self) -> u64 {
        self.palette_override.reapply_revision
    }

    /// Current effective terminal palette without consuming render damage.
    pub fn effective_palette(&self) -> Result<[Rgb; 256]> {
        terminal_palette(self.raw, sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)
    }

    /// Set host-provided default foreground, background, and cursor colors.
    ///
    /// `None` leaves that channel unchanged.
    pub fn set_default_colors(&mut self, fg: Option<Rgb>, bg: Option<Rgb>, cursor: Option<Rgb>) {
        unsafe {
            if let Some(fg) = fg {
                let color = sys::GhosttyColorRgb { r: fg.r, g: fg.g, b: fg.b };
                sys::ghostty_terminal_set(
                    self.raw,
                    sys::GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND,
                    &color as *const sys::GhosttyColorRgb as *const c_void,
                );
            }
            if let Some(bg) = bg {
                let color = sys::GhosttyColorRgb { r: bg.r, g: bg.g, b: bg.b };
                sys::ghostty_terminal_set(
                    self.raw,
                    sys::GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND,
                    &color as *const sys::GhosttyColorRgb as *const c_void,
                );
            }
            if let Some(cursor) = cursor {
                let color = sys::GhosttyColorRgb { r: cursor.r, g: cursor.g, b: cursor.b };
                sys::ghostty_terminal_set(
                    self.raw,
                    sys::GHOSTTY_TERMINAL_OPT_COLOR_CURSOR,
                    &color as *const sys::GhosttyColorRgb as *const c_void,
                );
            }
        }
    }

    /// Replace all host-provided default color channels. Unlike
    /// [`Self::set_default_colors`], `None` clears an earlier embedder value.
    pub fn replace_default_colors(
        &mut self,
        fg: Option<Rgb>,
        bg: Option<Rgb>,
        cursor: Option<Rgb>,
    ) {
        let fg = fg.map(|color| sys::GhosttyColorRgb { r: color.r, g: color.g, b: color.b });
        let bg = bg.map(|color| sys::GhosttyColorRgb { r: color.r, g: color.g, b: color.b });
        let cursor =
            cursor.map(|color| sys::GhosttyColorRgb { r: color.r, g: color.g, b: color.b });
        unsafe {
            for (option, color) in [
                (sys::GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, fg.as_ref()),
                (sys::GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, bg.as_ref()),
                (sys::GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, cursor.as_ref()),
            ] {
                let pointer = color
                    .map(|color| color as *const sys::GhosttyColorRgb as *const c_void)
                    .unwrap_or(ptr::null());
                sys::ghostty_terminal_set(self.raw, option, pointer);
            }
        }
    }

    /// Set selected entries in the host-provided default palette.
    ///
    /// Unspecified entries use Ghostty's built-in palette. Active OSC 4
    /// overrides remain effective; this only replaces their defaults.
    pub fn set_default_palette(&mut self, overrides: &[Option<Rgb>; 256]) {
        let mut palette = [sys::GhosttyColorRgb::default(); 256];
        unsafe { sys::ghostty_color_palette_default(palette.as_mut_ptr()) };
        for (slot, color) in palette.iter_mut().zip(overrides) {
            if let Some(color) = color {
                *slot = sys::GhosttyColorRgb { r: color.r, g: color.g, b: color.b };
            }
        }
        unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_COLOR_PALETTE,
                palette.as_ptr().cast(),
            );
        }
        self.default_palette_gen = self.default_palette_gen.wrapping_add(1);
    }

    /// Set the cursor defaults used until an application overrides them with
    /// DECSCUSR. `None` leaves that default unchanged.
    pub fn set_default_cursor(&mut self, style: Option<CursorShape>, blink: Option<bool>) {
        unsafe {
            if let Some(style) = style {
                let style = match style {
                    CursorShape::Bar => sys::GHOSTTY_CURSOR_STYLE_BAR,
                    CursorShape::Underline => sys::GHOSTTY_CURSOR_STYLE_UNDERLINE,
                    CursorShape::Block | CursorShape::BlockHollow => {
                        sys::GHOSTTY_CURSOR_STYLE_BLOCK
                    }
                };
                sys::ghostty_terminal_set(
                    self.raw,
                    sys::GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE,
                    &style as *const sys::GhosttyCursorStyle as *const c_void,
                );
            }
            if let Some(blink) = blink {
                sys::ghostty_terminal_set(
                    self.raw,
                    sys::GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK,
                    &blink as *const bool as *const c_void,
                );
            }
        }
    }

    /// Replace both embedder cursor defaults. `None` clears an earlier value
    /// and restores Ghostty's built-in default for that channel.
    pub fn replace_default_cursor(&mut self, style: Option<CursorShape>, blink: Option<bool>) {
        let style = style.map(|style| match style {
            CursorShape::Bar => sys::GHOSTTY_CURSOR_STYLE_BAR,
            CursorShape::Underline => sys::GHOSTTY_CURSOR_STYLE_UNDERLINE,
            CursorShape::Block | CursorShape::BlockHollow => sys::GHOSTTY_CURSOR_STYLE_BLOCK,
        });
        unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_STYLE,
                style
                    .as_ref()
                    .map(|style| style as *const sys::GhosttyCursorStyle as *const c_void)
                    .unwrap_or(ptr::null()),
            );
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_DEFAULT_CURSOR_BLINK,
                blink
                    .as_ref()
                    .map(|blink| blink as *const bool as *const c_void)
                    .unwrap_or(ptr::null()),
            );
        }
    }

    /// Effective foreground, background, and cursor colors.
    ///
    /// Each value includes any active OSC 10/11/12 override and is `None`
    /// when neither the embedder nor the terminal application set it.
    pub fn effective_colors(&self) -> (Option<Rgb>, Option<Rgb>, Option<Rgb>) {
        let color = |data| self.get::<sys::GhosttyColorRgb>(data).ok().map(Rgb::from);
        (
            color(sys::GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND),
            color(sys::GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND),
            color(sys::GHOSTTY_TERMINAL_DATA_COLOR_CURSOR),
        )
    }

    /// Effective cursor visual for the active screen, including DECSCUSR,
    /// alternate-screen state, DEC mode 12, and embedder defaults.
    pub fn effective_cursor_visual(&self) -> Result<(CursorShape, bool)> {
        let shape = match self
            .get::<sys::GhosttyCursorStyle>(sys::GHOSTTY_TERMINAL_DATA_CURSOR_VISUAL_STYLE)?
        {
            sys::GHOSTTY_CURSOR_STYLE_BAR => CursorShape::Bar,
            sys::GHOSTTY_CURSOR_STYLE_UNDERLINE => CursorShape::Underline,
            sys::GHOSTTY_CURSOR_STYLE_BLOCK_HOLLOW => CursorShape::BlockHollow,
            _ => CursorShape::Block,
        };
        let blinking: bool = self.get(sys::GHOSTTY_TERMINAL_DATA_CURSOR_BLINKING)?;
        Ok((shape, blinking))
    }

    /// Opaque semantic cursor activity token. Compare only for inequality;
    /// it advances for DECSCUSR, mode 12, active-screen changes, RIS, and
    /// embedder cursor-default setters even when the resolved pair is equal.
    pub fn cursor_activity(&self) -> Result<u64> {
        self.get(sys::GHOSTTY_TERMINAL_DATA_CURSOR_ACTIVITY)
    }

    /// Dynamic state for process-separated renderers. Application-authored
    /// OSC 4/10/11/12 state remains sparse so the receiving renderer keeps its
    /// own theme. Cursor visual is host-resolved because shape is per-screen,
    /// blink is terminal-global, and DECSCUSR and DEC mode 12 interact.
    pub fn color_overrides(&self) -> TerminalColorOverrides {
        let effective_color = |active: bool, data| {
            active.then(|| self.get::<sys::GhosttyColorRgb>(data).ok().map(Rgb::from)).flatten()
        };
        let palette = self
            .get_palette(sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)
            .map(|effective| {
                std::array::from_fn(|index| {
                    self.color_overrides
                        .palette_authored(index)
                        .then(|| effective.get(index).copied().map(Rgb::from))
                        .flatten()
                })
            })
            .unwrap_or([None; 256]);
        TerminalColorOverrides {
            foreground: effective_color(
                self.color_overrides.foreground,
                sys::GHOSTTY_TERMINAL_DATA_COLOR_FOREGROUND,
            ),
            background: effective_color(
                self.color_overrides.background,
                sys::GHOSTTY_TERMINAL_DATA_COLOR_BACKGROUND,
            ),
            cursor: effective_color(
                self.color_overrides.cursor,
                sys::GHOSTTY_TERMINAL_DATA_COLOR_CURSOR,
            ),
            // A valid terminal always exposes its cursor visual; a failed
            // read reports none instead of ending the process.
            cursor_visual: self.effective_cursor_visual().ok(),
            palette,
        }
    }

    fn get_palette(&self, data: sys::GhosttyTerminalData) -> Result<[sys::GhosttyColorRgb; 256]> {
        let mut output = [sys::GhosttyColorRgb::default(); 256];
        check(unsafe { sys::ghostty_terminal_get(self.raw, data, output.as_mut_ptr().cast()) })?;
        Ok(output)
    }

    /// Cursor position (column, row), zero-indexed within the active area.
    pub fn cursor_position(&self) -> Option<(u16, u16)> {
        let x = self.get::<u16>(sys::GHOSTTY_TERMINAL_DATA_CURSOR_X).ok()?;
        let y = self.get::<u16>(sys::GHOSTTY_TERMINAL_DATA_CURSOR_Y).ok()?;
        Some((x, y))
    }

    fn cursor_pending_wrap(&self) -> bool {
        self.get::<bool>(sys::GHOSTTY_TERMINAL_DATA_CURSOR_PENDING_WRAP).unwrap_or(true)
    }

    fn active_logical_line_start_row(&self, mut y: u16) -> Option<u16> {
        while y > 0 && self.active_row_wrap_continuation(y)? {
            y = y.saturating_sub(1);
        }
        Some(y)
    }

    fn active_row_wrap_continuation(&self, y: u16) -> Option<bool> {
        self.row_flag(
            sys::GHOSTTY_POINT_TAG_ACTIVE,
            u64::from(y),
            sys::GHOSTTY_ROW_DATA_WRAP_CONTINUATION,
        )
    }

    fn active_row_prompt_semantic(&self, y: u16) -> Option<sys::GhosttyRowSemanticPrompt> {
        self.row_prompt_semantic(sys::GHOSTTY_POINT_TAG_ACTIVE, u64::from(y))
    }

    fn history_row_prompt_semantic(&self, y: u32) -> Option<sys::GhosttyRowSemanticPrompt> {
        self.row_prompt_semantic(sys::GHOSTTY_POINT_TAG_HISTORY, u64::from(y))
    }

    fn row_prompt_semantic(
        &self,
        tag: sys::GhosttyPointTag,
        y: u64,
    ) -> Option<sys::GhosttyRowSemanticPrompt> {
        let grid_ref = self.grid_ref(tag, 0, y)?;
        let mut row = sys::GhosttyRow::default();
        check(unsafe { sys::ghostty_grid_ref_row(&grid_ref, &mut row) }).ok()?;
        let mut semantic = sys::GHOSTTY_ROW_SEMANTIC_NONE;
        check(unsafe {
            sys::ghostty_row_get(
                row,
                sys::GHOSTTY_ROW_DATA_SEMANTIC_PROMPT,
                (&mut semantic as *mut sys::GhosttyRowSemanticPrompt).cast(),
            )
        })
        .ok()?;
        Some(semantic)
    }

    pub fn resize(
        &mut self,
        cols: u16,
        rows: u16,
        cell_width_px: u32,
        cell_height_px: u32,
    ) -> Result<()> {
        let reflows = (cols.max(1), rows.max(1)) != (self.cols(), self.rows());
        check(unsafe {
            sys::ghostty_terminal_resize(
                self.raw,
                cols.max(1),
                rows.max(1),
                cell_width_px,
                cell_height_px,
            )
        })?;
        self.hooks.size = sys::GhosttySizeReportSize {
            rows: rows.max(1),
            columns: cols.max(1),
            cell_width: cell_width_px,
            cell_height: cell_height_px,
        };
        if reflows {
            self.prompt_clear_may_wait = true;
            self.bump_history_epoch();
            self.reset_history_anchor();
            self.history_markers_reflowed();
        }
        Ok(())
    }

    /// Copy the active screen's Kitty image storage into owned Rust values.
    pub fn kitty_graphics_snapshot(&self) -> Result<KittyGraphicsSnapshot> {
        kitty::snapshot(self, &mut Default::default(), true)
    }

    /// Restore number aliases after replaying Kitty images by stable ID.
    pub fn restore_kitty_image_aliases(&mut self, aliases: &[KittyImageAlias]) -> Result<()> {
        if aliases.is_empty() {
            return Ok(());
        }

        let mut graphics: sys::GhosttyKittyGraphics = ptr::null_mut();
        check(unsafe {
            sys::ghostty_terminal_get(
                self.raw,
                sys::GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
                (&mut graphics as *mut sys::GhosttyKittyGraphics).cast(),
            )
        })?;
        if graphics.is_null() {
            return Err(Error::NoValue);
        }

        for alias in aliases {
            if unsafe { sys::ghostty_kitty_graphics_image(graphics, alias.image_id) }.is_null() {
                return Err(Error::NoValue);
            }
        }
        for alias in aliases {
            check(unsafe {
                sys::ghostty_kitty_graphics_image_set_number(
                    graphics,
                    alias.image_id,
                    alias.image_number,
                )
            })?;
        }
        Ok(())
    }

    /// Apply one complete replay sidecar and byte stream to this terminal.
    pub fn apply_vt_replay(&mut self, replay: &VtReplay) -> Result<()> {
        self.apply_vt_replay_parts(&replay.bytes, &replay.kitty_image_aliases, replay.kitty_state)?;
        self.vt_write(&replay.pending_sequence);
        Ok(())
    }

    /// Apply replay bytes and their non-VT sidecar through the same ordering
    /// used by owned [`VtReplay`] values. The caller writes the replay's
    /// `pending_sequence` afterwards, after any sequences of its own.
    pub fn apply_vt_replay_parts(
        &mut self,
        bytes: &[u8],
        kitty_image_aliases: &[KittyImageAlias],
        kitty_state: KittyReplayState,
    ) -> Result<()> {
        let kitty_state = kitty_state.validate_for_replay(bytes.len())?;
        self.set_kitty_graphics_limits(kitty_state.limits)?;
        let cursor_offset =
            usize::try_from(kitty_state.replay_cursor_offset).unwrap_or(bytes.len());
        let (before, after) = bytes.split_at_checked(cursor_offset).ok_or(Error::InvalidValue)?;
        self.vt_write(before);
        self.set_kitty_image_id_cursors(kitty_state.replay_next_image_ids)?;
        self.vt_write(after);
        // Protocol-v1/v2 peers cannot carry the replay sidecar. Their safe
        // compatibility state disables graphics, so aliases for discarded
        // replay images must also be discarded.
        if kitty_state.limits != KittyGraphicsLimits::disabled() {
            self.restore_kitty_image_aliases(kitty_image_aliases)?;
        }
        self.set_kitty_image_id_cursors(kitty_state.next_image_ids)
    }

    fn kitty_replay_state(&self, replay_cursor_offset: u32) -> Result<KittyReplayState> {
        let raw: sys::GhosttyTerminalKittyImageIdCursorState =
            self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_ID_CURSORS)?;
        Ok(KittyReplayState {
            limits: self.kitty_graphics_limits()?,
            replay_cursor_offset,
            replay_next_image_ids: KittyImageIdCursors {
                primary: raw.replay.primary,
                alternate: raw.replay.alternate,
            }
            .validate()?,
            next_image_ids: KittyImageIdCursors {
                primary: raw.next.primary,
                alternate: raw.next.alternate,
            }
            .validate()?,
        })
    }

    fn set_kitty_image_id_cursors(&mut self, cursors: KittyImageIdCursors) -> Result<()> {
        let cursors = cursors.validate()?;
        let raw = sys::GhosttyTerminalKittyImageIdCursors {
            primary: cursors.primary,
            alternate: cursors.alternate,
        };
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_ID_CURSORS,
                (&raw as *const sys::GhosttyTerminalKittyImageIdCursors).cast(),
            )
        })
    }

    pub fn kitty_graphics_limits(&self) -> Result<KittyGraphicsLimits> {
        Ok(KittyGraphicsLimits {
            image_bytes: self.kitty_image_storage_limit()?,
            inflight_bytes: self.kitty_inflight_storage_limit(),
            images: self.kitty_image_count_limit()?,
            placements: self.kitty_placement_count_limit()?,
        })
    }

    /// Names the terminfo entry this terminal's program runs as (its TERM),
    /// which an XTGETTCAP "TN" query reports, as Ghostty does. An empty name
    /// leaves the query unanswered; libghostty refuses names over 128 bytes.
    pub fn set_terminfo_name(&mut self, name: &str) -> Result<()> {
        let value = sys::GhosttyString { ptr: name.as_ptr(), len: name.len() };
        // SAFETY: libghostty copies the string before the call returns.
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_TERMINFO_NAME,
                (&value as *const sys::GhosttyString).cast(),
            )
        })
    }

    /// Apply all Kitty limits through one shared path. Returns whether native
    /// image or placement content changed.
    pub fn set_kitty_graphics_limits(&mut self, limits: KittyGraphicsLimits) -> Result<bool> {
        let limits = limits.validate()?;
        let generation = self.kitty_graphics_generation()?;
        self.set_kitty_inflight_storage_limit(limits.inflight_bytes);
        self.set_kitty_image_count_limit(limits.images)?;
        if self.set_kitty_placement_count_limit(limits.placements).is_err() {
            // Placement reductions preserve visible state by default. Under
            // pressure, release the old scene before installing the bound.
            self.set_kitty_image_storage_limit(0)?;
            self.set_kitty_placement_count_limit(limits.placements)?;
        }
        // Run after count eviction even when the byte value is unchanged so
        // the replay pixel cache is pruned against native ownership.
        self.set_kitty_image_storage_limit(limits.image_bytes)?;
        Ok(self.kitty_graphics_generation()? != generation)
    }

    /// Set the active terminal's bounded Kitty image storage in bytes.
    pub fn set_kitty_image_storage_limit(&mut self, bytes: u64) -> Result<()> {
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT,
                (&bytes as *const u64).cast(),
            )
        })?;

        // Lowering libghostty's limit evicts native images immediately. Keep
        // the replay-side pixel copy at the same boundary instead of waiting
        // for some later replay to notice those evictions.
        let mut pixel_cache = std::mem::take(&mut self.kitty_replay_pixel_cache.0);
        let snapshot = kitty::snapshot(self, &mut pixel_cache, true);
        if snapshot.is_err() {
            pixel_cache.clear();
        }
        self.kitty_replay_pixel_cache.0 = pixel_cache;
        snapshot.map(|_| ())
    }

    pub fn kitty_image_storage_limit(&self) -> Result<u64> {
        self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_STORAGE_LIMIT)
    }

    /// Set the total bytes retained while tracking a chunked Kitty upload.
    ///
    /// The completed prefix and current command share this one limit.
    pub fn set_kitty_inflight_storage_limit(&mut self, bytes: u64) {
        let bounded = usize::try_from(bytes.min(KITTY_INFLIGHT_REPLAY_MAX_BYTES as u64))
            .unwrap_or(KITTY_INFLIGHT_REPLAY_MAX_BYTES);
        self.kitty_inflight.set_max_bytes(bounded);
    }

    /// Whether a Kitty image upload is being assembled: a chunked
    /// transmission still loading, or a Kitty command not yet terminated. A
    /// limit change while one is can drop its retained bytes.
    pub fn kitty_upload_in_progress(&self) -> bool {
        self.kitty_inflight.loading || self.kitty_inflight.has_partial_command()
    }

    pub fn kitty_inflight_storage_limit(&self) -> u64 {
        self.kitty_inflight.max_bytes() as u64
    }

    /// Content generation for the active screen's Kitty image store.
    pub fn kitty_graphics_generation(&self) -> Result<u64> {
        kitty::generation(self)
    }

    /// Set the active terminal's maximum number of stored Kitty images.
    pub fn set_kitty_image_count_limit(&mut self, count: u64) -> Result<()> {
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_COUNT_LIMIT,
                (&count as *const u64).cast(),
            )
        })
    }

    pub fn kitty_image_count_limit(&self) -> Result<u64> {
        self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_COUNT_LIMIT)
    }

    /// Set the active terminal's maximum number of Kitty placements.
    pub fn set_kitty_placement_count_limit(&mut self, count: u64) -> Result<()> {
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_KITTY_PLACEMENT_COUNT_LIMIT,
                (&count as *const u64).cast(),
            )
        })
    }

    pub fn kitty_placement_count_limit(&self) -> Result<u64> {
        self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_PLACEMENT_COUNT_LIMIT)
    }

    /// Whether file, temporary-file, or shared-memory image media are enabled.
    ///
    /// cmux enables only direct (`t=d`) payloads, so this is `(false, false,
    /// false)` for terminals created by [`Terminal::new`].
    pub fn kitty_external_image_media_enabled(&self) -> Result<(bool, bool, bool)> {
        // The temporary-file medium reports its allowed directory as a
        // GhosttyString (empty while disabled), never a bool. Reading it into
        // a bool would let Ghostty write 16 bytes into a 1-byte slot.
        let temp_file_directory: sys::GhosttyString =
            self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_TEMP_FILE)?;
        Ok((
            self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_FILE)?,
            temp_file_directory.len > 0,
            self.get(sys::GHOSTTY_TERMINAL_DATA_KITTY_IMAGE_MEDIUM_SHARED_MEM)?,
        ))
    }

    fn get<T: Default>(&self, data: sys::GhosttyTerminalData) -> Result<T> {
        let mut out = T::default();
        check(unsafe {
            sys::ghostty_terminal_get(self.raw, data, &mut out as *mut T as *mut c_void)
        })?;
        Ok(out)
    }

    pub fn cols(&self) -> u16 {
        self.get::<u16>(sys::GHOSTTY_TERMINAL_DATA_COLS).unwrap_or(0)
    }

    pub fn rows(&self) -> u16 {
        self.get::<u16>(sys::GHOSTTY_TERMINAL_DATA_ROWS).unwrap_or(0)
    }

    pub fn active_screen(&self) -> Screen {
        match self.get::<sys::GhosttyTerminalScreen>(sys::GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN) {
            Ok(sys::GHOSTTY_TERMINAL_SCREEN_ALTERNATE) => Screen::Alternate,
            _ => Screen::Primary,
        }
    }

    /// Whether shell integration itself marked the primary screen as at a
    /// prompt (OSC 133 prompt or input), with no guess from cell contents.
    pub fn prompt_is_marked(&self) -> bool {
        self.active_screen() != Screen::Alternate
            && matches!(
                self.prompt_semantic.semantic(Screen::Primary),
                PromptSemantic::Prompt
                    | PromptSemantic::Input
                    | PromptSemantic::InputUntilEndOfLine
            )
    }

    /// Whether OSC 133 metadata identifies the cursor as an active shell
    /// prompt. libghostty-vt exposes persisted row/cell semantics but not the
    /// live cursor semantic, so the wrapper also retains OSC 133's current
    /// prompt phase across cursor movement and soft wrapping. Terminals without
    /// shell integration conservatively return false.
    pub fn cursor_is_at_prompt(&self) -> bool {
        if self.active_screen() == Screen::Alternate {
            return false;
        }
        match self.prompt_semantic.semantic(Screen::Primary) {
            PromptSemantic::Prompt
            | PromptSemantic::Input
            | PromptSemantic::InputUntilEndOfLine => return true,
            PromptSemantic::Output => return false,
            PromptSemantic::Unknown => {}
        }
        let Some((x, y)) = self.cursor_position() else {
            return false;
        };
        let Some(grid_ref) = self.grid_ref(sys::GHOSTTY_POINT_TAG_ACTIVE, x, u64::from(y)) else {
            return false;
        };

        let mut row = sys::GhosttyRow::default();
        if check(unsafe { sys::ghostty_grid_ref_row(&grid_ref, &mut row) }).is_err() {
            return false;
        }
        let mut row_semantic = sys::GHOSTTY_ROW_SEMANTIC_NONE;
        if check(unsafe {
            sys::ghostty_row_get(
                row,
                sys::GHOSTTY_ROW_DATA_SEMANTIC_PROMPT,
                (&mut row_semantic as *mut sys::GhosttyRowSemanticPrompt).cast(),
            )
        })
        .is_ok()
            && row_semantic != sys::GHOSTTY_ROW_SEMANTIC_NONE
        {
            return true;
        }

        let mut cell = sys::GhosttyCell::default();
        if check(unsafe { sys::ghostty_grid_ref_cell(&grid_ref, &mut cell) }).is_err() {
            return false;
        }
        let mut cell_semantic = sys::GHOSTTY_CELL_SEMANTIC_OUTPUT;
        check(unsafe {
            sys::ghostty_cell_get(
                cell,
                sys::GHOSTTY_CELL_DATA_SEMANTIC_CONTENT,
                (&mut cell_semantic as *mut sys::GhosttyCellSemanticContent).cast(),
            )
        })
        .is_ok()
            && matches!(
                cell_semantic,
                sys::GHOSTTY_CELL_SEMANTIC_INPUT | sys::GHOSTTY_CELL_SEMANTIC_PROMPT
            )
    }

    /// Monotonic revision of recognized OSC 133 prompt-phase markers.
    pub fn prompt_semantic_revision(&self) -> u64 {
        self.prompt_semantic.revision()
    }

    /// Whether any mouse tracking mode is enabled by the application.
    pub fn mouse_tracking(&self) -> bool {
        self.get::<bool>(sys::GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING).unwrap_or(false)
    }

    pub fn pointer_semantic_snapshot(&self) -> TerminalPointerSemanticSnapshot {
        TerminalPointerSemanticSnapshot {
            terminal_instance_id: self.instance_id,
            mouse_mode_revision: self.mouse_mode_revision,
            mouse_tracking: self.mouse_tracking(),
            active_mouse_format: self.active_mouse_format,
            active_screen: self.active_screen(),
            cols: self.cols(),
            rows: self.rows(),
        }
    }

    /// Number of scrollback rows above the viewport.
    pub fn scrollback_rows(&self) -> usize {
        self.get::<usize>(sys::GHOSTTY_TERMINAL_DATA_SCROLLBACK_ROWS).unwrap_or(0)
    }

    /// Change the primary screen's scrollback storage limit in bytes (the
    /// same budget [`Terminal::new`] takes). Lowering it drops the oldest
    /// complete pages at once; raising it lets history grow again.
    pub fn set_scrollback_max_bytes(&mut self, max_bytes: usize) -> Result<()> {
        let previous_rows = self.scrollback_rows();
        check(unsafe {
            sys::ghostty_terminal_set(
                self.raw,
                sys::GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES,
                (&max_bytes as *const usize).cast(),
            )
        })?;
        if self.scrollback_rows() != previous_rows {
            self.bump_history_epoch();
            self.reset_history_anchor();
        }
        Ok(())
    }

    /// Resident bytes of the primary screen's pages (screen and scrollback),
    /// `None` when libghostty-vt cannot report it.
    pub fn primary_resident_bytes(&self) -> Option<u64> {
        // SAFETY: an all-zero GhosttyTerminalMemoryUsage is a valid value of
        // the plain C struct; `size` is then set to the struct size the
        // getter requires.
        let mut usage: sys::GhosttyTerminalMemoryUsage = unsafe { std::mem::zeroed() };
        usage.size = size_of::<sys::GhosttyTerminalMemoryUsage>();
        check(unsafe {
            sys::ghostty_terminal_get(
                self.raw,
                sys::GHOSTTY_TERMINAL_DATA_MEMORY_USAGE,
                (&mut usage as *mut sys::GhosttyTerminalMemoryUsage).cast(),
            )
        })
        .ok()?;
        Some(usage.primary_resident_bytes)
    }

    /// Number of retained history rows, saturated to the protocol's `u32`.
    pub fn history_rows(&self) -> u32 {
        u32::try_from(self.scrollback_rows()).unwrap_or(u32::MAX)
    }

    /// Read styled retained rows without moving the viewport or consuming
    /// terminal/render damage.
    ///
    /// `start` is zero-based from the oldest retained row. Reads clamp at the
    /// current history length, so an evicted or past-the-end start returns an
    /// empty page. This uses Ghostty's read-only history-coordinate grid refs;
    /// it never scrolls the shared viewport or updates a render state.
    pub fn styled_history_rows(&self, start: u32, count: u16) -> Result<Vec<Vec<Cell>>> {
        let palette = terminal_palette(self.raw, sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)?;
        let mut reader = GridCellReader::new(&palette);
        self.styled_history_rows_with(start, count, |grid_ref| reader.read(grid_ref))
    }

    /// [`Self::styled_history_rows`] as it was before page runs and the
    /// batched reader: two history lookups a row, then the per-cell read,
    /// field by field. The oracle (and the bench's "before") the fast path is
    /// held to.
    #[cfg(test)]
    #[allow(
        clippy::arithmetic_side_effects,
        reason = "test-only oracle: the old loop kept verbatim; end > start and cols > 0 are checked before each subtraction"
    )]
    pub(crate) fn styled_history_rows_per_cell(
        &self,
        start: u32,
        count: u16,
    ) -> Result<Vec<Vec<Cell>>> {
        let total = self.history_rows();
        if count == 0 || start >= total {
            return Ok(Vec::new());
        }

        let palette = terminal_palette(self.raw, sys::GHOSTTY_TERMINAL_DATA_COLOR_PALETTE)?;
        let end = start.saturating_add(u32::from(count)).min(total);
        let cols = self.cols();
        let mut rows = Vec::with_capacity((end - start) as usize);
        let mut grapheme_buf = Vec::new();

        for y in start..end {
            let mut row = Vec::with_capacity(cols as usize);
            let first = if cols == 0 { None } else { Some(self.history_grid_ref(0, y)?) };
            let whole_row = first.filter(|first| {
                cols == 1
                    || self.history_grid_ref(cols - 1, y).is_ok_and(|last| {
                        last.node == first.node && last.y == first.y && last.x == cols - 1
                    })
            });
            for x in 0..cols {
                let grid_ref = match whole_row {
                    Some(first) => sys::GhosttyGridRef { x, ..first },
                    None => self.history_grid_ref(x, y)?,
                };
                row.push(read_grid_ref_cell(&grid_ref, &palette, &mut grapheme_buf)?);
            }
            rows.push(row);
        }
        Ok(rows)
    }

    fn styled_history_rows_with(
        &self,
        start: u32,
        count: u16,
        mut read: impl FnMut(&sys::GhosttyGridRef) -> Result<Cell>,
    ) -> Result<Vec<Vec<Cell>>> {
        let total = self.history_rows();
        if count == 0 || start >= total {
            return Ok(Vec::new());
        }

        let end = start.saturating_add(u32::from(count)).min(total);
        let cols = self.cols();
        let mut rows = Vec::with_capacity(end.saturating_sub(start) as usize);
        if cols == 0 {
            rows.resize_with(end.saturating_sub(start) as usize, Vec::new);
            return Ok(rows);
        }

        #[cfg(test)]
        let runs = if FORCE_BISECT_RUNS.with(std::cell::Cell::get) {
            self.history_row_runs_bisect(start, end)?
        } else {
            self.history_row_runs(start, end)?
        };
        #[cfg(not(test))]
        let runs = self.history_row_runs(start, end)?;
        for run in runs {
            // Every row of a run is on one page, and a page's rows are all
            // as wide as the page, so the run tells whether each column is
            // on its row. A page narrower than the terminal (a reflow not
            // done yet) takes the checked lookup for each cell, as before.
            let whole_rows = run.wide;
            for offset in 0..run.len {
                let y = run.start.saturating_add(u32::from(offset));
                let first =
                    sys::GhosttyGridRef { y: run.first.y.saturating_add(offset), ..run.first };
                let mut row = Vec::with_capacity(usize::from(cols));
                for x in 0..cols {
                    let grid_ref = if whole_rows {
                        sys::GhosttyGridRef { x, ..first }
                    } else {
                        self.history_grid_ref(x, y)?
                    };
                    row.push(read(&grid_ref)?);
                }
                rows.push(row);
            }
        }
        Ok(rows)
    }

    /// The grid ref of history cell (`x`, `y`), `y` from the oldest
    /// retained row.
    fn history_grid_ref(&self, x: u16, y: u32) -> Result<sys::GhosttyGridRef> {
        let point = sys::GhosttyPoint {
            tag: sys::GHOSTTY_POINT_TAG_HISTORY,
            value: sys::GhosttyPointValue { coordinate: sys::GhosttyPointCoordinate { x, y } },
        };
        let mut grid_ref = sys::GhosttyGridRef::default();
        #[cfg(test)]
        HISTORY_GRID_LOOKUPS.with(|lookups| lookups.set(lookups.get() + 1));
        check(unsafe { sys::ghostty_terminal_grid_ref(self.raw, point, &mut grid_ref) })?;
        #[cfg(test)]
        record_lookup_node(&grid_ref);
        Ok(grid_ref)
    }

    /// Terminal title as set by OSC 0/2, if any.
    pub fn title(&self) -> Option<String> {
        let s: sys::GhosttyString = self.get(sys::GHOSTTY_TERMINAL_DATA_TITLE).ok()?;
        if s.len == 0 || s.ptr.is_null() {
            return None;
        }
        let bytes = unsafe { std::slice::from_raw_parts(s.ptr, s.len) };
        Some(String::from_utf8_lossy(bytes).into_owned())
    }

    /// Working directory reported via OSC 7, if any.
    pub fn pwd(&self) -> Option<String> {
        let s: sys::GhosttyString = self.get(sys::GHOSTTY_TERMINAL_DATA_PWD).ok()?;
        if s.len == 0 || s.ptr.is_null() {
            return None;
        }
        let bytes = unsafe { std::slice::from_raw_parts(s.ptr, s.len) };
        Some(String::from_utf8_lossy(bytes).into_owned())
    }

    /// Whether [`Terminal::pwd`] would return `expected`, without building a
    /// `String`. A pwd that is not valid UTF-8 never matches here (`pwd`
    /// returns it lossily), so a caller then falls back to `pwd`.
    pub fn pwd_is(&self, expected: Option<&str>) -> bool {
        let current: Option<sys::GhosttyString> = self
            .get(sys::GHOSTTY_TERMINAL_DATA_PWD)
            .ok()
            .filter(|s: &sys::GhosttyString| s.len != 0 && !s.ptr.is_null());
        match (current, expected) {
            (None, None) => true,
            (Some(s), Some(expected)) => {
                // SAFETY: the terminal owns `len` bytes at `ptr` until its
                // next write, and `&self` rules a write out for this borrow.
                let bytes = unsafe { std::slice::from_raw_parts(s.ptr, s.len) };
                bytes == expected.as_bytes()
            }
            _ => false,
        }
    }

    /// Query a terminal mode (DEC private when `ansi` is false).
    pub fn mode(&self, mode: u16, ansi: bool) -> bool {
        let mut config = sys::GhosttyTerminalModeConfig {
            mode: sys::ghostty_mode_new(mode, ansi),
            value: false,
        };
        let result = unsafe {
            sys::ghostty_terminal_get(
                self.raw,
                sys::GHOSTTY_TERMINAL_DATA_MODE,
                (&mut config as *mut sys::GhosttyTerminalModeConfig).cast(),
            )
        };
        result == sys::GHOSTTY_SUCCESS && config.value
    }

    pub fn scroll_delta(&mut self, delta: isize) {
        let behavior = sys::GhosttyTerminalScrollViewport {
            tag: sys::GHOSTTY_TERMINAL_SCROLL_VIEWPORT_DELTA,
            value: sys::GhosttyTerminalScrollViewportValue { delta },
        };
        // GHOSTTY_INVALID_VALUE only for an unknown tag; these are known.
        let _ = unsafe { sys::ghostty_terminal_scroll_viewport(self.raw, behavior) };
    }

    pub fn scroll_to_bottom(&mut self) {
        let behavior = sys::GhosttyTerminalScrollViewport {
            tag: sys::GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM,
            value: sys::GhosttyTerminalScrollViewportValue { delta: 0 },
        };
        let _ = unsafe { sys::ghostty_terminal_scroll_viewport(self.raw, behavior) };
    }

    /// Scrollbar geometry for the current viewport. The engine notes this
    /// can be expensive for arbitrary scroll positions; call it once per
    /// frame at most.
    pub fn scrollbar(&self) -> Option<Scrollbar> {
        let raw: sys::GhosttyTerminalScrollbar =
            self.get(sys::GHOSTTY_TERMINAL_DATA_SCROLLBAR).ok()?;
        if raw.total == 0 || raw.len == 0 {
            return None;
        }
        Some(Scrollbar { total: raw.total, offset: raw.offset, len: raw.len })
    }

    fn cell_pixel_size(&self) -> (u32, u32) {
        let cols = u32::from(self.cols().max(1));
        let rows = u32::from(self.rows().max(1));
        let width = self.get::<u32>(sys::GHOSTTY_TERMINAL_DATA_WIDTH_PX).unwrap_or(cols);
        let height = self.get::<u32>(sys::GHOSTTY_TERMINAL_DATA_HEIGHT_PX).unwrap_or(rows);
        (width.checked_div(cols).unwrap_or(1).max(1), height.checked_div(rows).unwrap_or(1).max(1))
    }

    fn grid_ref(&self, tag: sys::GhosttyPointTag, x: u16, y: u64) -> Option<sys::GhosttyGridRef> {
        let y = u32::try_from(y).ok()?;
        let point = sys::GhosttyPoint {
            tag,
            value: sys::GhosttyPointValue { coordinate: sys::GhosttyPointCoordinate { x, y } },
        };
        let mut out = sys::GhosttyGridRef::default();
        #[cfg(test)]
        GRID_LOOKUPS.with(|lookups| lookups.set(lookups.get() + 1));
        let result = unsafe { sys::ghostty_terminal_grid_ref(self.raw, point, &mut out) };
        #[cfg(test)]
        if result == sys::GHOSTTY_SUCCESS {
            record_lookup_node(&out);
        }
        (result == sys::GHOSTTY_SUCCESS).then_some(out)
    }

    fn format(&mut self, opts: FormatterTerminalOptions) -> Result<Vec<u8>> {
        let formatter = opts.new_formatter(self.raw)?;
        let result = (|| {
            let mut needed: usize = 0;
            let query = unsafe {
                sys::ghostty_formatter_format_buf(formatter, ptr::null_mut(), 0, &mut needed)
            };
            if query != sys::GHOSTTY_OUT_OF_SPACE && query != sys::GHOSTTY_SUCCESS {
                check(query)?;
            }
            let mut buf = vec![0u8; needed.max(1)];
            let mut written: usize = 0;
            check(unsafe {
                sys::ghostty_formatter_format_buf(
                    formatter,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &mut written,
                )
            })?;
            buf.truncate(written);
            Ok(buf)
        })();
        unsafe { sys::ghostty_formatter_free(formatter) };
        result
    }

    fn format_bounded(
        &mut self,
        opts: FormatterTerminalOptions,
        max_bytes: usize,
    ) -> Result<Option<Vec<u8>>> {
        let formatter = opts.new_formatter(self.raw)?;
        let result = (|| {
            let mut needed: usize = 0;
            let query = unsafe {
                sys::ghostty_formatter_format_buf(formatter, ptr::null_mut(), 0, &mut needed)
            };
            if query != sys::GHOSTTY_OUT_OF_SPACE && query != sys::GHOSTTY_SUCCESS {
                check(query)?;
            }
            if needed > max_bytes {
                return Ok(None);
            }
            let mut buf = vec![0u8; needed.max(1)];
            let mut written: usize = 0;
            check(unsafe {
                sys::ghostty_formatter_format_buf(
                    formatter,
                    buf.as_mut_ptr(),
                    buf.len(),
                    &mut written,
                )
            })?;
            buf.truncate(written);
            Ok(Some(buf))
        })();
        unsafe { sys::ghostty_formatter_free(formatter) };
        result
    }
}

fn configure_kitty_graphics(raw: sys::GhosttyTerminal) -> Result<()> {
    for (option, limit) in [
        (sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_STORAGE_LIMIT, &DEFAULT_KITTY_IMAGE_STORAGE_LIMIT),
        (sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_COUNT_LIMIT, &DEFAULT_KITTY_IMAGE_COUNT_LIMIT),
        (
            sys::GHOSTTY_TERMINAL_OPT_KITTY_PLACEMENT_COUNT_LIMIT,
            &DEFAULT_KITTY_PLACEMENT_COUNT_LIMIT,
        ),
    ] {
        check(unsafe { sys::ghostty_terminal_set(raw, option, (limit as *const u64).cast()) })?;
    }
    let disabled = false;
    for option in [
        sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_FILE,
        sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_SHARED_MEM,
    ] {
        check(unsafe {
            sys::ghostty_terminal_set(raw, option, (&disabled as *const bool).cast())
        })?;
    }
    // The temporary-file medium takes a GhosttyString directory; NULL disables
    // it. A pointer to a bool would be read as a 16-byte string.
    check(unsafe {
        sys::ghostty_terminal_set(
            raw,
            sys::GHOSTTY_TERMINAL_OPT_KITTY_IMAGE_MEDIUM_TEMP_FILE,
            ptr::null(),
        )
    })?;
    Ok(())
}

impl Drop for Terminal {
    fn drop(&mut self) {
        unsafe {
            sys::ghostty_tracked_grid_ref_free(self.history_anchor);
            self.history_anchor = ptr::null_mut();
            self.history_markers.release();
            // Clear callbacks first so a hypothetical late invocation can't
            // touch the freed Box.
            callbacks::uninstall(self.raw);
            sys::ghostty_terminal_free(self.raw);
        }
    }
}

#[cfg(test)]
thread_local! {
    /// Tests: text layouts (formatter passes) since the thread started.
    static REPLAY_TEXT_LAYOUTS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Tests: lay the text out twice, as before the reuse.
    static FORCE_TWO_PASS: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Tests: read history by the old bisection, the bench's "before".
    static FORCE_BISECT_RUNS: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    /// Tests: history grid lookups `styled_history_rows` made.
    static HISTORY_GRID_LOOKUPS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    /// Tests: grid lookups (`grid_ref`, each a page-list walk) since the thread started.
    pub(crate) static GRID_LOOKUPS: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
}

#[cfg(test)]
#[path = "styled_history_tests.rs"]
mod styled_history_tests;

#[cfg(test)]
#[path = "replay_layout_tests.rs"]
mod replay_layout_tests;

#[cfg(test)]
#[path = "prompt_clear_tests.rs"]
mod prompt_clear_tests;

#[cfg(test)]
#[path = "alternate_replay_tests.rs"]
mod alternate_replay_tests;

#[cfg(test)]
#[path = "window_replay_tests.rs"]
mod window_replay_tests;

#[path = "terminal_history.rs"]
mod history;
pub use history::{HistoryPage, HistoryPages, HistorySnapshot, MarkerError};

#[cfg(test)]
#[path = "vt_write_breakdown_tests.rs"]
mod vt_write_breakdown_tests;
