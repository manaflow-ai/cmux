use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::c_void;
use std::io::Cursor;
use std::mem::size_of;
use std::ptr;
use std::sync::{Arc, OnceLock};

use ghostty_vt_sys as sys;

use crate::terminal::Terminal;
use crate::{Error, Result, check};

pub const MAX_KITTY_IMAGE_BYTES: usize = 10_000_000;
pub const MAX_KITTY_IMAGES: u64 = 4_096;
pub const MAX_KITTY_PLACEMENTS: u64 = 16_384;
const KITTY_INFLIGHT_REPLAY_FRAMING_MAX_BYTES: u64 = 256 * 1024;

/// Wire bytes reserved for an incomplete direct upload with this decoded-byte
/// allowance. The reservation covers exact base64 expansion and a proportional
/// share of the bounded command-framing headroom.
pub const fn kitty_inflight_replay_limit_for_image_bytes(image_bytes: u64) -> u64 {
    let maximum = MAX_KITTY_IMAGE_BYTES as u64;
    let bounded = if image_bytes < maximum { image_bytes } else { maximum };
    let encoded = bounded.div_ceil(3).saturating_mul(4);
    let framing = bounded.saturating_mul(KITTY_INFLIGHT_REPLAY_FRAMING_MAX_BYTES).div_ceil(maximum);
    encoded.saturating_add(framing)
}

/// Maximum retained byte prefix for a valid incomplete direct Kitty upload.
pub const KITTY_INFLIGHT_REPLAY_MAX_BYTES: usize = {
    let encoded = MAX_KITTY_IMAGE_BYTES.div_ceil(3).saturating_mul(4);
    encoded.saturating_add(256 * 1024)
};
const PNG_SIGNATURE: &[u8; 8] = b"\x89PNG\r\n\x1a\n";

/// Bounded copy of a Kitty direct transmission that libghostty is still
/// assembling. A fresh attach terminal must consume this exact prefix before
/// it can understand later continuation chunks from the live byte stream.
pub(crate) struct KittyInFlightTracker {
    scan: KittyStreamScan,
    prefix: Vec<u8>,
    pub(crate) loading: bool,
    overflowed: bool,
    max_bytes: usize,
}

impl Default for KittyInFlightTracker {
    fn default() -> Self {
        Self {
            scan: KittyStreamScan::Ground,
            prefix: Vec::new(),
            loading: false,
            overflowed: false,
            max_bytes: KITTY_INFLIGHT_REPLAY_MAX_BYTES,
        }
    }
}

impl KittyInFlightTracker {
    pub(crate) fn is_ground(&self) -> bool {
        matches!(self.scan, KittyStreamScan::Ground)
    }

    /// Original byte-at-a-time write, kept as the exactness reference.
    pub(crate) fn write_reference(&mut self, data: &[u8]) {
        for &byte in data {
            self.step(byte);
        }
    }

    #[inline(always)]
    pub(crate) fn step(&mut self, byte: u8) {
        {
            let state = std::mem::take(&mut self.scan);
            self.scan = match state {
                KittyStreamScan::Ground => KittyStreamScan::from_ground(byte),
                KittyStreamScan::Utf8(mut continuation) => {
                    if !(continuation.next_min..=continuation.next_max).contains(&byte) {
                        KittyStreamScan::from_ground(byte)
                    } else if continuation.remaining == 1 {
                        KittyStreamScan::Ground
                    } else {
                        continuation.remaining = continuation.remaining.saturating_sub(1);
                        continuation.next_min = 0x80;
                        continuation.next_max = 0xbf;
                        KittyStreamScan::Utf8(continuation)
                    }
                }
                KittyStreamScan::Escape => match byte {
                    b'_' => KittyStreamScan::ApcType(KittyApcIntroducer::Esc),
                    b'c' => {
                        self.clear_loading();
                        KittyStreamScan::Ground
                    }
                    0x1b => KittyStreamScan::Escape,
                    _ => KittyStreamScan::Ground,
                },
                KittyStreamScan::ApcType(introducer) => match byte {
                    b'G' => {
                        let prefix_bytes =
                            if self.loading && !self.overflowed { self.prefix.len() } else { 0 };
                        KittyStreamScan::Kitty(KittyCommand::new(
                            introducer,
                            self.max_bytes.saturating_sub(prefix_bytes),
                        ))
                    }
                    0x1b => KittyStreamScan::OtherApc { saw_escape: true },
                    0x9c => KittyStreamScan::Ground,
                    _ => KittyStreamScan::OtherApc { saw_escape: false },
                },
                KittyStreamScan::Kitty(mut command) => {
                    if matches!(byte, 0x18 | 0x1a) {
                        // CAN and SUB abort only the current control string.
                        // Preserve a previously completed m=1 prefix so a
                        // later continuation can still finish that upload.
                        KittyStreamScan::Ground
                    } else {
                        command.push(byte);
                        if byte == 0x9c || (command.saw_escape && byte == b'\\') {
                            self.finish_command(command);
                            KittyStreamScan::Ground
                        } else {
                            command.saw_escape = byte == 0x1b;
                            KittyStreamScan::Kitty(command)
                        }
                    }
                }
                KittyStreamScan::OtherApc { saw_escape } => {
                    if matches!(byte, 0x18 | 0x1a) || byte == 0x9c || (saw_escape && byte == b'\\')
                    {
                        KittyStreamScan::Ground
                    } else {
                        KittyStreamScan::OtherApc { saw_escape: byte == 0x1b }
                    }
                }
            };
        }
    }

    /// Whether a run of printable ASCII (0x20..=0x7e) leaves this tracker
    /// where it is, apart from the bytes the command in progress retains:
    /// at ground, and inside a Kitty or other APC body not just after an ESC.
    /// No such byte ends a command, so [`Self::absorb_printable_run`] equals
    /// stepping the run.
    #[inline]
    pub(crate) fn absorbs_printable_run(&self) -> bool {
        match &self.scan {
            KittyStreamScan::Ground => true,
            KittyStreamScan::Kitty(command) => !command.saw_escape,
            KittyStreamScan::OtherApc { saw_escape } => !saw_escape,
            _ => false,
        }
    }

    /// Steps a run of printable ASCII where [`Self::absorbs_printable_run`]
    /// holds: a Kitty command retains it in one copy; ground and other APCs
    /// ignore it.
    #[inline]
    pub(crate) fn absorb_printable_run(&mut self, run: &[u8]) {
        if let KittyStreamScan::Kitty(command) = &mut self.scan {
            command.extend(run);
        }
    }

    fn replay_prefix_parts(&self) -> Result<(&[u8], &[u8])> {
        if self.overflowed
            || matches!(&self.scan, KittyStreamScan::Kitty(command) if command.overflowed)
        {
            return Err(Error::OutOfSpace);
        }
        let partial = match &self.scan {
            KittyStreamScan::Escape => &b"\x1b"[..],
            KittyStreamScan::ApcType(KittyApcIntroducer::Esc) => &b"\x1b_"[..],
            KittyStreamScan::ApcType(KittyApcIntroducer::C1) => &b"\x9f"[..],
            KittyStreamScan::Kitty(command) if !command.overflowed => &command.bytes,
            _ => &[],
        };
        let prefix = if self.loading { self.prefix.as_slice() } else { &[] };
        if prefix.len().checked_add(partial.len()).is_none_or(|total| total > self.max_bytes) {
            return Err(Error::OutOfSpace);
        }
        Ok((prefix, partial))
    }

    /// Whether the stream is inside a direct Kitty command this tracker
    /// retains completely.
    pub(crate) fn has_partial_command(&self) -> bool {
        !self.overflowed
            && matches!(&self.scan, KittyStreamScan::Kitty(command) if !command.overflowed)
    }

    pub(crate) fn has_unreplayable_command(&self) -> bool {
        // A tracker-level overflow can also mean that a completed multipart
        // chunk exceeded the retention budget. CAN cannot undo that command
        // after the parser has returned to ground, so only an actively
        // overflowed command is recoverable here.
        !self.overflowed
            && matches!(&self.scan, KittyStreamScan::Kitty(command) if command.overflowed)
    }

    pub(crate) fn has_unreplayable_prefix(&self) -> bool {
        self.overflowed
    }

    pub(crate) fn discard_unreplayable(&mut self) {
        self.scan = KittyStreamScan::Ground;
        self.overflowed = false;
        // CAN aborts only the command that is currently being parsed. Keep a
        // completed m=1 prefix so checkpoint replay can still resume the
        // native upload when a later m=0 chunk arrives. An overflowed first
        // chunk has no prefix to preserve, so leave the tracker idle there.
        if self.prefix.is_empty() {
            self.loading = false;
        }
    }

    /// The completed upload chunks and the partial command, separately, under
    /// the same budget as [`Self::replay_prefix_checked`].
    pub(crate) fn replay_prefix_and_partial_checked(
        &self,
        max_bytes: usize,
    ) -> Result<(Vec<u8>, Vec<u8>)> {
        let (prefix, partial) = self.replay_prefix_parts()?;
        let total = prefix.len().checked_add(partial.len()).ok_or(Error::OutOfSpace)?;
        if total > max_bytes {
            return Err(Error::OutOfSpace);
        }
        Ok((prefix.to_vec(), partial.to_vec()))
    }

    fn finish_command(&mut self, command: KittyCommand) {
        let more = match kitty_transmission_state(&command.bytes) {
            KittyTransmissionState::More(more) => more,
            KittyTransmissionState::NonTransmission => return,
            KittyTransmissionState::Unknown => {
                if command.overflowed {
                    self.prefix = Vec::new();
                    self.loading = true;
                    self.overflowed = true;
                }
                return;
            }
        };
        if more {
            if !self.loading {
                self.prefix = Vec::new();
                self.overflowed = false;
            }
            self.loading = true;
            if self.overflowed || command.overflowed {
                self.prefix = Vec::new();
                self.overflowed = true;
                return;
            }
            let Some(total) = self.prefix.len().checked_add(command.bytes.len()) else {
                self.prefix = Vec::new();
                self.overflowed = true;
                return;
            };
            if total > self.max_bytes {
                self.prefix = Vec::new();
                self.overflowed = true;
                return;
            }
            if self.prefix.is_empty() {
                self.prefix = command.bytes;
            } else {
                // Grow geometrically (within the budget): an exact reserve
                // per chunk copied the whole retained upload again on every
                // 4 KB chunk, quadratic in the upload's size.
                if self.prefix.capacity() < total {
                    let target =
                        total.max(self.prefix.capacity().saturating_mul(2)).min(self.max_bytes);
                    self.prefix.reserve_exact(target.saturating_sub(self.prefix.len()));
                }
                self.prefix.extend_from_slice(&command.bytes);
            }
        } else {
            self.clear_loading();
        }
    }

    fn clear_loading(&mut self) {
        self.prefix = Vec::new();
        self.loading = false;
        self.overflowed = false;
    }

    pub(crate) fn set_max_bytes(&mut self, max_bytes: usize) {
        self.max_bytes = max_bytes.min(KITTY_INFLIGHT_REPLAY_MAX_BYTES);
        let prefix_bytes = if self.loading && !self.overflowed { self.prefix.len() } else { 0 };
        if prefix_bytes > self.max_bytes {
            self.prefix = Vec::new();
            self.overflowed = true;
        } else {
            self.prefix.shrink_to_fit();
        }
        let retained_prefix = if self.loading && !self.overflowed { self.prefix.len() } else { 0 };
        if let KittyStreamScan::Kitty(command) = &mut self.scan {
            command.set_max_bytes(self.max_bytes.saturating_sub(retained_prefix));
        }
    }

    pub(crate) fn max_bytes(&self) -> usize {
        self.max_bytes
    }
}

#[derive(Default)]
enum KittyStreamScan {
    #[default]
    Ground,
    Utf8(Utf8Continuation),
    Escape,
    ApcType(KittyApcIntroducer),
    Kitty(KittyCommand),
    OtherApc {
        saw_escape: bool,
    },
}

impl KittyStreamScan {
    fn from_ground(byte: u8) -> Self {
        // Match libghostty's parser and C1Normalizer: after a multibyte lead,
        // every 0x80..=0xbf byte stays text even when strict UTF-8 would reject it.
        match byte {
            0x1b => Self::Escape,
            0x9f => Self::ApcType(KittyApcIntroducer::C1),
            0xc2..=0xdf => Self::utf8(1, 0x80, 0xbf),
            0xe0..=0xef => Self::utf8(2, 0x80, 0xbf),
            0xf0..=0xf4 => Self::utf8(3, 0x80, 0xbf),
            _ => Self::Ground,
        }
    }

    fn utf8(remaining: u8, next_min: u8, next_max: u8) -> Self {
        Self::Utf8(Utf8Continuation { remaining, next_min, next_max })
    }
}

struct Utf8Continuation {
    remaining: u8,
    next_min: u8,
    next_max: u8,
}

enum KittyApcIntroducer {
    Esc,
    C1,
}

struct KittyCommand {
    bytes: Vec<u8>,
    saw_escape: bool,
    overflowed: bool,
    max_bytes: usize,
}

impl KittyCommand {
    fn new(introducer: KittyApcIntroducer, max_bytes: usize) -> Self {
        let introducer = match introducer {
            KittyApcIntroducer::Esc => &b"\x1b_G"[..],
            KittyApcIntroducer::C1 => &b"\x9fG"[..],
        };
        let retained = introducer.len().min(max_bytes);
        let mut bytes = Vec::with_capacity(retained);
        if let Some(prefix) = introducer.get(..retained) {
            bytes.extend_from_slice(prefix);
        }
        Self { bytes, saw_escape: false, overflowed: retained != introducer.len(), max_bytes }
    }

    fn push(&mut self, byte: u8) {
        if self.bytes.len() < self.max_bytes {
            if self.bytes.len() == self.bytes.capacity() {
                let remaining = self.max_bytes.saturating_sub(self.bytes.len());
                let growth = remaining.min(self.bytes.capacity().max(64));
                self.bytes.reserve_exact(growth);
            }
            self.bytes.push(byte);
        } else {
            self.overflowed = true;
        }
    }

    /// [`Self::push`] of every byte of `run` (none of them ESC), in one copy.
    fn extend(&mut self, run: &[u8]) {
        let room = self.max_bytes.saturating_sub(self.bytes.len());
        let take = run.len().min(room);
        if take < run.len() {
            self.overflowed = true;
        }
        if take == 0 {
            return;
        }
        if self.bytes.capacity().saturating_sub(self.bytes.len()) < take {
            let growth = take.max(self.bytes.capacity().max(64)).min(room);
            self.bytes.reserve_exact(growth);
        }
        if let Some(kept) = run.get(..take) {
            self.bytes.extend_from_slice(kept);
        }
    }

    fn set_max_bytes(&mut self, max_bytes: usize) {
        self.max_bytes = max_bytes;
        if self.bytes.len() > max_bytes {
            self.bytes.truncate(max_bytes);
            self.overflowed = true;
        }
        self.bytes.shrink_to_fit();
    }
}

enum KittyTransmissionState {
    More(bool),
    NonTransmission,
    Unknown,
}

fn kitty_u32(value: &[u8]) -> Option<u32> {
    if value.is_empty() {
        return None;
    }
    value.iter().try_fold(0_u32, |parsed, byte| {
        let digit = byte.checked_sub(b'0').filter(|digit| *digit <= 9)?;
        parsed.checked_mul(10)?.checked_add(u32::from(digit))
    })
}

fn kitty_transmission_state(command: &[u8]) -> KittyTransmissionState {
    let header_start = if command.starts_with(b"\x1b_G") {
        3
    } else if command.starts_with(b"\x9fG") {
        2
    } else {
        return KittyTransmissionState::Unknown;
    };
    let Some(after_introducer) = command.get(header_start..) else {
        return KittyTransmissionState::Unknown;
    };
    let Some(header_len) = memchr::memchr(b';', after_introducer) else {
        return KittyTransmissionState::Unknown;
    };
    let Some(header) = after_introducer.get(..header_len) else {
        return KittyTransmissionState::Unknown;
    };
    let mut action = b't';
    let mut direct = true;
    let mut more = false;
    for parameter in header.split(|byte| *byte == b',') {
        let Some(separator) = memchr::memchr(b'=', parameter) else {
            continue;
        };
        let Some((key, rest)) = parameter.split_at_checked(separator) else {
            continue;
        };
        let Some((_, value)) = rest.split_first() else {
            continue;
        };
        match key {
            b"a" => {
                let Some(value) = value.first() else {
                    return KittyTransmissionState::Unknown;
                };
                action = *value;
            }
            b"t" => direct = value == b"d",
            b"m" => {
                let Some(value) = kitty_u32(value) else {
                    return KittyTransmissionState::Unknown;
                };
                more = value > 0;
            }
            _ => {}
        }
    }
    if matches!(action, b't' | b'T') {
        KittyTransmissionState::More(more && direct)
    } else {
        KittyTransmissionState::NonTransmission
    }
}

/// Pixel format stored in an owned Kitty graphics snapshot.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum KittyImageFormat {
    Rgb,
    Rgba,
}

impl KittyImageFormat {
    pub fn kitty_protocol_value(self) -> u8 {
        match self {
            Self::Rgb => 24,
            Self::Rgba => 32,
        }
    }

    pub fn bytes_per_pixel(self) -> usize {
        match self {
            Self::Rgb => 3,
            Self::Rgba => 4,
        }
    }
}

/// Decoded image pixels copied out of libghostty's borrowed storage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KittyImage {
    pub id: u32,
    pub number: u32,
    pub generation: u64,
    pub width: u32,
    pub height: u32,
    pub format: KittyImageFormat,
    pub data: Arc<[u8]>,
}

/// The two aliases of a numbered Kitty image.
///
/// Kitty forbids specifying `i` and `I` in one graphics command, so byte
/// replay restores the stable ID and attach transports this alias separately.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KittyImageAlias {
    pub image_id: u32,
    pub image_number: u32,
}

/// Stable identity within one sorted snapshot.
///
/// Kitty permits anonymous placements (`p=0`) and placement ID reuse
/// across images. The ordinal keeps those placements distinct without
/// relying on libghostty's unspecified iterator order.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct KittyPlacementKey {
    pub image_id: u32,
    pub placement_id: u32,
    pub ordinal: u32,
}

/// One non-virtual Kitty placement with resolved viewport geometry.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct KittyPlacement {
    pub key: KittyPlacementKey,
    pub image_id: u32,
    pub placement_id: u32,
    /// Whether `placement_id` is a libghostty storage identity for protocol
    /// `p=0` rather than an ID supplied by the terminal application.
    pub is_internal: bool,
    pub x_offset: u32,
    pub y_offset: u32,
    pub source_x: u32,
    pub source_y: u32,
    pub source_width: u32,
    pub source_height: u32,
    /// Protocol `c` value, or zero when the placement omitted it.
    pub columns: u32,
    /// Protocol `r` value, or zero when the placement omitted it.
    pub rows: u32,
    pub grid_cols: u32,
    pub grid_rows: u32,
    pub pixel_width: u32,
    pub pixel_height: u32,
    pub viewport_col: i32,
    pub viewport_row: i32,
    pub viewport_visible: bool,
    /// Absolute cell anchor in the retained screen, counted from its oldest row.
    pub anchor: Option<KittyPlacementAnchor>,
    pub z: i32,
}

/// Immutable Kitty graphics state captured at the same boundary as text.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct KittyGraphicsSnapshot {
    pub generation: u64,
    pub images: Vec<KittyImage>,
    pub placements: Vec<KittyPlacement>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KittyPlacementAnchor {
    pub col: u16,
    pub row: u32,
}

pub(crate) struct KittyReplaySnapshot {
    pub graphics: KittyGraphicsSnapshot,
    pub anchors: BTreeMap<KittyPlacementKey, KittyPlacementAnchor>,
}

impl KittyGraphicsSnapshot {
    pub fn image(&self, id: u32) -> Option<&KittyImage> {
        self.images.iter().find(|image| image.id == id)
    }

    pub fn is_empty(&self) -> bool {
        self.images.is_empty() && self.placements.is_empty()
    }
}

struct ImageIterator(sys::GhosttyKittyGraphicsImageIterator);

impl Drop for ImageIterator {
    fn drop(&mut self) {
        unsafe { sys::ghostty_kitty_graphics_image_iterator_free(self.0) };
    }
}

struct PlacementIterator(sys::GhosttyKittyGraphicsPlacementIterator);

impl Drop for PlacementIterator {
    fn drop(&mut self) {
        unsafe { sys::ghostty_kitty_graphics_placement_iterator_free(self.0) };
    }
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct PlacementSortKey {
    image_id: u32,
    placement_id: u32,
    is_internal: bool,
    z: i32,
    viewport_row: i32,
    viewport_col: i32,
    source_y: u32,
    source_x: u32,
    source_height: u32,
    source_width: u32,
    rows: u32,
    columns: u32,
    grid_rows: u32,
    grid_cols: u32,
    y_offset: u32,
    x_offset: u32,
}

impl From<&KittyPlacement> for PlacementSortKey {
    fn from(value: &KittyPlacement) -> Self {
        Self {
            image_id: value.image_id,
            placement_id: value.placement_id,
            is_internal: value.is_internal,
            z: value.z,
            viewport_row: value.viewport_row,
            viewport_col: value.viewport_col,
            source_y: value.source_y,
            source_x: value.source_x,
            source_height: value.source_height,
            source_width: value.source_width,
            rows: value.rows,
            columns: value.columns,
            grid_rows: value.grid_rows,
            grid_cols: value.grid_cols,
            y_offset: value.y_offset,
            x_offset: value.x_offset,
        }
    }
}

pub(crate) fn snapshot(
    terminal: &Terminal,
    pixel_cache: &mut HashMap<u64, Arc<[u8]>>,
    include_unplaced: bool,
) -> Result<KittyGraphicsSnapshot> {
    Ok(snapshot_impl(terminal, pixel_cache, include_unplaced)?.graphics)
}

/// Consume libghostty's renderer-owned graphics damage and return a complete
/// snapshot only when content or placement geometry changed. `force` binds a
/// reused render state to a different terminal even if another renderer had
/// already cleared that terminal's damage flag.
pub(crate) fn snapshot_for_render(
    terminal: &Terminal,
    pixel_cache: &mut HashMap<u64, Arc<[u8]>>,
    force: bool,
) -> Result<Option<KittyGraphicsSnapshot>> {
    let Some(graphics) = terminal_graphics(terminal)? else {
        if force {
            pixel_cache.clear();
        }
        return Ok(force.then(KittyGraphicsSnapshot::default));
    };
    if !force {
        let mut dirty = false;
        check(unsafe {
            sys::ghostty_kitty_graphics_get(
                graphics,
                sys::GHOSTTY_KITTY_GRAPHICS_DATA_DIRTY,
                (&mut dirty as *mut bool).cast(),
            )
        })?;
        if !dirty {
            return Ok(None);
        }
    }

    let snapshot = snapshot(terminal, pixel_cache, false)?;
    let clean = false;
    check(unsafe {
        sys::ghostty_kitty_graphics_set(
            graphics,
            sys::GHOSTTY_KITTY_GRAPHICS_OPTION_DIRTY,
            (&clean as *const bool).cast(),
        )
    })?;
    Ok(Some(snapshot))
}

pub(crate) fn snapshot_for_replay(
    terminal: &Terminal,
    pixel_cache: &mut HashMap<u64, Arc<[u8]>>,
    include_unplaced: bool,
) -> Result<KittyReplaySnapshot> {
    snapshot_impl(terminal, pixel_cache, include_unplaced)
}

pub(crate) fn generation(terminal: &Terminal) -> Result<u64> {
    let Some(graphics) = terminal_graphics(terminal)? else {
        return Ok(0);
    };
    graphics_generation(graphics)
}

fn snapshot_impl(
    terminal: &Terminal,
    pixel_cache: &mut HashMap<u64, Arc<[u8]>>,
    include_unplaced: bool,
) -> Result<KittyReplaySnapshot> {
    let Some(graphics) = terminal_graphics(terminal)? else {
        return Ok(KittyReplaySnapshot {
            graphics: KittyGraphicsSnapshot::default(),
            anchors: BTreeMap::new(),
        });
    };

    let generation = graphics_generation(graphics)?;
    if generation == 0 {
        pixel_cache.clear();
        return Ok(KittyReplaySnapshot {
            graphics: KittyGraphicsSnapshot::default(),
            anchors: BTreeMap::new(),
        });
    }

    let mut images = BTreeMap::<u32, KittyImage>::new();
    if include_unplaced {
        let mut raw_images: sys::GhosttyKittyGraphicsImageIterator = ptr::null_mut();
        check(unsafe {
            sys::ghostty_kitty_graphics_image_iterator_new(ptr::null(), graphics, &mut raw_images)
        })?;
        let images_iterator = ImageIterator(raw_images);
        loop {
            let raw_image = unsafe { sys::ghostty_kitty_graphics_image_next(images_iterator.0) };
            if raw_image.is_null() {
                break;
            }
            let image = copy_image(raw_image, pixel_cache)?;
            images.insert(image.id, image);
        }
    }

    let mut raw_iterator: sys::GhosttyKittyGraphicsPlacementIterator = ptr::null_mut();
    check(unsafe {
        sys::ghostty_kitty_graphics_placement_iterator_new(ptr::null(), &mut raw_iterator)
    })?;
    let mut iterator = PlacementIterator(raw_iterator);
    check(unsafe {
        sys::ghostty_kitty_graphics_get(
            graphics,
            sys::GHOSTTY_KITTY_GRAPHICS_DATA_PLACEMENT_ITERATOR,
            (&mut iterator.0 as *mut sys::GhosttyKittyGraphicsPlacementIterator).cast(),
        )
    })?;

    let mut placements = Vec::new();
    while unsafe { sys::ghostty_kitty_graphics_placement_next(iterator.0) } {
        let image_id = placement_value::<u32>(
            iterator.0,
            sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IMAGE_ID,
        )?;
        let placement_id = placement_value::<u32>(
            iterator.0,
            sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_PLACEMENT_ID,
        )?;
        let is_virtual = placement_value::<bool>(
            iterator.0,
            sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_VIRTUAL,
        )?;
        if is_virtual {
            continue;
        }

        let raw_image = unsafe { sys::ghostty_kitty_graphics_image(graphics, image_id) };
        if raw_image.is_null() {
            continue;
        }
        if let std::collections::btree_map::Entry::Vacant(entry) = images.entry(image_id) {
            entry.insert(copy_image(raw_image, pixel_cache)?);
        }

        let mut info = sys::GhosttyKittyGraphicsPlacementRenderInfo {
            size: size_of::<sys::GhosttyKittyGraphicsPlacementRenderInfo>(),
            ..Default::default()
        };
        check(unsafe {
            sys::ghostty_kitty_graphics_placement_render_info(
                iterator.0,
                raw_image,
                terminal.raw(),
                &mut info,
            )
        })?;

        let mut rect = sys::GhosttySelection { ..Default::default() };
        check(unsafe {
            sys::ghostty_kitty_graphics_placement_rect(
                iterator.0,
                raw_image,
                terminal.raw(),
                &mut rect,
            )
        })?;
        let mut anchor = sys::GhosttyPointCoordinate::default();
        check(unsafe {
            sys::ghostty_terminal_point_from_grid_ref(
                terminal.raw(),
                &rect.start,
                sys::GHOSTTY_POINT_TAG_SCREEN,
                &mut anchor,
            )
        })?;
        let anchor = KittyPlacementAnchor { col: anchor.x, row: anchor.y };

        placements.push(KittyPlacement {
            key: KittyPlacementKey { image_id, placement_id, ordinal: 0 },
            image_id,
            placement_id,
            is_internal: placement_value(
                iterator.0,
                sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_IS_INTERNAL,
            )?,
            x_offset: placement_value(
                iterator.0,
                sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_X_OFFSET,
            )?,
            y_offset: placement_value(
                iterator.0,
                sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_Y_OFFSET,
            )?,
            source_x: info.source_x,
            source_y: info.source_y,
            source_width: info.source_width,
            source_height: info.source_height,
            columns: placement_value(
                iterator.0,
                sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_COLUMNS,
            )?,
            rows: placement_value(iterator.0, sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_ROWS)?,
            grid_cols: info.grid_cols,
            grid_rows: info.grid_rows,
            pixel_width: info.pixel_width,
            pixel_height: info.pixel_height,
            viewport_col: info.viewport_col,
            viewport_row: info.viewport_row,
            viewport_visible: info.viewport_visible,
            anchor: Some(anchor),
            z: placement_value(iterator.0, sys::GHOSTTY_KITTY_GRAPHICS_PLACEMENT_DATA_Z)?,
        });
    }

    placements.sort_by_key(|placement| PlacementSortKey::from(placement));
    let mut ordinals = BTreeMap::<(u32, u32), u32>::new();
    let mut anchors = BTreeMap::new();
    for placement in &mut placements {
        let ordinal = ordinals.entry((placement.image_id, placement.placement_id)).or_default();
        placement.key.ordinal = *ordinal;
        *ordinal = ordinal.saturating_add(1);
        if let Some(anchor) = placement.anchor {
            anchors.insert(placement.key, anchor);
        }
    }
    if !pixel_cache.is_empty() {
        if images.is_empty() {
            pixel_cache.clear();
        } else if images.len() <= 16 {
            pixel_cache.retain(|image_generation, _| {
                images.values().any(|image| image.generation == *image_generation)
            });
        } else {
            let current_generations =
                images.values().map(|image| image.generation).collect::<HashSet<_>>();
            pixel_cache
                .retain(|image_generation, _| current_generations.contains(image_generation));
        }
    }

    Ok(KittyReplaySnapshot {
        graphics: KittyGraphicsSnapshot {
            generation,
            images: images.into_values().collect(),
            placements,
        },
        anchors,
    })
}

fn graphics_generation(graphics: sys::GhosttyKittyGraphics) -> Result<u64> {
    graphics_value(graphics, sys::GHOSTTY_KITTY_GRAPHICS_DATA_GENERATION)
}

fn graphics_value<T: Default>(
    graphics: sys::GhosttyKittyGraphics,
    data: sys::GhosttyKittyGraphicsData,
) -> Result<T> {
    let mut value = T::default();
    check(unsafe {
        sys::ghostty_kitty_graphics_get(graphics, data, (&mut value as *mut T).cast())
    })?;
    Ok(value)
}

fn terminal_graphics(terminal: &Terminal) -> Result<Option<sys::GhosttyKittyGraphics>> {
    let mut graphics: sys::GhosttyKittyGraphics = ptr::null_mut();
    match check(unsafe {
        sys::ghostty_terminal_get(
            terminal.raw(),
            sys::GHOSTTY_TERMINAL_DATA_KITTY_GRAPHICS,
            (&mut graphics as *mut sys::GhosttyKittyGraphics).cast(),
        )
    }) {
        Ok(()) if !graphics.is_null() => Ok(Some(graphics)),
        Ok(()) | Err(Error::NoValue) => Ok(None),
        Err(error) => Err(error),
    }
}

fn placement_value<T: Default>(
    iterator: sys::GhosttyKittyGraphicsPlacementIterator,
    data: sys::GhosttyKittyGraphicsPlacementData,
) -> Result<T> {
    let mut value = T::default();
    check(unsafe {
        sys::ghostty_kitty_graphics_placement_get(iterator, data, (&mut value as *mut T).cast())
    })?;
    Ok(value)
}

fn image_value<T: Default>(
    image: sys::GhosttyKittyGraphicsImage,
    data: sys::GhosttyKittyGraphicsImageData,
) -> Result<T> {
    let mut value = T::default();
    check(unsafe {
        sys::ghostty_kitty_graphics_image_get(image, data, (&mut value as *mut T).cast())
    })?;
    Ok(value)
}

fn snapshot_image_format(raw: sys::GhosttyKittyImageFormat) -> Result<KittyImageFormat> {
    // Ghostty's Kitty parser accepts raw RGB/RGBA and normalizes PNGs to RGBA.
    // Its grayscale enum values cannot reach image storage through that parser,
    // so reject them instead of expanding bytes beyond the transport budget.
    match raw {
        sys::GHOSTTY_KITTY_IMAGE_FORMAT_RGB => Ok(KittyImageFormat::Rgb),
        sys::GHOSTTY_KITTY_IMAGE_FORMAT_RGBA => Ok(KittyImageFormat::Rgba),
        _ => Err(Error::InvalidValue),
    }
}

fn copy_image(
    image: sys::GhosttyKittyGraphicsImage,
    pixel_cache: &mut HashMap<u64, Arc<[u8]>>,
) -> Result<KittyImage> {
    let id = image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_ID)?;
    let number = image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_NUMBER)?;
    let generation = image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_GENERATION)?;
    let width = image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_WIDTH)?;
    let height = image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_HEIGHT)?;
    let raw_format: sys::GhosttyKittyImageFormat =
        image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_FORMAT)?;
    let format = snapshot_image_format(raw_format)?;
    // libghostty-vt 1.0: the pixels come as one GhosttyString. An image whose
    // pixels have not arrived returns GHOSTTY_NO_VALUE (an error here, as a
    // null pointer with a nonzero length was before).
    let pixels: sys::GhosttyString =
        image_value(image, sys::GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_PIXELS)?;
    let data_ptr: *const u8 = pixels.ptr;
    let data_len: usize = pixels.len;

    if let Some(data) = pixel_cache.get(&generation) {
        return Ok(KittyImage {
            id,
            number,
            generation,
            width,
            height,
            format,
            data: data.clone(),
        });
    }
    if data_ptr.is_null() && data_len != 0 {
        return Err(Error::InvalidValue);
    }
    let bytes = if data_len == 0 {
        &[][..]
    } else {
        unsafe { std::slice::from_raw_parts(data_ptr, data_len) }
    };
    let data: Arc<[u8]> = Arc::from(bytes);
    let expected = usize::try_from(width)
        .ok()
        .and_then(|width| usize::try_from(height).ok().and_then(|height| width.checked_mul(height)))
        .and_then(|pixels| pixels.checked_mul(format.bytes_per_pixel()))
        .ok_or(Error::InvalidValue)?;
    if data.len() != expected {
        return Err(Error::InvalidValue);
    }
    pixel_cache.insert(generation, data.clone());
    Ok(KittyImage { id, number, generation, width, height, format, data })
}

pub(crate) fn install_png_decoder() -> Result<()> {
    static RESULT: OnceLock<sys::GhosttyResult> = OnceLock::new();
    check(*RESULT.get_or_init(|| unsafe {
        sys::ghostty_sys_set(
            sys::GHOSTTY_SYS_OPT_DECODE_PNG,
            decode_png as *const () as *const c_void,
        )
    }))
}

unsafe extern "C" fn decode_png(
    _userdata: *mut c_void,
    allocator: *const sys::GhosttyAllocator,
    data: *const u8,
    data_len: usize,
    out: *mut sys::GhosttySysImage,
) -> bool {
    std::panic::catch_unwind(|| {
        if data.is_null() || out.is_null() || data_len > MAX_KITTY_IMAGE_BYTES {
            return false;
        }
        let encoded = unsafe { std::slice::from_raw_parts(data, data_len) };
        if !png_header_within_limits(encoded) {
            return false;
        }
        let mut decoder = png::Decoder::new(Cursor::new(encoded));
        decoder.set_limits(png::Limits { bytes: MAX_KITTY_IMAGE_BYTES });
        decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
        let mut reader = match decoder.read_info() {
            Ok(reader) => reader,
            Err(_) => return false,
        };
        let decoded_len = reader.output_buffer_size();
        if decoded_len > MAX_KITTY_IMAGE_BYTES {
            return false;
        }
        let header_info = reader.info();
        let header_rgba_len = rgba_byte_len(header_info.width, header_info.height);
        if matches!(reader.output_color_type().0, png::ColorType::Rgba)
            && header_rgba_len == Some(decoded_len)
        {
            let Some(buffer) = GhosttyImageBuffer::alloc(allocator, decoded_len) else {
                return false;
            };
            // SAFETY: `buffer` owns `decoded_len` writable bytes; zeroing
            // guarantees initialization before exposing `&mut [u8]` to `png`.
            let slice = unsafe {
                ptr::write_bytes(buffer.ptr, 0, decoded_len);
                std::slice::from_raw_parts_mut(buffer.ptr, decoded_len)
            };
            let Ok(info) = reader.next_frame(slice) else {
                return false;
            };
            let Some(rgba_len) = rgba_byte_len(info.width, info.height) else {
                return false;
            };
            if info.color_type != png::ColorType::Rgba
                || info.buffer_size() != rgba_len
                || rgba_len != decoded_len
            {
                return false;
            }
            let output = buffer.into_raw();
            unsafe {
                *out = sys::GhosttySysImage {
                    width: info.width,
                    height: info.height,
                    data: output,
                    data_len: rgba_len,
                };
            }
            return true;
        }
        let mut decoded = vec![0; decoded_len];
        let info = match reader.next_frame(&mut decoded) {
            Ok(info) => info,
            Err(_) => return false,
        };
        let Some(rgba_len) = rgba_byte_len(info.width, info.height) else {
            return false;
        };
        let source_len = info.buffer_size();
        if source_len > decoded.len() || source_len > MAX_KITTY_IMAGE_BYTES {
            return false;
        }
        let Some(source) = decoded.get(..source_len) else {
            return false;
        };
        let Some(buffer) = GhosttyImageBuffer::alloc(allocator, rgba_len) else {
            return false;
        };
        // SAFETY: `buffer` owns `rgba_len` writable bytes; we write every byte
        // via `MaybeUninit<u8>` without ever reading uninitialized memory.
        let dst = unsafe {
            std::slice::from_raw_parts_mut(buffer.ptr.cast::<std::mem::MaybeUninit<u8>>(), rgba_len)
        };
        if !expand_to_rgba(info.color_type, source, dst) {
            return false;
        }
        let output = buffer.into_raw();
        unsafe {
            *out = sys::GhosttySysImage {
                width: info.width,
                height: info.height,
                data: output,
                data_len: rgba_len,
            };
        }
        true
    })
    .unwrap_or(false)
}

struct GhosttyImageBuffer {
    allocator: *const sys::GhosttyAllocator,
    ptr: *mut u8,
    len: usize,
}

impl GhosttyImageBuffer {
    fn alloc(allocator: *const sys::GhosttyAllocator, len: usize) -> Option<Self> {
        let ptr = unsafe { sys::ghostty_alloc(allocator, len) };
        (!ptr.is_null()).then_some(Self { allocator, ptr, len })
    }

    fn into_raw(mut self) -> *mut u8 {
        let ptr = self.ptr;
        self.ptr = ptr::null_mut();
        ptr
    }
}

impl Drop for GhosttyImageBuffer {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { sys::ghostty_free(self.allocator, self.ptr, self.len) };
        }
    }
}

fn rgba_byte_len(width: u32, height: u32) -> Option<usize> {
    usize::try_from(width)
        .ok()
        .and_then(|width| usize::try_from(height).ok().and_then(|height| width.checked_mul(height)))
        .and_then(|pixels| pixels.checked_mul(4))
        .filter(|&len| len <= MAX_KITTY_IMAGE_BYTES)
}

fn expand_to_rgba(
    color_type: png::ColorType,
    source: &[u8],
    dst: &mut [std::mem::MaybeUninit<u8>],
) -> bool {
    let pixel_count = dst.len() / 4;
    match color_type {
        png::ColorType::Rgba => {
            if source.len() != dst.len() {
                return false;
            }
            for (&byte, slot) in source.iter().zip(dst.iter_mut()) {
                slot.write(byte);
            }
            true
        }
        png::ColorType::Rgb => {
            if source.len() != pixel_count.saturating_mul(3) {
                return false;
            }
            for (pixel, out) in source.chunks_exact(3).zip(dst.chunks_exact_mut(4)) {
                if let ([r, g, b], [o0, o1, o2, o3]) = (pixel, out) {
                    o0.write(*r);
                    o1.write(*g);
                    o2.write(*b);
                    o3.write(255);
                }
            }
            true
        }
        png::ColorType::GrayscaleAlpha => {
            if source.len() != pixel_count.saturating_mul(2) {
                return false;
            }
            for (pixel, out) in source.chunks_exact(2).zip(dst.chunks_exact_mut(4)) {
                if let ([v, a], [o0, o1, o2, o3]) = (pixel, out) {
                    o0.write(*v);
                    o1.write(*v);
                    o2.write(*v);
                    o3.write(*a);
                }
            }
            true
        }
        png::ColorType::Grayscale => {
            if source.len() != pixel_count {
                return false;
            }
            for (&v, out) in source.iter().zip(dst.chunks_exact_mut(4)) {
                if let [o0, o1, o2, o3] = out {
                    o0.write(v);
                    o1.write(v);
                    o2.write(v);
                    o3.write(255);
                }
            }
            true
        }
        png::ColorType::Indexed => false,
    }
}

fn png_header_within_limits(encoded: &[u8]) -> bool {
    let Some(signature) = encoded.get(..8) else {
        return false;
    };
    let Some(length) = encoded.get(8..12) else {
        return false;
    };
    let Some(kind) = encoded.get(12..16) else {
        return false;
    };
    let Some(width) = encoded.get(16..20).and_then(|bytes| <[u8; 4]>::try_from(bytes).ok()) else {
        return false;
    };
    let Some(height) = encoded.get(20..24).and_then(|bytes| <[u8; 4]>::try_from(bytes).ok()) else {
        return false;
    };
    if signature != PNG_SIGNATURE || length != 13_u32.to_be_bytes() || kind != b"IHDR" {
        return false;
    }
    let width = u32::from_be_bytes(width);
    let height = u32::from_be_bytes(height);
    width > 0
        && height > 0
        && usize::try_from(width)
            .ok()
            .and_then(|width| {
                usize::try_from(height).ok().and_then(|height| width.checked_mul(height))
            })
            .and_then(|pixels| pixels.checked_mul(4))
            .is_some_and(|bytes| bytes <= MAX_KITTY_IMAGE_BYTES)
}
