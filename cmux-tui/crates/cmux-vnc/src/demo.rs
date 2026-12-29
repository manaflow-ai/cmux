//! The loopback demo server's RFB rules (Packages/Shared/CmuxVNC's
//! CmuxVNCDemoServer): the server side of the handshake, the client messages
//! it reads, when an update goes out and the bytes of its rectangles. Pure:
//! Swift keeps the socket, the drawn scene, the damage list and the zlib
//! stream (one per connection, so it cannot round-trip as JSON), and asks
//! `vnc_demo_*` for the rest.

use serde::{Deserialize, Serialize};

use crate::auth::des;
use crate::pixel::PixelFormat;

/// The RFB encodings the demo speaks.
pub const ENCODING_RAW: i32 = 0;
pub const ENCODING_ZRLE: i32 = 16;
pub const ENCODING_CURSOR: i32 = -239;

/// Where a connection is in the handshake.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Phase {
    #[default]
    Version,
    Security,
    Auth,
    ClientInit,
    Normal,
}

/// One viewer's protocol state, kept by the Swift caller between calls.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Connection {
    pub phase: Phase,
    /// The VNC authentication challenge sent (16 bytes), while in `Auth`.
    pub challenge: Vec<u8>,
    /// The encodings the viewer's last SetEncodings named.
    pub encodings: Vec<i32>,
    /// A FramebufferUpdateRequest is outstanding.
    pub requested: bool,
    pub cursor_sent: bool,
    pub buttons: u8,
    pub shift: bool,
}

/// What the server shows: the desktop's size, name and password.
#[derive(Clone, Debug, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub width: u16,
    pub height: u16,
    #[serde(default)]
    pub name: String,
    /// None: no authentication.
    #[serde(default)]
    pub password: Option<String>,
}

/// A client message the scene acts on.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(tag = "type", rename_all = "camelCase")]
pub enum Event {
    #[serde(rename_all = "camelCase")]
    Key { keysym: u32, down: bool, shift: bool },
    #[serde(rename_all = "camelCase")]
    Pointer { x: u16, y: u16, left_down: bool },
    /// A non-incremental request: the whole screen is damaged.
    FullUpdate,
}

/// What one batch of client bytes did.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Step {
    /// How many input bytes were read; the rest waits for more.
    pub consumed: usize,
    /// Bytes to send, in order.
    pub reply: Vec<u8>,
    pub events: Vec<Event>,
    /// An update request arrived: see whether one can go ([`flush`]).
    pub flush: bool,
    /// Send [`failure`] of this and close.
    pub failure: Option<String>,
}

fn u16_at(bytes: &[u8], offset: usize) -> u16 {
    let pair: [u8; 2] = offset
        .checked_add(2)
        .and_then(|end| bytes.get(offset..end))
        .and_then(|s| s.try_into().ok())
        .unwrap_or([0; 2]);
    u16::from_be_bytes(pair)
}

fn u32_at(bytes: &[u8], offset: usize) -> u32 {
    let quad: [u8; 4] = offset
        .checked_add(4)
        .and_then(|end| bytes.get(offset..end))
        .and_then(|s| s.try_into().ok())
        .unwrap_or([0; 4]);
    u32::from_be_bytes(quad)
}

/// The server's pixel format: 32-bit little-endian BGRX, as the scene draws.
pub fn pixel_format() -> PixelFormat {
    PixelFormat {
        bits_per_pixel: 32,
        depth: 24,
        big_endian: false,
        true_color: true,
        red_max: 255,
        green_max: 255,
        blue_max: 255,
        red_shift: 16,
        green_shift: 8,
        blue_shift: 0,
    }
}

/// Reads as many whole client messages from `input` as it holds. `challenge`
/// is the 16 bytes sent if the viewer picks VNC authentication.
pub fn receive(
    connection: &mut Connection,
    input: &[u8],
    config: &Config,
    challenge: [u8; 16],
) -> Step {
    let mut step = Step::default();
    loop {
        let Some(rest) = input.get(step.consumed..) else {
            return step;
        };
        let take = |count: usize, step: &mut Step| -> Option<usize> {
            (rest.len() >= count).then(|| {
                step.consumed = step.consumed.saturating_add(count);
                count
            })
        };
        match connection.phase {
            Phase::Version => {
                if take(12, &mut step).is_none() {
                    return step;
                }
                let kind = if config.password.is_none() { 1 } else { 2 };
                step.reply.extend([1, kind]);
                connection.phase = Phase::Security;
            }
            Phase::Security => {
                let Some(&selected) = rest.first() else {
                    return step;
                };
                if take(1, &mut step).is_none() {
                    return step;
                }
                match (selected, config.password.is_some()) {
                    (2, true) => {
                        connection.challenge = challenge.to_vec();
                        step.reply.extend(challenge);
                        connection.phase = Phase::Auth;
                    }
                    (1, false) => {
                        step.reply.extend([0, 0, 0, 0]);
                        connection.phase = Phase::ClientInit;
                    }
                    _ => {
                        step.failure = Some("unsupported security type".into());
                        return step;
                    }
                }
            }
            Phase::Auth => {
                let Some(response) = rest.get(..16) else {
                    return step;
                };
                if take(16, &mut step).is_none() {
                    return step;
                }
                let sent: [u8; 16] = connection.challenge.as_slice().try_into().unwrap_or([0; 16]);
                let password = config.password.as_deref().unwrap_or("");
                if response != des::vnc_response(password.as_bytes(), sent) {
                    step.failure = Some("Authentication failed".into());
                    return step;
                }
                connection.challenge.clear();
                step.reply.extend([0, 0, 0, 0]);
                connection.phase = Phase::ClientInit;
            }
            Phase::ClientInit => {
                if take(1, &mut step).is_none() {
                    return step;
                }
                let name_len = u32::try_from(config.name.len()).unwrap_or(u32::MAX);
                step.reply.reserve(config.name.len().saturating_add(24));
                step.reply.extend(config.width.to_be_bytes());
                step.reply.extend(config.height.to_be_bytes());
                step.reply.extend(pixel_format().encode());
                step.reply.extend(name_len.to_be_bytes());
                step.reply.extend(config.name.as_bytes());
                connection.phase = Phase::Normal;
            }
            Phase::Normal => {
                let Some(&kind) = rest.first() else {
                    return step;
                };
                match kind {
                    // SetPixelFormat: the demo always sends its own.
                    0 => {
                        if take(20, &mut step).is_none() {
                            return step;
                        }
                    }
                    2 => {
                        if rest.len() < 4 {
                            return step;
                        }
                        let count = usize::from(u16_at(rest, 2));
                        let total = count.saturating_mul(4).saturating_add(4);
                        if take(total, &mut step).is_none() {
                            return step;
                        }
                        connection.encodings.clear();
                        connection.encodings.reserve(count);
                        if let Some(body) = rest.get(4..total) {
                            let (chunks, _) = body.as_chunks::<4>();
                            connection
                                .encodings
                                .extend(chunks.iter().map(|&c| i32::from_be_bytes(c)));
                        }
                    }
                    3 => {
                        if take(10, &mut step).is_none() {
                            return step;
                        }
                        if rest.get(1).copied() == Some(0) {
                            step.events.push(Event::FullUpdate);
                        }
                        connection.requested = true;
                        step.flush = true;
                    }
                    4 => {
                        if take(8, &mut step).is_none() {
                            return step;
                        }
                        let keysym = u32_at(rest, 4);
                        let down = rest.get(1).copied().unwrap_or(0) != 0;
                        if keysym == 0xFFE1 || keysym == 0xFFE2 {
                            connection.shift = down;
                        }
                        step.events.push(Event::Key { keysym, down, shift: connection.shift });
                    }
                    5 => {
                        if take(6, &mut step).is_none() {
                            return step;
                        }
                        let buttons = rest.get(1).copied().unwrap_or(0);
                        connection.buttons = buttons;
                        step.events.push(Event::Pointer {
                            x: u16_at(rest, 2),
                            y: u16_at(rest, 4),
                            left_down: buttons & 1 != 0,
                        });
                    }
                    // ClientCutText: skipped.
                    6 => {
                        if rest.len() < 8 {
                            return step;
                        }
                        let text_len = usize::try_from(u32_at(rest, 4)).unwrap_or(usize::MAX);
                        let Some(total) = text_len.checked_add(8) else {
                            return step;
                        };
                        if take(total, &mut step).is_none() {
                            return step;
                        }
                    }
                    other => {
                        step.failure = Some(format!("unknown message {other}"));
                        return step;
                    }
                }
            }
        }
    }
}

/// The bytes that end a connection with `reason` (a security result of 1 and
/// the reason string).
pub fn failure(reason: &str) -> Vec<u8> {
    let mut out = Vec::with_capacity(reason.len().saturating_add(8));
    out.extend_from_slice(&1u32.to_be_bytes());
    let len = u32::try_from(reason.len()).unwrap_or(u32::MAX);
    out.extend_from_slice(&len.to_be_bytes());
    out.extend_from_slice(reason.as_bytes());
    out
}

/// Whether an update goes now, given whether damage is pending, and whether it
/// starts with the cursor shape. None: nothing to send (or nothing asked).
pub fn flush(connection: &mut Connection, damage_pending: bool) -> Option<bool> {
    if connection.phase != Phase::Normal || !connection.requested {
        return None;
    }
    let cursor = connection.encodings.contains(&ENCODING_CURSOR) && !connection.cursor_sent;
    if !cursor && !damage_pending {
        return None;
    }
    connection.requested = false;
    connection.cursor_sent |= cursor;
    Some(cursor)
}

/// A FramebufferUpdate's header for `count` rectangles.
pub fn update_header(count: u16) -> Vec<u8> {
    let [c0, c1] = count.to_be_bytes();
    vec![0, 0, c0, c1]
}

/// A rectangle's 12-byte header.
pub fn rect_header(x: u16, y: u16, width: u16, height: u16, encoding: i32) -> Vec<u8> {
    let mut out = Vec::with_capacity(12);
    for v in [x, y, width, height] {
        out.extend(v.to_be_bytes());
    }
    out.extend(encoding.to_be_bytes());
    out
}

/// Whether the viewer takes ZRLE (else raw).
pub fn uses_zrle(connection: &Connection) -> bool {
    connection.encodings.contains(&ENCODING_ZRLE)
}

/// A rectangle of `pixels` (BGRX values, `width` a row) as raw RFB pixels.
pub fn raw(pixels: &[u32]) -> Vec<u8> {
    let mut out = Vec::with_capacity(pixels.len().saturating_mul(4));
    for &p in pixels {
        out.extend_from_slice(&p.to_le_bytes());
    }
    out
}

fn cpixel(pixel: u32, out: &mut Vec<u8>) {
    let [b0, b1, b2, _] = pixel.to_le_bytes();
    out.extend_from_slice(&[b0, b1, b2]);
}

fn tile(tile: &[u32], runs: &mut Vec<(u32, usize)>, out: &mut Vec<u8>) {
    let Some(&first) = tile.first() else {
        return;
    };
    if tile.iter().all(|&p| p == first) {
        out.push(1);
        cpixel(first, out);
        return;
    }
    runs.clear();
    for &pixel in tile {
        match runs.last_mut() {
            Some((last, length)) if *last == pixel => *length = length.saturating_add(1),
            _ => runs.push((pixel, 1)),
        }
    }
    let rle_size: usize = runs.iter().fold(0usize, |acc, &(_, length)| {
        let len_bytes = length.saturating_sub(1).checked_div(255).unwrap_or(0).saturating_add(1);
        acc.saturating_add(3).saturating_add(len_bytes)
    });
    if rle_size < tile.len().saturating_mul(3) {
        out.push(128);
        for &(pixel, length) in runs.iter() {
            cpixel(pixel, out);
            let mut remaining = length.saturating_sub(1);
            while remaining >= 255 {
                out.push(255);
                remaining = remaining.saturating_sub(255);
            }
            out.push(u8::try_from(remaining).unwrap_or(255));
        }
        return;
    }
    out.push(0);
    for &pixel in tile {
        cpixel(pixel, out);
    }
}

/// A `width`×`height` rectangle of `pixels` (BGRX values, row after row) as
/// ZRLE tiles before compression: solid tiles, plain RLE when it is smaller,
/// raw otherwise (three of the client's tile decoders).
pub fn zrle_tiles(pixels: &[u32], width: usize, height: usize) -> Vec<u8> {
    let mut out = Vec::new();
    let mut scratch = Vec::with_capacity(64 * 64);
    let mut runs = Vec::new();
    for tile_y in (0..height).step_by(64) {
        let h = 64.min(height.saturating_sub(tile_y));
        for tile_x in (0..width).step_by(64) {
            let w = 64.min(width.saturating_sub(tile_x));
            scratch.clear();
            for row in tile_y..tile_y.saturating_add(h) {
                let start = row.saturating_mul(width).saturating_add(tile_x);
                if let Some(slice) = pixels.get(start..start.saturating_add(w)) {
                    scratch.extend_from_slice(slice);
                }
            }
            tile(&scratch, &mut runs, &mut out);
        }
    }
    out
}

/// A small arrow cursor as a Cursor pseudo-encoding rectangle.
pub fn cursor_rectangle() -> Vec<u8> {
    const W: usize = 12;
    const H: usize = 18;
    const MASK_STRIDE: usize = W.div_ceil(8);
    let mut out = Vec::with_capacity(12 + W * H * 4 + H * MASK_STRIDE);
    for v in [0_u16, 0, 12, 18] {
        out.extend_from_slice(&v.to_be_bytes());
    }
    out.extend_from_slice(&ENCODING_CURSOR.to_be_bytes());
    let mut mask = [0u8; H * MASK_STRIDE];
    for row in 0..H {
        let row_mask_start = row.saturating_mul(MASK_STRIDE);
        for col in 0..W {
            let inside = col <= row && row < H.saturating_sub(4)
                || (row >= H.saturating_sub(4) && (3..=6).contains(&col));
            let edge = col == 0 || col == row || (row == H.saturating_sub(5) && col > 6);
            let colour = if inside && !edge { 255 } else { 0 };
            out.extend_from_slice(&[colour, colour, colour, 0]);
            if (inside || edge)
                && let Some(slot) = mask.get_mut(row_mask_start.saturating_add(col >> 3))
            {
                *slot |= 0x80_u8 >> (col & 7);
            }
        }
    }
    out.extend_from_slice(&mask);
    out
}

#[cfg(test)]
#[path = "demo_tests.rs"]
mod tests;
