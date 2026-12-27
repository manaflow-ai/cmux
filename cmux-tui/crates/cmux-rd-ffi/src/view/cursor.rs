//! The remote cursor as metadata (cap `cursor`; was `RemoteCursorFeed.swift`
//! and the checks of `RemoteCursorShape.init?` and
//! `RemoteRdCursorShape.swift`): `cursor_shape` control messages and
//! `CursorPos` datagrams become cursor states. Positions are latest wins (an
//! older sequence number is dropped); shapes are cached by id, so a position
//! names its shape and a shape that arrives after its position updates the
//! state it named. The Swift shell keeps the images by id; this keeps which
//! ids are cached and which one the cursor wears.

use std::collections::VecDeque;

use cmux_rd_proto::{CURSOR_POS_LEN, DatagramKind, MAX_CURSOR_SIDE, cursor_seq_newer};
use serde::{Deserialize, Serialize};

/// `DatagramKind::CursorPos`.
pub const DATAGRAM_KIND: u8 = DatagramKind::CursorPos as u8;
/// cmux-rd-proto `HEADER_LEN`.
pub const HEADER_LEN: usize = cmux_rd_proto::HEADER_LEN;
/// cmux-rd-proto `CURSOR_POS_LEN`.
pub const PAYLOAD_LEN: usize = CURSOR_POS_LEN;
/// Shapes kept (the host re-sends one it evicted from its own memory of 64).
pub const MAX_SHAPES: usize = 64;

/// One `cursor_shape` whose pixels match its size: premultiplied RGBA8, rows
/// top first, the hotspot clamped into the image.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CursorImage {
    pub id: u32,
    pub width: u32,
    pub height: u32,
    pub hot_x: u32,
    pub hot_y: u32,
    /// The pixels, base64 as they came.
    pub rgba: String,
}

/// `RemoteRdControl.cursorShape` then `RemoteCursorShape.init?`: none when
/// the pixels are not base64, do not match the size, or a side is outside
/// `1...MAX_CURSOR_SIDE`.
/// 256-entry lookup table: 0 for valid standard base64 alphabet byte, 1 otherwise.
#[allow(clippy::indexing_slicing, reason = "const LUT initialization indexed by u8 in 0..256")]
const B64_INVALID_LUT: [u8; 256] = {
    let mut lut = [1u8; 256];
    let mut b = b'A';
    while b <= b'Z' {
        lut[b as usize] = 0;
        b += 1;
    }
    let mut b = b'a';
    while b <= b'z' {
        lut[b as usize] = 0;
        b += 1;
    }
    let mut b = b'0';
    while b <= b'9' {
        lut[b as usize] = 0;
        b += 1;
    }
    lut[b'+' as usize] = 0;
    lut[b'/' as usize] = 0;
    lut
};

/// Validates standard padded base64 (exact parity with `cmux_rd_proto::base64_decode`)
/// and verifies its decoded byte length equals `expected_bytes` with zero allocation.
#[inline]
fn base64_matches_len(text: &str, expected_bytes: usize) -> bool {
    let bytes = text.as_bytes();
    if expected_bytes == 0 {
        return bytes.is_empty();
    }
    let expected_b64_len = expected_bytes.div_ceil(3) * 4;
    if bytes.len() != expected_b64_len {
        return false;
    }
    let expected_pad = (3 - (expected_bytes % 3)) % 3;
    let body_len = bytes.len() - 4;
    let Some(last) = bytes.get(body_len..) else {
        return false;
    };
    let [_, _, c2, c3] = *last else {
        return false;
    };
    let actual_pad = if c3 == b'=' { if c2 == b'=' { 2 } else { 1 } } else { 0 };
    if actual_pad != expected_pad {
        return false;
    }
    let valid_end = bytes.len() - expected_pad;
    let Some(alpha) = bytes.get(..valid_end) else {
        return false;
    };
    let lut = |b: u8| B64_INVALID_LUT.get(usize::from(b)).copied().unwrap_or(1);
    let mut bad = 0u8;
    let mut chunks = alpha.chunks_exact(8);
    for chunk in &mut chunks {
        let [b0, b1, b2, b3, b4, b5, b6, b7] = *chunk else { return false };
        bad |= lut(b0) | lut(b1) | lut(b2) | lut(b3) | lut(b4) | lut(b5) | lut(b6) | lut(b7);
    }
    for &b in chunks.remainder() {
        bad |= lut(b);
    }
    bad == 0
}

pub fn image(
    id: u32,
    width: u32,
    height: u32,
    hot_x: u32,
    hot_y: u32,
    rgba: &str,
) -> Option<CursorImage> {
    let side = 1..=MAX_CURSOR_SIDE;
    if !side.contains(&width) || !side.contains(&height) {
        return None;
    }
    let expected_bytes = width as usize * height as usize * 4;
    if !base64_matches_len(rgba, expected_bytes) {
        return None;
    }
    Some(CursorImage {
        id,
        width,
        height,
        hot_x: hot_x.min(width - 1),
        hot_y: hot_y.min(height - 1),
        rgba: rgba.to_owned(),
    })
}

/// The cursor the viewer draws (`RemoteCursorState`, shapes by id).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CursorState {
    pub x: i32,
    pub y: i32,
    pub visible: bool,
    /// The shape the position names; none for no shape.
    pub shape_hash: Option<u32>,
    /// The shape worn: the named one once cached, else the last one worn.
    pub shape: Option<u32>,
}

/// What one datagram was to the cursor.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum DatagramResult {
    /// Not a cursor datagram.
    NotCursor,
    /// A cursor datagram older than the newest applied, or malformed.
    Dropped,
    State {
        state: CursorState,
    },
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct CursorFeed {
    /// Cached shape ids, oldest first.
    pub shapes: VecDeque<u32>,
    pub seq: Option<u32>,
    pub current: Option<CursorState>,
}

/// What caching one shape did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ShapeResult {
    /// The id dropped from the cache to make room (the shell drops its image).
    pub evicted: Option<u32>,
    /// The current state, when it named this shape and now wears it.
    pub state: Option<CursorState>,
}

impl CursorFeed {
    pub fn has_shape(&self, id: u32) -> bool {
        self.shapes.contains(&id)
    }

    /// A `cursor_shape`: cached; the current state when it named this shape.
    pub fn receive_shape(&mut self, id: u32) -> ShapeResult {
        let mut out = ShapeResult::default();
        if !self.has_shape(id) {
            if self.shapes.len() == MAX_SHAPES {
                out.evicted = self.shapes.pop_front();
            }
            self.shapes.push_back(id);
        }
        if let Some(state) = &mut self.current
            && state.shape_hash == Some(id)
            && state.shape != Some(id)
        {
            state.shape = Some(id);
            out.state = Some(*state);
        }
        out
    }

    /// One datagram from the host.
    pub fn receive_datagram(&mut self, bytes: &[u8]) -> DatagramResult {
        let (Some(&b0), Some(&b1)) = (bytes.first(), bytes.get(1)) else {
            return DatagramResult::NotCursor;
        };
        if b1 != DATAGRAM_KIND {
            return DatagramResult::NotCursor;
        }
        if bytes.len() != HEADER_LEN + PAYLOAD_LEN || b0 >> 4 != 1 {
            return DatagramResult::Dropped;
        }
        let Some(frame) = u32_at(bytes, 4) else {
            return DatagramResult::Dropped;
        };
        if let Some(seq) = self.seq
            && !cursor_seq_newer(frame, seq)
        {
            return DatagramResult::Dropped;
        }
        let p = HEADER_LEN;
        let (Some(id), Some(x_u32), Some(y_u32), Some(&flags)) =
            (u32_at(bytes, p), u32_at(bytes, p + 4), u32_at(bytes, p + 8), bytes.get(p + 12))
        else {
            return DatagramResult::Dropped;
        };
        let x = x_u32 as i32;
        let y = y_u32 as i32;
        if flags & !1 != 0 {
            return DatagramResult::Dropped;
        }
        self.seq = Some(frame);
        let named = (id != 0).then_some(id);
        let cached = named.filter(|id| self.has_shape(*id));
        // Until a named shape arrives, keep wearing the last one (no flash to the arrow).
        let shape = match (cached, named) {
            (Some(id), _) => Some(id),
            (None, Some(_)) => self.current.and_then(|c| c.shape),
            (None, None) => None,
        };
        let state = CursorState { x, y, visible: flags & 1 != 0, shape_hash: named, shape };
        self.current = Some(state);
        DatagramResult::State { state }
    }
}

#[inline]
fn u32_at(bytes: &[u8], at: usize) -> Option<u32> {
    let slice = bytes.get(at..at + 4)?;
    let arr: [u8; 4] = slice.try_into().ok()?;
    Some(u32::from_le_bytes(arr))
}
