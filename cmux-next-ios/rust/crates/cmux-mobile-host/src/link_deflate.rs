//! Compressed acpmux messages on the phone link (CMUX-563). A phone on a slow network sat on
//! its loading screen while the Mac's chat list (about 2.7 KB a chat, megabytes on a busy Mac)
//! crossed the link as JSON text. acpmux already compresses for a WebSocket client that asks
//! (acpmux `frame_compress.rs`), but this host reads every acpmux message to apply the phone's
//! exposure rules (`acpmux_policy`), so it keeps acpmux's text on loopback and compresses on
//! the link hop instead, where the bytes cost time.
//!
//! A phone that reads them opens the `acpmux` channel with `args.compression = "deflate"`.
//! Each message of [`MIN_BYTES`] or more then goes as one envelope, smaller ones as text:
//!
//! ```text
//! 0x00 | text length (u32 BE) | deflate length (u32 BE) | raw deflate (RFC 1951) of the JSON text
//! ```
//!
//! JSON never starts with 0x00, so the phone tells the two apart by the first byte, and the
//! lengths say where an envelope ends among the link's 16 KiB chunks and bound its inflate
//! (cmux-next-ios `DeflatedMessage.swift`). A phone that never asks, and every phone before
//! this host, gets text as before; a host before this one ignores the arg, so the phone reads
//! text from it.

use bytes::Bytes;
use flate2::Compression;
use flate2::write::DeflateEncoder;
use serde_json::Value;
use std::io::Write as _;

/// The `args.compression` a phone sends to read envelopes.
pub const DEFLATE: &str = "deflate";

/// The first byte of an envelope (never the first byte of JSON text).
pub const MARKER: u8 = 0x00;

/// Messages shorter than this stay text: little to save, and a copy to make (acpmux's own bound).
pub const MIN_BYTES: usize = 16 << 10;

/// Past this, a message is compressed on a blocking thread (megabytes take milliseconds).
const BLOCKING_BYTES: usize = 1 << 20;

/// Whether the channel's `args` ask for envelopes.
pub fn asked(args: &Value) -> bool {
    args.get("compression").and_then(Value::as_str) == Some(DEFLATE)
}

/// `text` as the link frame for a phone that asked (`on`): an envelope when it is
/// [`MIN_BYTES`] or more and shrinks, else the text.
pub async fn frame(on: bool, text: &str) -> Bytes {
    if !on || text.len() < MIN_BYTES {
        return Bytes::copy_from_slice(text.as_bytes());
    }
    if text.len() < BLOCKING_BYTES {
        return envelope(text).unwrap_or_else(|| Bytes::copy_from_slice(text.as_bytes()));
    }
    let owned = text.to_owned();
    let made = tokio::task::spawn_blocking(move || {
        let made = envelope(&owned);
        made.unwrap_or_else(|| Bytes::from(owned.into_bytes()))
    });
    made.await.unwrap_or_else(|_| Bytes::copy_from_slice(text.as_bytes()))
}

/// The envelope of `text`, at deflate's fastest level (most of the ratio, twice the speed of
/// the default on a session list); None when it would not be smaller or a length passes u32.
pub fn envelope(text: &str) -> Option<Bytes> {
    let text_len = u32::try_from(text.len()).ok()?;
    let mut out = Vec::with_capacity(9 + text.len() / 4);
    out.push(MARKER);
    out.extend_from_slice(&text_len.to_be_bytes());
    out.extend_from_slice(&[0; 4]);
    let mut encoder = DeflateEncoder::new(out, Compression::fast());
    encoder.write_all(text.as_bytes()).ok()?;
    let mut out = encoder.finish().ok()?;
    let deflated = u32::try_from(out.len().checked_sub(9)?).ok()?;
    if out.len() >= text.len() {
        return None;
    }
    out.get_mut(5..9)?.copy_from_slice(&deflated.to_be_bytes());
    Some(Bytes::from(out))
}

#[cfg(test)]
#[path = "link_deflate_tests.rs"]
mod tests;
